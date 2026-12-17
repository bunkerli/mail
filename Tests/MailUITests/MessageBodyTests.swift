#if os(macOS)
import AppKit
import Network
import Synchronization
import Testing
import WebKit

@testable import MailEngine
import MailPresentation
@testable import MailUI

/// Counts connections of any kind, so it notices even a request that fails.
private final class Tracker: Sendable {
    private let listener: NWListener
    private let hits = Mutex(0)

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        let (ready, started) = AsyncStream.makeStream(of: Void.self)
        listener.stateUpdateHandler = { if case .ready = $0 { started.yield() } }
        listener.newConnectionHandler = { [weak self] connection in
            self?.hits.withLock { $0 += 1 }
            connection.cancel()
        }
        listener.start(queue: .global())
        for await _ in ready { break }
    }

    deinit { listener.cancel() }
    var count: Int { hits.withLock { $0 } }
    var host: String { "127.0.0.1:\(listener.port!.rawValue)" }
}

private func message(html: String? = nil, text: String = "", attachments: [MessageContent.Attachment] = []) -> ReadableMessage {
    ReadableMessage(MessageContent(
        id: MessageID(rawValue: "m"), from: [], to: [], cc: [], replyTo: [], subject: "", sentAt: nil, text: text, html: html,
        isTruncated: false, attachments: attachments, protection: .none, raw: nil))
}

@MainActor
private func load(_ message: ReadableMessage, in controller: MessageBodyController, remoteImages: Bool = false) async {
    let (finished, finish) = AsyncStream.makeStream(of: Void.self)
    controller.onFinish = { finish.yield() }
    controller.webView.frame = .init(x: 0, y: 0, width: 600, height: 600)
    controller.show(message, allowsRemoteImages: remoteImages)
    for await _ in finished { break }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct MessageBodyTests {
    private static func hostile(_ host: String, _ scheme: String) -> String {
        let url = "\(scheme)://\(host)"
        return """
            <html><head><meta http-equiv="refresh" content="0;url=\(url)/refresh">
            <link rel="stylesheet" href="\(url)/style.css"><link rel="preconnect" href="\(url)">
            <link rel="dns-prefetch" href="\(url)"><link rel="prefetch" href="\(url)/p"><link rel="preload" as="image" href="\(url)/q">
            <style>@import "\(url)/i.css"; @font-face{font-family:x;src:url(\(url)/f.woff)} body{font-family:x;background:url(\(url)/bg)}</style>
            <base href="\(url)/"></head><body background="\(url)/b2"><p id="text">Hello</p>
            <img src="\(url)/img.png"><img srcset="\(url)/a.png 1x"><picture><source srcset="\(url)/s.png"><img src="relative.png"></picture>
            <iframe src="\(url)/frame"></iframe><object data="\(url)/o"></object><embed src="\(url)/e">
            <video src="\(url)/v" poster="\(url)/poster" autoplay></video><audio src="\(url)/a" autoplay></audio>
            <svg><image href="\(url)/svg"/></svg><script>document.getElementById('text').textContent='SCRIPT RAN'</script>
            <img src="x" onerror="document.getElementById('text').textContent='HANDLER RAN'">
            <script src="\(url)/s.js"></script></body></html>
            """
    }

    @Test(arguments: [false, true])
    func blockingRulesCompile(_ remoteImages: Bool) async throws {
        _ = try #require(try await MessageBodyController.rules(allowingRemoteImages: remoteImages))
    }

    @Test(arguments: ["http", "https"])
    func hostileMailContactsNobodyAndRunsNothing(_ scheme: String) async throws {
        let tracker = try await Tracker()
        let controller = MessageBodyController()
        await load(message(html: Self.hostile(tracker.host, scheme)), in: controller)
        try await Task.sleep(for: .seconds(1))
        #expect(tracker.count == 0)
        let text = try await controller.webView.evaluateJavaScript("document.getElementById('text').textContent") as? String
        #expect(text == "Hello")
        #expect(controller.webView.url?.scheme == MessageBodyController.scheme, "must still be on the message")
    }

    @Test func formsCannotBeSent() async throws {
        let tracker = try await Tracker()
        let controller = MessageBodyController()
        let form = "<form id=ID action='https://\(tracker.host)/steal' TARGET><input name=p value=secret></form>"
        let body = form.replacing("ID", with: "a").replacing("TARGET", with: "")
            + form.replacing("ID", with: "b").replacing("TARGET", with: "target=_blank method=post")
        await load(message(html: body), in: controller)
        for id in ["a", "b"] { _ = try? await controller.webView.evaluateJavaScript("document.getElementById('\(id)').submit(); 1") }
        try await Task.sleep(for: .milliseconds(700))
        #expect(tracker.count == 0)
        #expect(controller.webView.url?.scheme == MessageBodyController.scheme)
    }

    /// Also proves that the tracker would notice a request.
    @Test func askingForRemoteImagesLoadsOnlyImages() async throws {
        let tracker = try await Tracker()
        let controller = MessageBodyController()
        await load(message(html: "<img src='https://\(tracker.host)/a.png'>"), in: controller, remoteImages: true)
        while tracker.count == 0 { try await Task.sleep(for: .milliseconds(10)) }

        let other = try await Tracker()
        let url = "https://\(other.host)"
        let body = "<link rel=stylesheet href='\(url)/a.css'><iframe src='\(url)/f'></iframe><script src='\(url)/s'></script><img src='http://\(other.host)/plain.png'>"
        await load(message(html: body), in: MessageBodyController(), remoteImages: true)
        try await Task.sleep(for: .milliseconds(500))
        #expect(other.count == 0)
    }

    @Test func showsInlineImagesFromTheMessage() async throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkaPhfDwAEAQGAVzWd1AAAAABJRU5ErkJggg==")!
        let image = MessageContent.Attachment(id: .init(rawValue: "b1"), name: nil, type: "image/png", size: png.count, contentID: "logo@x")
        let readable = message(html: "<img src='cid:logo@x'><img src='cid:missing'>", attachments: [image])
        #expect(readable.attachments.isEmpty, "shown in the body, so not listed")
        let controller = MessageBodyController()
        controller.loadAttachment = { $0.id.rawValue == "b1" ? png : Data() }
        await load(readable, in: controller)
        let widths = try await controller.webView.evaluateJavaScript("[...document.images].map(i => i.naturalWidth).join()") as? String
        #expect(widths == "1,0")
    }

    /// Otherwise mail with dark styles of its own has white text on our white page.
    @Test(arguments: [
        "<style>:root{color-scheme:light dark}</style>", "<style>:root{color-scheme:dark}</style>",
        "<style>@media (prefers-color-scheme:dark){p{color:#fff!important}}</style>",
    ])
    func htmlMailStaysDarkOnWhiteInDarkMode(_ style: String) async throws {
        let color = "getComputedStyle(document.querySelector('p,pre')).color"
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let controller = MessageBodyController()
        window.contentView = controller.webView
        await load(message(html: style + "<p>Hello</p>"), in: controller)
        #expect(try await controller.webView.evaluateJavaScript(color) as? String == "rgb(0, 0, 0)")

        let plain = MessageBodyController()
        window.contentView = plain.webView
        await load(message(text: "Hello"), in: plain)
        #expect(try await plain.webView.evaluateJavaScript(color) as? String == "rgb(255, 255, 255)", "plain text follows dark mode")
    }

    /// Opens it in dark mode, and returns the color of something in it.
    private func color(_ html: String, _ element: String, _ property: String = "color", _ colors: MessageColors = .adjusted, remoteImages: Bool = false) async throws -> String? {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let controller = MessageBodyController()
        window.contentView = controller.webView
        let (finished, finish) = AsyncStream.makeStream(of: Void.self)
        controller.onFinish = { finish.yield() }
        controller.show(message(html: html), allowsRemoteImages: remoteImages, colors: colors, isDark: true)
        for await _ in finished { break }
        return try await controller.webView.evaluateJavaScript("getComputedStyle(document.querySelector('\(element)')).getPropertyValue('\(property)')") as? String
    }

    private func brightness(_ color: String?) throws -> Double {
        let parts = try #require(color).split { !"0123456789.".contains($0) }.compactMap { Double($0) }
        return (parts[0] * 0.2126 + parts[1] * 0.7152 + parts[2] * 0.0722) / 255
    }

    @Test(arguments: [
        "<p>Hello</p>", "<p style='color:#333'>Hello</p>", "<p><a href='https://x.example'>Hello</a></p>",
        "<style>:root{color-scheme:light dark}</style><p>Hello</p>",
        "<style>@media (prefers-color-scheme:dark){p{color:#fff!important}}</style><p>Hello</p>",
        "<style>@media (prefers-color-scheme:dark){body{background:#111}}</style><p style='color:#222'>Hello</p>",
        "<div style='background:linear-gradient(#fff,#eee)'><p style='color:#000'>Hello</p></div>",
        "<p style='background:#ffe9a0;color:#5c4400'>Hello</p>",
        "<table background='https://x.invalid/a.png'><td><p style='color:#fff'>Hello</p></td></table>",
        "<form><input name=style><input name=querySelectorAll><p style='color:#000'>Hello</p></form>",
    ])
    func adjustedTextIsLightOnDark(_ html: String) async throws {
        #expect(try brightness(await color(html, html.contains("<a ") ? "a" : "p")) > 0.3)
        #expect(try brightness(await color(html, "html", "background-color")) < 0.15)
        #expect(try await color(html, "body", "opacity") == "1", "no longer out of sight")
    }

    @Test func adjustingKeepsStrongColorsAndPictures() async throws {
        let buttons = "<div style='color:#222'><p style='background:#1a73e8;color:#fff'>Buy</p><b style='background:#ffcc00'>Sale</b></div>"
        #expect(try await color(buttons, "p", "background-color") == "rgb(26, 115, 232)")
        #expect(try await color(buttons, "p") == "rgb(255, 255, 255)")
        #expect(try await color(buttons, "b") == "rgb(34, 34, 34)", "must not become light with the text around it")
        let picture = "<table background='https://127.0.0.1:1/a.png'><td><p style='color:#000'>Hello</p></td></table>"
        #expect(try await color(picture, "p", remoteImages: true) == "rgb(0, 0, 0)", "made for the picture")

        let logo = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let image = "<img src='data:image/png;base64,\(logo.representation(using: .png, properties: [:])!.base64EncodedString())'>"
        for colors in [MessageColors.adjusted, .inverted] {
            #expect(try await color(image, "img", "background-color", colors) == "rgb(255, 255, 255)", "a dark logo needs its light background")
        }
        #expect(try await color(image, "img", "background-color", .original) == "rgba(0, 0, 0, 0)")
        #expect(try await color(image, "html", "filter", .inverted).map { $0.contains("invert") } == true)
        #expect(try await color(image, "html", "filter") == "none")
    }

    @Test func plainTextIsShownLiterally() async throws {
        let text = "<b>not bold</b> & \"quoted\"\nSee https://example.com/a?b=1&c=2 now"
        let controller = MessageBodyController()
        await load(message(text: text), in: controller)
        let shown = try await controller.webView.evaluateJavaScript("document.querySelector('pre').textContent") as? String
        #expect(shown == text)
        let link = try await controller.webView.evaluateJavaScript("document.links[0].href") as? String
        #expect(link == "https://example.com/a?b=1&c=2")
    }

    @Test func showsPDFsWithoutAFile() async throws {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 300, height: 300)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(box)
        context.endPDFPage()
        context.closePDF()
        let controller = MessageBodyController()
        // Drawing needs a window, which is never put on screen.
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.webView
        let (finished, finish) = AsyncStream.makeStream(of: Void.self)
        controller.onFinish = { finish.yield() }
        controller.show(pdf: data as Data)
        for await _ in finished { break }
        func red() async throws -> Bool {
            let image = try await controller.webView.takeSnapshot(configuration: nil)
            let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            let color = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 3)?.usingColorSpace(.deviceRGB))
            return color.redComponent > 0.8 && color.greenComponent < 0.3
        }
        for _ in 0..<50 { if try await red() { break }; try await Task.sleep(for: .milliseconds(50)) }
        #expect(try await red())
    }

    @Test func linksAskInsteadOfNavigating() async throws {
        let controller = MessageBodyController()
        var links: [URL] = []
        controller.onLink = { links.append($0) }
        await load(message(html: "<a id=a href='https://example.com/x'>https://bank.example</a><a id=b href='file:///etc/passwd'>f</a>"), in: controller)
        _ = try? await controller.webView.evaluateJavaScript("document.getElementById('b').click(); document.getElementById('a').click(); 1")
        while links.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(links == [URL(string: "https://example.com/x")!])
        #expect(controller.webView.url?.scheme == MessageBodyController.scheme)
    }
}
#endif
