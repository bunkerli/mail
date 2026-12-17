#if os(macOS)
import AppKit
import JMAP
import MailCrypto
@testable import MailPresentation
import SwiftUI
import Synchronization
import TestSupport
import Testing
import WebKit

@testable import MailEngine
@testable import MailUI

@MainActor private func makeSession(_ client: JMAPClient, keys: KeyStore, undoPeriod: TimeInterval = 0) -> SessionModel {
    let backend = JMAPBackend(client: client), account = MailAccount(backend: backend)
    let outbox = Outbox(backend: backend, account: account, keys: KeyFinder(store: keys, cache: nil, directory: nil), undoPeriod: undoPeriod)
    let session = SessionModel(keys: keys)
    session.add(AccountSession(account: account, outbox: outbox, keys: keys, email: "me@example.com"))
    return session
}

/// Lays out the real window without ever putting it on screen. Set BUNKERLI_RENDER to a folder to also
/// save pictures of it, using the sample mail from `scripts/test_server.py seed`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct WindowTests {
    private struct Config: Decodable { let url: URL; let user: String; let password: String }

    private func host(_ view: some View, width: CGFloat = 1180, height: CGFloat = 720) -> NSWindow {
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(.init(width: width, height: height))
        return window
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return (view as? T).map { [$0] } ?? view.subviews.flatMap { find(type, in: $0) }
    }

    private func settle(_ window: NSWindow, until condition: () async -> Bool) async throws {
        while await !condition() {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        window.layoutIfNeeded()
    }

    private func save(_ window: NSWindow, _ name: String, to folder: String) async throws {
        try await Task.sleep(for: .milliseconds(400))
        window.layoutIfNeeded()
        let view = try #require(window.contentView?.superview ?? window.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // WebKit draws in another process, so add its picture separately.
        for web in find(WKWebView.self, in: view) {
            let image = try await web.takeSnapshot(configuration: nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            image.draw(in: web.convert(web.bounds, to: view))
            NSGraphicsContext.restoreGraphicsState()
        }
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(filePath: folder).appending(path: name + ".png"))
    }

    @Test func showsListAndMessageBody() async throws {
        let server = FakeJMAPServer(messages: 500)
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let session = makeSession(client, keys: KeyStore(storage: nil))
        let window = host(SessionView(session: session))
        try await settle(window) { session.list?.snapshot.isLoaded == true }
        func messageTable() -> NSTableView? { find(NSTableView.self, in: window.contentView).first { $0.numberOfRows == 500 } }
        try await settle(window) { messageTable() != nil }

        // Only opening a message may mark it as read, never just showing the list.
        try await Task.sleep(for: .milliseconds(300))
        #expect(session.selectedMessage == nil && messageTable()?.selectedRow == -1)
        #expect(!server.calls.contains("Email/set"))

        session.select(message: session.list!.snapshot.row(at: 0))
        try await settle(window) { !find(WKWebView.self, in: window.contentView).isEmpty }
        let web = find(WKWebView.self, in: window.contentView)[0]
        try await settle(window) {
            (try? await web.evaluateJavaScript("document.body.innerText") as? String)?.contains("Body m499") == true
        }
        #expect(messageTable()?.selectedRow == 0)
        session.stop()
    }

    private func sample(_ name: String) throws -> Data {
        try Data(contentsOf: URL(filePath: #filePath).appending(path: "../../Samples/\(name)").standardized)
    }

    @Test func encryptedMessageOpensAsSoonAsItsKeyIsAdded() async throws {
        let server = FakeJMAPServer(messages: 3)
        server.deliver("secret", try sample("pgp-encrypted-signed.eml"), from: "noor@example.org", type: "multipart/encrypted")
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let keys = KeysModel(store: KeyStore(storage: nil))
        let session = makeSession(client, keys: keys.store)
        let window = host(SessionView(session: session))
        try await settle(window) { session.list?.snapshot.row(at: 0) != nil }
        session.select(message: session.list!.snapshot.row(at: 0))
        func security() -> MessageSecurity? { if case .loaded(let message) = session.reader.state { message.security } else { nil } }
        try await settle(window) { security() != nil }
        #expect(security()?.problem == .noKey && find(WKWebView.self, in: window.contentView).isEmpty)

        keys.start()
        await keys.importFile(try sample("me.sec.asc"))
        try await settle(window) { security()?.problem == nil }
        #expect(security() == .init(encryption: .openPGP, encryptedBy: .sender, signature: .unknownSigner, signedWith: .openPGP))
        #expect(security()?.encryptionText == "End-to-end encrypted with OpenPGP")
        #expect(MessageSecurity(encryption: .smime, encryptedBy: .server).encryptionText == "Encrypted at rest with S/MIME")
        #expect(MessageSecurity(encryption: .smime).encryptionText == "Encrypted with S/MIME" && MessageSecurity().encryptionText == nil)
        try await settle(window) { !find(WKWebView.self, in: window.contentView).isEmpty }
        let web = find(WKWebView.self, in: window.contentView)[0]
        try await settle(window) {
            (try? await web.evaluateJavaScript("document.body.innerText") as? String)?.contains("under the third stone") == true
        }

        await keys.importFile(try sample("noor.pub.asc"))
        try await settle(window) { security()?.signature == .valid(by: "noor@example.org") }
        #expect(keys.keys.count == 2)

        await keys.importFile(try sample("me.p12"))
        #expect(keys.needsPassword && !keys.passwordWasWrong)
        await keys.unlock(with: "wrong")
        #expect(keys.needsPassword && keys.passwordWasWrong)
        await keys.unlock(with: "sample")
        try await settle(window) { keys.keys.count == 3 }
        #expect(!keys.needsPassword && keys.problem == nil)
        await keys.importFile(Data("not a key".utf8))
        #expect(keys.problem == .unreadable && keys.keys.count == 3)
        session.stop()
    }

    private func signIn(_ server: FakeJMAPServer, keys: KeyStore = KeyStore(storage: nil), undoPeriod: TimeInterval = 0) async throws -> SessionModel {
        server.addSendingLabels()
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let session = makeSession(client, keys: keys, undoPeriod: undoPeriod)
        while session.accounts[0].sidebar.status != .live || session.list?.snapshot.isLoaded != true { try await Task.sleep(for: .milliseconds(5)) }
        return session
    }

    private func compose(_ session: SessionModel) async throws -> (ComposeModel, NSWindow, FileTextView) {
        let id = try #require(await session.compose())
        let model = try #require(session.composers[id])
        while model.senders.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let window = host(ComposeView(model: model) { session.closed(id) }, width: 680, height: 560)
        try await settle(window) { !find(FileTextView.self, in: window.contentView).isEmpty }
        return (model, window, find(FileTextView.self, in: window.contentView)[0])
    }

    @Test func quotesHaveABarAndAColor() async throws {
        let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"], server = FakeJMAPServer(messages: 1)
        let plain = "Nine it is, then.\n\nOn Monday, Bob wrote:\n> Eight is early. Would nine do?\n>\n> On Sunday, Ada wrote:\n>> Shall we meet at eight? It's a long way along the coast, and I'd like to be back before it gets dark.\n>>\n>>> Who's coming?\n> Bob\n\nAda"
        let html = "<p>Nine it is, then.</p><p>On Monday, Bob wrote:</p><blockquote type=cite><p>Eight is early.</p><blockquote type=cite><p>Shall we meet at eight?</p></blockquote></blockquote>"
        server.deliver("html", Data(), from: "ada@example.org", type: "text/html", text: html, receivedAt: "2026-12-14T09:10:00Z")
        server.deliver("plain", Data(), from: "ada@example.org", type: "text/plain", text: plain, receivedAt: "2026-12-14T09:20:00Z")
        let session = try await signIn(server), window = host(SessionView(session: session))
        for (name, count) in [("plain", 3), ("html", 2)] {
            try await settle(window) { (0..<3).contains { session.list?.snapshot.row(at: $0)?.id.rawValue == name } }
            session.select(message: (0..<3).compactMap { session.list?.snapshot.row(at: $0) }.first { $0.id.rawValue == name })
            try await settle(window) { session.reader.newest?.id.id.rawValue == name && session.reader.newest?.contents != nil && !find(WKWebView.self, in: window.contentView).isEmpty }
            try await Task.sleep(for: .milliseconds(900))
            let web = try #require(find(WKWebView.self, in: window.contentView).first)
            let colors = try await web.evaluateJavaScript("[...document.querySelectorAll('blockquote')].map(q => getComputedStyle(q).borderLeftColor + getComputedStyle(q).borderLeftWidth).join('|')") as? String
            #expect(Set(colors?.split(separator: "|") ?? []).count == count && colors?.contains("0px") == false)
            if let folder {
                try await save(window, "50-quotes-\(name)", to: folder)
                window.appearance = NSAppearance(named: .darkAqua)
                try await save(window, "50-quotes-\(name)-dark", to: folder)
                window.appearance = nil
            }
        }
        session.select(message: (0..<3).compactMap { session.list?.snapshot.row(at: $0) }.first { $0.id.rawValue == "plain" })
        try await settle(window) { session.reader.newest?.id.id.rawValue == "plain" && session.canReply }
        let id = try #require(await session.compose(.reply)), model = try #require(session.composers[id])
        let composer = host(ComposeView(model: model) { session.closed(id) }, width: 680, height: 560)
        try await settle(composer) { !find(FileTextView.self, in: composer.contentView).isEmpty }
        let text = find(FileTextView.self, in: composer.contentView)[0], layout = try #require(text.textLayoutManager)
        func colors() -> Set<NSColor?> {
            var found: Set<NSColor?> = []
            layout.enumerateTextLayoutFragments(from: nil, options: .ensuresLayout) { fragment in
                let shown = (fragment.textElement as? NSTextParagraph)?.attributedString
                if let shown, shown.string.hasPrefix(">") { found.insert(shown.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) }
                return true
            }
            return found
        }
        #expect(colors() == [.systemBlue, .systemPurple, .systemOrange])
        #expect(text.string == model.initialText && text.string.contains("\n>> Eight is early.") && text.string.contains("\n>>>> Who's coming?"))
        if let folder { try await save(composer, "50-quotes-reply", to: folder) }
        session.stop()
    }

    @Test func messageColorsChangeAtOnce() async throws {
        let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"], server = FakeJMAPServer(messages: 1)
        let logo = NSImage(size: .init(width: 120, height: 30), flipped: false) { _ in
            ("ACME logo" as NSString).draw(at: .init(x: 4, y: 4), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 20), .foregroundColor: NSColor.black])
            return true
        }
        let photo = NSImage(size: .init(width: 300, height: 90), flipped: false) { area in
            NSGradient(colors: [.white, .systemTeal, .systemOrange, .black])!.draw(in: area, angle: 0)
            NSColor.systemYellow.setFill()
            NSBezierPath(ovalIn: .init(x: 120, y: 20, width: 50, height: 50)).fill()
            return true
        }
        func tag(_ image: NSImage) -> String { "<img src='data:image/tiff;base64,\(image.tiffRepresentation!.base64EncodedString())'>" }
        let html = """
            <style>:root{color-scheme:light dark}</style><table width=100% bgcolor=#f2f2f2 cellpadding=16><tr><td><table width=100% bgcolor=#ffffff cellpadding=12><tr><td>
            \(tag(logo))<h2 style="color:#111">Your order has shipped</h2><p style="color:#333">Dark grey text on a white card. <a href="https://x.example">A link</a></p>
            <p style="color:#888;font-size:12px">Light grey small print</p>\(tag(photo))
            <p><span style="background:#1a73e8;color:#fff;padding:8px 14px">Blue button</span> <span style="background:#ffcc00;color:#222;padding:8px 14px">Yellow button</span></p>
            <div style="background:linear-gradient(#fff4ce,#ffe9a0);color:#5c4400;padding:8px;border:1px solid #f0d890">A pale yellow notice</div>
            </td></tr></table></td></tr></table>
            """
        server.deliver("offer", Data(), from: "ada@example.org", type: "text/html", text: html, receivedAt: "2026-12-14T09:10:00Z")
        let session = try await signIn(server), window = host(SessionView(session: session))
        window.appearance = NSAppearance(named: .darkAqua)
        try await settle(window) { session.list?.snapshot.row(at: 0)?.id.rawValue == "offer" }
        session.select(message: session.list?.snapshot.row(at: 0))
        for (colors, expected) in [(MessageColors.adjusted, "rgb(31, 31, 31)"), (.original, "rgb(255, 255, 255)"), (.inverted, "rgb(255, 255, 255)"), (.adjusted, "rgb(31, 31, 31)")] {
            session.messageColors = colors
            let script = "document.links.length + getComputedStyle(document.documentElement).backgroundColor + getComputedStyle(document.documentElement).filter.startsWith('invert')"
            try await settle(window) {
                let web = find(WKWebView.self, in: window.contentView).first
                return (try? await web?.evaluateJavaScript(script) as? String) == "1\(expected)\(colors == .inverted)"
            }
            if let folder { try await save(window, "55-colors-\(colors.rawValue)", to: folder) }
        }
        session.stop()
    }

    /// The outbox only hears about changes, so every kind of edit has to arrive exactly as made.
    @Test func sendsExactlyWhatTheTextViewShows() async throws {
        let server = FakeJMAPServer(messages: 2), session = try await signIn(server)
        let (model, _, text) = try await compose(session)
        func type(_ string: String, _ position: Int, _ length: Int = 0) { text.insertText(string, replacementRange: NSRange(location: position, length: length)) }
        type("Hello world", 0)
        type("👩‍👩‍👧 ", 6)
        type("🎉", 0, 5)
        type("", 2, 1)
        type("e\u{301}", (text.string as NSString).length)
        type("\u{302}", (text.string as NSString).length)
        text.textStorage?.beginEditing()
        text.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 1), with: "x")
        text.textStorage?.replaceCharacters(in: NSRange(location: 4, length: 2), with: "yy\nzz")
        text.textStorage?.endEditing()
        for step in 0..<300 {
            let length = (text.string as NSString).length
            let start = (step * 7919) % (length + 1)
            type(["a", "ß\n", "😀", "", "日本"][step % 5], start, min(step % 4, length - start))
        }
        model.to = "ada@example.org"
        let expected = String(decoding: Array(text.string.utf16), as: UTF16.self)
        await model.send()
        #expect(model.isFinished)
        while server.sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let sent = MIMEContents(MIMEPart(server.sent[0].raw), limit: 1 << 20).text.replacing("\r\n", with: "\n")
        #expect(sent == expected + "\n" || sent == expected)
        session.stop()
    }

    /// The window is usually there before the mail. AppKit would fade the first rows in, and never finish
    /// while the window is hidden.
    @Test func rowsThatArriveLaterAreVisibleAtOnce() async throws {
        let server = FakeJMAPServer(messages: 50)
        server.addSendingLabels()
        server.hold("Email/query")
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let session = makeSession(client, keys: KeyStore(storage: nil)), window = host(SessionView(session: session))
        let table = { self.find(NSTableView.self, in: window.contentView).first { $0.rowHeight == MessageTableController.rowHeight } }
        try await settle(window) { table() != nil && server.heldCount("Email/query") > 0 }
        server.release("Email/query")
        try await settle(window) { table()?.numberOfRows == 50 }
        window.layoutIfNeeded()
        var opacities: [CGFloat] = []
        table()?.enumerateAvailableRowViews { row, _ in opacities.append(row.alphaValue) }
        #expect(!opacities.isEmpty && opacities.allSatisfy { $0 == 1 })
        session.stop()
    }

    @Test func aSentMessageCanBeTakenBack() async throws {
        let server = FakeJMAPServer(messages: 2), session = try await signIn(server, undoPeriod: 30)
        let window = host(SessionView(session: session))
        let (model, _, text) = try await compose(session)
        text.insertText("Oops", replacementRange: NSRange(location: 0, length: 0))
        (model.to, model.subject) = ("ada@example.org", "Too soon")
        await model.send()
        #expect(model.isFinished)
        try await settle(window) { session.undoable?.item.subject == "Too soon" }
        session.closed(model.id)
        if let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] { try await save(window, "43-undo-send", to: folder) }
        let id = try #require(await session.undoSend())
        let again = try #require(session.composers[id])
        #expect(again.initialText.contains("Oops") && again.to == "ada@example.org" && again.subject == "Too soon")
        try await settle(window) { session.undoable == nil }
        #expect(session.notice == nil && server.sent.isEmpty && !server.calls.contains("upload"))
        #expect(await session.undoSend() == nil)
        // Quitting doesn't make anyone wait for the rest of the time.
        while again.senders.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await again.send()
        #expect(server.sent.isEmpty)
        await session.prepareToQuit()
        #expect(server.sent.count == 1)
        session.stop()
    }

    @Test func suggestsPeopleWhileTyping() async throws {
        let server = FakeJMAPServer(messages: 1)
        server.setIdentities([["id": "i1", "name": "Me", "email": "me@example.com"], ["id": "i2", "name": "Shop", "email": "sales@example.com"]])
        for (index, person) in [("Ada Byron <ada@example.org>", "me@example.com"), ("Adam Reyes <adam@example.org>", "sales@example.com"), ("adele@example.net", "me@example.com")].enumerated() {
            let raw = "From: \(person.0)\r\nTo: \(person.1)\r\nSubject: Hi\r\n\r\nHello"
            server.deliver("alias\(index)", Data(raw.utf8), from: person.0, type: "text/plain", text: "Hello", receivedAt: "2026-12-14T0\(9 - index):30:05Z")
        }
        let session = try await signIn(server), (model, window, _) = try await compose(session)
        while model.senders.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        await session.accounts[0].addressBook.refresh()
        let field = try #require(find(NSTextField.self, in: window.contentView).first { $0.placeholderString == "To" })
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("ad", replacementRange: editor.selectedRange)
        try await settle(window) { model.suggestions.count == 3 }
        #expect(model.to == "ad")
        if let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] { try await save(window, "45-suggestions", to: folder) }
        // The second one, and then the caret is ready for the next name.
        editor.doCommand(by: #selector(NSResponder.moveDown))
        try await settle(window) { true }
        editor.doCommand(by: #selector(NSResponder.insertNewline))
        #expect(model.to == "Adam Reyes <adam@example.org>, " && model.suggestions.isEmpty)
        try await settle(window) { field.currentEditor()?.string == model.to && model.from?.email == "sales@example.com" }
        #expect(editor.selectedRange.location == (model.to as NSString).length)
        if let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] { try await save(window, "46-chosen", to: folder) }
        // Escape closes the list, and a whole address isn't replaced by someone else's.
        editor.insertText("ad", replacementRange: editor.selectedRange)
        try await settle(window) { model.suggestions.count == 2 }
        editor.doCommand(by: #selector(NSResponder.cancelOperation))
        #expect(model.suggestions.isEmpty && model.to.hasSuffix(", ad"))
        #expect(SuggestionList.row(nil, in: [], text: "x@example.org") == nil && SuggestionList.row(nil, in: [], text: "x@exam") == 0)
        session.stop()
    }

    @Test func menusAndDroppingReachTheServer() async throws {
        let server = FakeJMAPServer(messages: 8), session = try await signIn(server), window = host(SessionView(session: session))
        func tables() -> [NSTableView] { find(NSTableView.self, in: window.contentView) }
        try await settle(window) { tables().contains { $0.numberOfRows == 8 } && tables().count == 2 }
        let list = try #require(tables().first { $0.numberOfRows == 8 }?.delegate as? MessageTableController)
        let sidebar = try #require(tables().compactMap { $0.delegate as? SidebarTable.Controller }.first)
        list.table.selectRowIndexes([1, 2, 3], byExtendingSelection: false)
        try await settle(window) { session.selection.keys.count == 3 }
        if let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] { try await save(window, "47-several", to: folder) }
        func item(_ title: String, in items: [NSMenuItem]) -> ActionItem? { items.first { $0.title == title } as? ActionItem }

        let items = list.menuItems(at: 2), ids = session.selection.rows.map(\.id.rawValue)
        #expect(items.filter { !$0.isSeparatorItem }.map(\.title) == ["Archive", "Move to Trash", "Move to Junk", "Flag", "Mark as Read", "Labels"])
        let labels = try #require(items.last?.submenu?.items)
        #expect(Set(labels.map(\.title)) == ["Inbox", "Archive", "Work", "Client", "Orphan"])
        #expect(item("Inbox", in: labels)?.state == .on && item("Work", in: labels)?.state == .off)
        item("Work", in: labels)?.choose()
        try await settle(window) { ids.allSatisfy { server.mailboxes(of: $0) == ["inbox", "work"] } }
        // One that isn't selected, without changing the selection.
        let other = try #require(session.list?.snapshot.row(at: 6))
        let single = list.menuItems(at: 6)
        #expect(single.prefix(3).map(\.title) == ["Reply", "Reply All", "Forward"])
        item("Move to Junk", in: single)?.choose()
        try await settle(window) { server.mailboxes(of: other.id.rawValue) == ["junk"] }
        #expect(session.selection.keys.count == 3)

        // Dragging the selection onto a label.
        func place(_ name: String) -> Int { sidebar.snapshot.index(of: .label(.first, LabelID(rawValue: name)))! }
        list.onDrag(nil)
        #expect(sidebar.operation(at: place("client"), allowed: [.move, .copy]) == .move && sidebar.operation(at: place("client"), allowed: .copy) == .copy)
        #expect(sidebar.operation(at: place("inbox"), allowed: [.move, .copy]) == [] && sidebar.operation(at: 0, allowed: .move) == [])
        #expect(sidebar.accept(at: place("client"), allowed: [.move, .copy]))
        try await settle(window) { ids.allSatisfy { server.mailboxes(of: $0) == ["client", "work"] } }

        #expect(sidebar.menuItems(at: place("junk")).map(\.title) == ["Delete Everything in Junk…"] && sidebar.menuItems(at: place("work")).isEmpty)
        session.stop()
    }

    @Test func rendersGeneralSettings() async throws {
        guard let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] else { return }
        let window = host(GeneralSettings(app: AppModel()), width: 760, height: 400)
        try await save(window, "48-general", to: folder)
    }

    @Test func downloadsWithOneClick() async throws {
        let server = FakeJMAPServer(messages: 1), session = try await signIn(server)
        server.deliver("file", Data(), from: "ada@example.org", type: "text/plain", text: "See attached")
        while session.list?.snapshot.row(at: 0)?.id.rawValue != "file" { try await Task.sleep(for: .milliseconds(5)) }
        session.select(message: session.list?.snapshot.row(at: 0))
        while session.reader.newest?.contents?.attachments.isEmpty != false { try await Task.sleep(for: .milliseconds(5)) }
        let message = try #require(session.reader.newest), files = try #require(message.contents?.attachments)
        let folder = FileManager.default.temporaryDirectory.appending(path: "bunkerli-\(UUID().uuidString)")
        let handler = AttachmentHandler()
        handler.download(files, of: message, to: folder)
        while handler.isWorking { try await Task.sleep(for: .milliseconds(5)) }
        #expect(handler.hasFailed && handler.downloaded.isEmpty, "the folder isn't there")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        handler.download(files, of: message, to: folder)
        while handler.isWorking { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!handler.hasFailed && handler.downloaded.map(\.lastPathComponent) == ["notes.txt"])
        session.stop()
    }

    @Test func attachmentsOpenInAPreview() async throws {
        let server = FakeJMAPServer(messages: 1), keys = KeyStore(storage: nil)
        server.deliver("secret", try sample("pgp-encrypted-signed.eml"), from: "noor@example.org", type: "multipart/encrypted")
        for file in ["me.sec.asc", "noor.pub.asc"] { try await keys.importFile(try sample(file)) }
        let session = try await signIn(server, keys: keys)
        session.select(message: session.list?.snapshot.row(at: 0))
        while session.reader.newest?.contents == nil { try await Task.sleep(for: .milliseconds(5)) }
        let message = try #require(session.reader.newest), file = try #require(message.contents?.attachments.first)

        // View > Show All Headers.
        let reader = host(SessionView(session: session))
        #expect(message.headers == nil, "only when asked")
        session.showsAllHeaders = true
        try await settle(reader) { message.headers??.contains("Subject: ...") == true }
        if let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] { try await save(reader, "49-all-headers", to: folder) }
        session.showsAllHeaders = false

        session.showPreview(of: file, in: message)
        let preview = try #require(session.preview)
        while case .loading = preview.content { try await Task.sleep(for: .milliseconds(5)) }
        guard case .page(let page, let data) = preview.content else { Issue.record("not shown from memory"); return }
        #expect(data.count == 19 && String(decoding: page.document.html, as: UTF8.self).contains("<pre>"))
        let window = host(PreviewView(model: preview), width: 560, height: 420)
        try await settle(window) { !find(WKWebView.self, in: window.contentView).isEmpty }
        if let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] {
            try await Task.sleep(for: .seconds(1))
            try await save(window, "44-preview", to: folder)
        }

        // The same file from a message that wasn't encrypted goes through Quick Look, as a copy that's deleted again.
        let files = AttachmentFiles(folder: FileManager.default.temporaryDirectory.appending(path: "bunkerli-\(UUID().uuidString)"))
        server.deliver("file", Data(), from: "ada@example.org", type: "text/plain", text: "See attached")
        while session.list?.snapshot.row(at: 0)?.id.rawValue != "file" { try await Task.sleep(for: .milliseconds(5)) }
        session.select(message: session.list?.snapshot.row(at: 0))
        while session.reader.newest?.contents?.attachments.first?.name != "notes.txt" { try await Task.sleep(for: .milliseconds(5)) }
        let plain = try #require(session.reader.newest)
        let other = PreviewModel(plain.contents!.attachments[0], of: plain, files: files)
        while case .loading = other.content { try await Task.sleep(for: .milliseconds(5)) }
        guard case .file(let copy) = other.content else { Issue.record("no file"); return }
        #expect(copy.lastPathComponent == "notes.txt" && FileManager.default.fileExists(atPath: copy.path))
        other.close()
        while FileManager.default.fileExists(atPath: copy.path) { try await Task.sleep(for: .milliseconds(5)) }
        await files.removeAll()
        session.closePreview()
        session.stop()
    }

    @Test func closingTheWindowSavesADraft() async throws {
        let server = FakeJMAPServer(messages: 2), session = try await signIn(server)
        let (_, window, text) = try await compose(session)
        text.insertText("Later", replacementRange: NSRange(location: 0, length: 0))
        window.close()
        while server.messages(in: "drafts").isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(session.composers.isEmpty && server.sent.isEmpty)
        #expect(String(decoding: server.messages(in: "drafts")[0].raw, as: UTF8.self).contains("Later"))
        session.stop()
    }

    @Test func sendingNeedsARecipientAndKeepsTheWindowOpen() async throws {
        let server = FakeJMAPServer(messages: 2), session = try await signIn(server)
        let (model, _, _) = try await compose(session)
        await model.send()
        while model.status.problem == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.status.problem == .noRecipients && !model.isFinished && !model.isSending)
        session.stop()
    }

    @Test func saysPlainlyWhetherAMessageIsEncrypted() async throws {
        let server = FakeJMAPServer(messages: 2), keys = KeyStore(storage: nil)
        let session = try await signIn(server, keys: keys)
        let (model, window, _) = try await compose(session)
        #expect(model.encryptionText == nil, "nothing to say without a recipient")
        model.to = "noor@example.org"
        try await settle(window) { model.encryptionText?.text == "Not encrypted" }
        #expect(model.encryptionText?.details.contains("Settings") == true)
        try await keys.importFile(try sample("me.sec.asc"))
        try await settle(window) { model.encryptionText?.details == "There's no key for noor@example.org." }
        #expect(model.status.problem == nil && model.encryptionText?.isEncrypted == false)
        try await keys.importFile(try sample("noor.pub.asc"))
        try await settle(window) { model.encryptionText?.text == "Encrypted" }
        await model.send()
        #expect(model.isFinished)
        while server.sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(MIMEPart(server.sent[0].raw).type.value == "multipart/encrypted")
        session.stop()
    }

    @Test func keysCanBeMadeAndExported() async throws {
        let store = KeyStore(storage: nil), model = KeysModel(store: store)
        model.identities = [.init(id: "1", name: "", email: "*@example.com", signature: ""), .init(id: "2", name: "Tess", email: "me@example.com", signature: ""), .init(id: "3", name: "", email: "sales@example.com", signature: "")]
        model.start()
        #expect(model.suggestedIdentity?.email == "me@example.com")
        #expect(await model.makeKey(name: "Tess", email: "me@example.com"))
        while model.keys.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(model.suggestedIdentity?.email == "sales@example.com")
        await model.export(model.keys[0])
        #expect(model.export?.name == "me@example.com public key.asc" && model.export.map { String(decoding: $0.data, as: UTF8.self).contains("PUBLIC KEY") } == true)
        model.finishExport(succeeded: true)
        await model.export(model.keys[0], password: "a long password")
        #expect(model.export.map { String(decoding: $0.data, as: UTF8.self).contains("PRIVATE KEY") } == true)
        model.finishExport(succeeded: false)
        #expect(model.export == nil && model.problem == .notExported)
        #expect(await !model.makeKey(name: "", email: "nonsense"))
        #expect(model.problem == .notMade)
    }

    @Test func labelsCanBeAddedAndRemoved() async throws {
        let server = FakeJMAPServer(messages: 3), session = try await signIn(server)
        session.select(message: session.list!.snapshot.row(at: 0))
        let work = LabelID(rawValue: "work"), inbox = LabelID(rawValue: "inbox")
        let window = host(LabelPicker(session: session, model: LabelPickerModel(labels: session.accounts[0].sidebar.labels)) {}, width: 260, height: 320)
        func boxes() -> [NSButton] { find(NSTableView.self, in: window.contentView).flatMap { find(NSButton.self, in: $0) } }
        try await settle(window) { boxes().contains { $0.title == "Work" } }
        #expect(boxes().first { $0.title == "Inbox" }?.state == .on)
        #expect(!boxes().contains { ["Drafts", "Sent", "Trash"].contains($0.title) })
        try #require(boxes().first { $0.title == "Work" }).performClick(nil)
        #expect(session.notice == nil)
        try await settle(window) { server.mailboxes(of: "m2") == ["inbox", "work"] && boxes().first { $0.title == "Work" }?.state == .on }
        session.toggle(work)
        try await settle(window) { server.mailboxes(of: "m2") == ["inbox"] && session.selectedFlags?.labels == [inbox] }
        session.addNewLabel("Receipts")
        try await settle(window) { server.mailboxes(of: "m2") == ["inbox", "receipts"] }
        #expect(session.accounts[0].sidebar.labels.label(LabelID(rawValue: "receipts")) != nil)
        session.addNewLabel("Receipts")
        try await settle(window) { session.notice == .labelNotCreated }
        session.stop()
    }

    @Test func repliesComeFromTheOpenMessage() async throws {
        let server = FakeJMAPServer(messages: 3), session = try await signIn(server)
        #expect(await session.compose(.reply) == nil && !session.canReply && !session.canForward && !session.canEditDraft)
        session.select(message: session.list!.snapshot.row(at: 0))
        while !session.canReply { try await Task.sleep(for: .milliseconds(5)) }
        #expect(session.canForward && !session.canEditDraft)
        let id = try #require(await session.compose(.reply))
        #expect(session.composers[id]?.to == "a@example.com" && session.composers[id]?.initialText.hasSuffix("> Body m2") == true)
        session.closed(id)
        #expect(session.composers.isEmpty)
        session.stop()
    }

    /// A conversation of four messages, with the user's answer in Sent and the last two unread.
    private func conversation(_ server: FakeJMAPServer) {
        server.addSendingLabels()
        server.link("alias1", "alias2", "alias3", "alias4")
        func add(_ id: String, _ from: String, _ to: String, _ subject: String, _ minute: Int, _ text: String, in box: String = "inbox", type: String = "text/plain", keywords: Set<String> = []) {
            let raw = "From: \(from)\r\nTo: \(to)\r\nSubject: \(subject)\r\nMessage-ID: <\(id)@x>\r\nContent-Type: \(type)\r\n\r\n\(text)"
            server.deliver(id, Data(raw.utf8), from: from, type: type, text: text, receivedAt: "2026-12-14T09:\(minute):00Z")
            server.setMailboxes(id, [box], keywords: keywords)
        }
        add("alias1", "Ada Byron <ada@example.org>", "me@example.com", "The harbour plans", 10, "Could we meet on Friday to look at the drawings?", keywords: ["$seen"])
        add("alias2", "Tess Ter <me@example.com>", "ada@example.org", "Re: The harbour plans", 20, "Friday works. Shall I bring the old maps as well?", in: "sent", keywords: ["$seen"])
        add("alias3", "Bob Okafor <bob@example.org>", "me@example.com, ada@example.org", "Re: The harbour plans", 30, String(repeating: "<p>Please do. The 1920 survey shows where the breakwater used to be.</p>", count: 6), type: "text/html")
        add("alias4", "Ada Byron <ada@example.org>", "me@example.com, bob@example.org", "Re: The harbour plans", 40, "Wonderful, see you both at nine.")
    }

    @Test func aConversationIsOneRowAndOpensWhole() async throws {
        let server = FakeJMAPServer(messages: 3)
        conversation(server)
        let session = try await signIn(server), window = host(SessionView(session: session))
        func cell() -> MessageCell? { find(MessageCell.self, in: window.contentView).first { $0.message?.conversation != nil } }
        try await settle(window) { cell()?.message?.conversation?.senders == "Ada, me, Bob" }
        #expect(session.list?.snapshot.count == 4 && cell()?.count.isHidden == false && cell()?.count.number == 4)
        #expect(find(MessageCell.self, in: window.contentView).filter { $0.message != nil && $0.message?.conversation == nil }.allSatisfy { $0.count.isHidden })

        let row = try #require(session.list?.snapshot.row(at: 0))
        session.select(message: row)
        let reader = session.reader
        try await settle(window) { reader.messages.count == 4 }
        #expect(reader.messages.map(\.isOpen) == [true, true, false, false] && reader.messages.map(\.id.id.rawValue) == ["alias4", "alias3", "alias2", "alias1"])
        try await settle(window) { find(WKWebView.self, in: window.contentView).filter { $0.frame.height != 80 }.count == 2 }
        let heights = find(WKWebView.self, in: window.contentView).map(\.frame.height).sorted()
        #expect(heights[0] > 24 && heights[0] < 80 && heights[1] > 150 && heights[1] < 500, "as tall as their text: \(heights)")
        // Opening it reads what's open.
        try await settle(window) { server.isSeen("alias3") && server.isSeen("alias4") && session.selectedFlags?.keywords.contains("$seen") == true }

        reader.messages[3].toggle()
        try await settle(window) { find(WKWebView.self, in: window.contentView).count == 3 }
        reader.messages[3].toggle()
        try await settle(window) { find(WKWebView.self, in: window.contentView).count == 2 }

        // Answers go to the newest message unless another is chosen.
        let newest = try #require(await session.compose(.replyAll))
        #expect(session.composers[newest]?.to == "Ada Byron <ada@example.org>, bob@example.org" || session.composers[newest]?.to.contains("ada@example.org") == true)
        let other = try #require(await session.compose(.reply, to: reader.messages[1]))
        #expect(session.composers[other]?.to.contains("bob@example.org") == true)
        session.closed(newest)
        session.closed(other)

        // A new answer joins in closed, and is still unread.
        server.link("alias1", "alias5")
        server.deliver("alias5", Data("From: Bob Okafor <bob@example.org>\r\nTo: me@example.com\r\nSubject: Re: The harbour plans\r\n\r\nHi".utf8), from: "bob@example.org", type: "text/plain", text: "One more thing", receivedAt: "2026-12-14T09:50:00Z")
        try await settle(window) { reader.messages.count == 5 && session.list?.snapshot.row(at: 0)?.id.rawValue == "alias5" }
        #expect(reader.messages[0].isOpen == false && !server.isSeen("alias5") && session.selectedMessage == row.key)
        #expect(session.selectedFlags?.keywords.contains("$seen") == false)

        // One message can go on its own, and the rest together.
        session.trash(reader.messages[2])
        try await settle(window) { reader.messages.map(\.id.id.rawValue) == ["alias5", "alias4", "alias2", "alias1"] }
        #expect(server.mailboxes(of: "alias3") == ["trash"])
        session.perform(.archive)
        try await settle(window) { session.list?.snapshot.count == 3 && server.mailboxes(of: "alias4") == ["archive"] }
        #expect(server.mailboxes(of: "alias2") == ["sent"] && session.selectedMessage != nil && session.selectedMessage != row.key)
        #expect(session.notice == nil)
        session.stop()
    }

    /// Delivers another message to the conversation that `linked` is in.
    private func answer(_ server: FakeJMAPServer, _ id: String, to linked: String, _ minute: Int, from: String = "bob@example.org", keywords: Set<String> = []) {
        server.link(linked, id)
        server.deliver(id, Data("From: \(from)\r\nTo: me@example.com\r\nSubject: Re: The harbour plans\r\n\r\nHi".utf8), from: from, type: "text/plain", text: "One more thing", receivedAt: "2026-12-14T09:\(minute):00Z")
        if !keywords.isEmpty { server.setMailboxes(id, ["inbox"], keywords: keywords) }
    }

    /// The scroll view around all messages of the conversation, and how far down it is.
    private func readingPlace(_ window: NSWindow) -> (view: NSScrollView, offset: CGFloat)? {
        var view: NSView? = find(WKWebView.self, in: window.contentView).first?.superview
        while let next = view, !(next is NSScrollView) { view = next.superview }
        return (view as? NSScrollView).map { ($0, $0.contentView.bounds.minY + $0.contentInsets.top) }
    }

    @Test func newMailDoesNotMoveWhatIsBeingRead() async throws {
        let server = FakeJMAPServer(messages: 3)
        conversation(server)
        // Too low to show everything.
        let session = try await signIn(server), window = host(SessionView(session: session), height: 380), reader = session.reader
        try await settle(window) { session.list?.snapshot.row(at: 0)?.conversation?.count == 4 }
        session.select(message: session.list?.snapshot.row(at: 0))
        try await settle(window) { find(WKWebView.self, in: window.contentView).filter { $0.frame.height != 80 }.count == 2 }
        // Off screen, WebKit never says that it has drawn, so the page appears only after a while.
        try await Task.sleep(for: .milliseconds(800))
        let page = try #require(reader.page)
        #expect(readingPlace(window)?.offset == 0, "opens at the top")
        /// Where the newest message that was there at first is on screen.
        func place() -> CGFloat? { find(WKWebView.self, in: window.contentView).map { $0.convert($0.bounds, to: nil).maxY }.max() }
        let start = try #require(place())

        // Even at the top, what's being read stays where it is.
        answer(server, "alias5", to: "alias1", 50)
        try await settle(window) { page.arrived.count == 1 && (readingPlace(window)?.offset ?? 0) > 1 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(place().map { abs($0 - start) < 1 } == true && page.arrived.count == 1, "\(place() ?? -1) \(start)")
        // Answers still go to what the user has seen.
        #expect(reader.newest?.id.id.rawValue == "alias4" && session.canReply)

        answer(server, "alias6", to: "alias1", 51)
        try await settle(window) { page.arrived.count == 2 }
        // The user's own answer and what was read elsewhere aren't news, but don't move anything either.
        answer(server, "alias7", to: "alias1", 52, from: "me@example.com", keywords: ["$seen"])
        try await settle(window) { page.messages.count == 7 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(page.arrived.count == 2 && place().map { abs($0 - start) < 1 } == true, "\(place() ?? -1) \(start)")

        // Back at the top, they've been seen.
        let scroll = try #require(readingPlace(window)).view
        scroll.contentView.scroll(to: .init(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(window) { page.arrived.isEmpty }
        #expect(readingPlace(window).map { $0.offset < 1 } == true && reader.newest?.id.id.rawValue == "alias7" && reader.page === page)
        session.stop()
    }

    @Test func aMessageOnItsOwnStaysUntilTheAnswerIsWanted() async throws {
        let server = FakeJMAPServer(messages: 3)
        let session = try await signIn(server), window = host(SessionView(session: session)), reader = session.reader
        session.select(message: session.list?.snapshot.row(at: 0))
        try await settle(window) { reader.newest?.contents != nil && !find(WKWebView.self, in: window.contentView).isEmpty }
        try await Task.sleep(for: .milliseconds(800))
        let page = try #require(reader.page), web = find(WKWebView.self, in: window.contentView)[0], first = page.messages[0].id
        #expect(page.isAlone)
        answer(server, "alias5", to: first.id.rawValue, 50)
        try await settle(window) { page.arrived.count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(page.isAlone && page.only?.id == first && page.messages.count == 2 && session.canReply)
        #expect(find(WKWebView.self, in: window.contentView).first === web, "not drawn again")
        page.showArrived()
        try await settle(window) { readingPlace(window) != nil && find(WKWebView.self, in: window.contentView).first !== web }
        #expect(!page.isAlone && page.arrived.isEmpty && readingPlace(window)?.offset == 0)
        session.stop()
    }

    /// What's missing is filled in where it belongs, in the same page.
    @Test func mailThatIsStillLoadingOpensWithPlaceholders() async throws {
        let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"], server = FakeJMAPServer(messages: 2)
        conversation(server)
        let session = try await signIn(server), window = host(SessionView(session: session)), reader = session.reader
        try await settle(window) { session.list?.snapshot.row(at: 0)?.conversation?.count == 4 }
        for (index, name, count) in [(1, "45-waiting", 1), (0, "46-waiting-conversation", 2)] {
            let row = try #require(session.list?.snapshot.row(at: index))
            server.hold("Email/get")
            session.select(message: row)
            try await settle(window) { reader.shown == row.key }
            try await Task.sleep(for: .milliseconds(600))
            window.layoutIfNeeded()
            let page = try #require(reader.page)
            #expect(page.messages.count { $0.isOpen && $0.contents == nil } == count && find(WKWebView.self, in: window.contentView).isEmpty)
            if let folder { try await save(window, name, to: folder) }
            server.release("Email/get")
            try await settle(window) { find(WKWebView.self, in: window.contentView).count == count }
            #expect(reader.page === page && session.canReply)
            try await Task.sleep(for: .milliseconds(700))
            if let folder { try await save(window, name + "-done", to: folder) }
        }
        // It says why there's no text, and the text comes by itself.
        server.setOffline(true)
        session.wake()
        let row = try #require(session.list?.snapshot.row(at: 2))
        session.select(message: row)
        try await settle(window) { reader.shown == row.key && reader.newest?.isHeldUp == true && session.accounts[0].sidebar.status == .offline }
        if let folder { try await save(window, "47-offline", to: folder) }
        server.setOffline(false)
        try await settle(window) { session.canReply }
        session.stop()
    }

    @Test func groupingCanBeTurnedOff() async throws {
        let server = FakeJMAPServer(messages: 3)
        conversation(server)
        let session = try await signIn(server)
        #expect(session.list?.snapshot.count == 4)
        session.select(message: session.list?.snapshot.row(at: 0))
        session.groupsConversations = false
        while session.list?.snapshot.count != 6 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(session.selectedMessage == nil)
        session.select(message: session.list?.snapshot.row(at: 0))
        while session.reader.messages.first?.contents == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(session.reader.messages.map(\.id.id.rawValue) == ["alias4"])
        session.perform(.archive)
        while server.mailboxes(of: "alias4") != ["archive"] { try await Task.sleep(for: .milliseconds(5)) }
        #expect(server.mailboxes(of: "alias1") == ["inbox"])
        session.groupsConversations = true
        session.select(.label(.first, LabelID(rawValue: "drafts")))
        #expect(session.list?.queries[.first]?.groupsConversations == false)
        session.stop()

        let settings = try #require(UserDefaults(suiteName: "bunkerli-test-grouping"))
        defer { settings.removePersistentDomain(forName: "bunkerli-test-grouping") }
        var environment = AppModel.Environment()
        (environment.storage, environment.keys, environment.settings) = (InMemory(), InMemory(), settings)
        #expect(AppModel(environment: environment).groupsConversations)
        AppModel(environment: environment).groupsConversations = false
        #expect(!AppModel(environment: environment).groupsConversations)
        #expect(AppModel(environment: environment).messageColors == .adjusted)
        AppModel(environment: environment).messageColors = .inverted
        #expect(AppModel(environment: environment).messageColors == .inverted)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] != nil))
    func saveConversationPictures() async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["BUNKERLI_RENDER"])
        let server = FakeJMAPServer(messages: 3)
        conversation(server)
        server.deliver("secret", try sample("pgp-encrypted-signed.eml"), from: "noor@example.org", type: "multipart/encrypted", receivedAt: "2026-12-14T09:45:00Z")
        let keys = KeyStore(storage: nil)
        for file in ["me.sec.asc", "noor.pub.asc"] { try await keys.importFile(try sample(file)) }
        let session = try await signIn(server, keys: keys), window = host(SessionView(session: session))
        try await settle(window) { session.list?.snapshot.row(at: 1)?.conversation?.senders == "Ada, me, Bob" }
        session.select(message: session.list?.snapshot.row(at: 1))
        try await settle(window) { find(WKWebView.self, in: window.contentView).filter { $0.frame.height != 80 }.count == 2 }
        try await Task.sleep(for: .milliseconds(800))
        try await save(window, "40-conversation", to: folder)
        window.appearance = NSAppearance(named: .darkAqua)
        try await save(window, "41-conversation-dark", to: folder)
        window.appearance = nil
        session.select(message: session.list?.snapshot.row(at: 0))
        try await settle(window) { session.reader.newest?.contents?.security.signature == .valid(by: "noor@example.org") }
        try await Task.sleep(for: .milliseconds(1200))
        try await save(window, "42-verified", to: folder)
        session.select(message: session.list?.snapshot.row(at: 1))
        try await settle(window) { session.reader.messages.count == 4 }
        try await Task.sleep(for: .milliseconds(800))
        window.setContentSize(.init(width: 1180, height: 380))
        session.reader.messages[1].toggle()
        try await settle(window) { find(WKWebView.self, in: window.contentView).filter { $0.frame.height != 80 }.count == 2 }
        answer(server, "alias5", to: "alias1", 50)
        try await settle(window) { session.reader.page?.arrived.count == 1 }
        try await save(window, "43-new-message", to: folder)
        server.deliver("rest", try sample("stalwart-pgp.eml"), from: "mira@example.com", type: "multipart/encrypted", receivedAt: "2026-12-14T09:55:00Z")
        try await settle(window) { session.list?.snapshot.row(at: 0)?.sender?.email == "mira@example.com" }
        session.select(message: session.list?.snapshot.row(at: 0))
        try await settle(window) { session.reader.newest?.contents?.security.encryptedBy == .server }
        try await Task.sleep(for: .milliseconds(1200))
        try await save(window, "44-encrypted-at-rest", to: folder)
        session.stop()
    }

    private struct InMemory: AccountStorage, KeyStorage {
        func load() async throws -> [StoredAccount] { [] }
        func save(_ accounts: [StoredAccount]) async throws {}
        func load() throws -> [StoredKey] { [] }
        func save(_ key: StoredKey) throws {}
        func delete(_ id: String) throws {}
    }

    private nonisolated static let adaKey = Mutex<Data?>(nil)
    private struct AdaHasAKey: KeyDirectory {
        func openPGPKey(for address: String) async throws -> Data? { address == "ada@example.org" ? adaKey.withLock { $0 } : nil }
    }

    /// One server for each of the two accounts.
    private struct TwoServers: HTTPTransport {
        let home = FakeJMAPServer(), studio = FakeJMAPServer()
        private func server(_ request: URLRequest) -> FakeJMAPServer {
            let header = request.value(forHTTPHeaderField: "Authorization")?.dropFirst(6) ?? ""
            return String(decoding: Data(base64Encoded: String(header)) ?? Data(), as: UTF8.self).hasPrefix("tess") ? studio : home
        }
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await server(request).data(for: request) }
        func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, any Error>, HTTPURLResponse) {
            try await server(request).lines(for: request)
        }
    }

    /// Two accounts with mail that came through aliases and forwarding services, and encrypted mail.
    private func appWithMail() async throws -> AppModel {
        Self.adaKey.withLock { $0 = try? OpenPGP.readKeys(OpenPGP.makeKey(for: "Ada Byron <ada@example.org>"), password: "").first?.data }
        var environment = AppModel.Environment()
        environment.storage = InMemory()
        environment.keys = InMemory()
        environment.directory = AdaHasAKey()
        environment.cacheFile = { _ in nil }
        environment.outboxFile = { _ in nil }
        let servers = TwoServers()
        for server in [servers.home, servers.studio] { server.addSendingLabels() }
        servers.studio.setIdentities([["id": "i3", "name": "Tess Ter", "email": "tess@studio.example"]])
        func deliver(in server: FakeJMAPServer? = nil, _ id: String, _ from: String, _ to: String, _ subject: String, _ minute: Int, type: String = "text/plain", text: String = "", domain: String = "") {
            let raw = """
                Received: from x by mx.example.com; Mon, 14 Dec 2026 09:30:05 +0000
                Authentication-Results: mx.example.com; dmarc=pass header.from=\(domain)
                From: \(from)
                To: \(to)
                Subject: \(subject)
                Content-Type: \(type)

                \(text)
                """.replacing("\n", with: "\r\n")
            (server ?? servers.home).deliver(id, Data(raw.utf8), from: from, type: type, text: text, receivedAt: "2026-12-14T09:\(minute):00Z")
        }
        deliver("alias1", "Bob Okafor <bob@example.org>", "me@example.com", "Lunch on Thursday?", 10, text: "The usual place at noon, unless it rains.")
        deliver("alias2", "Corner Books <orders@books.example>", "sales@example.com", "Your order has shipped", 20, text: "It should arrive on Wednesday.")
        deliver("alias3", "\"Ada Byron <ada@example.org> [via Relay]\" <x1@mozmail.com>", "q7@mozmail.com", "The harbour plans", 30, text: "Here are the drawings we talked about.", domain: "mozmail.com")
        deliver("alias4", "Noor Haddad <noor@example.org>", "me@example.com", "...", 40, type: "multipart/encrypted; protocol=\"application/pgp-encrypted\"")
        deliver(in: servers.studio, "alias5", "Mina Park <mina@example.org>", "tess@studio.example", "Proofs for the spring catalogue", 35, text: "Page four still needs its caption.")
        environment.transport = servers
        let app = AppModel(environment: environment)
        await app.start()
        return app
    }

    private func addAccounts(to app: AppModel) async throws -> SessionModel {
        let url = FakeJMAPServer.sessionURL.absoluteString
        _ = try #require(await app.add(email: "me@example.com", password: "x", server: url, name: "Home"))
        _ = try #require(await app.add(email: "tess@studio.example", password: "x", server: url, name: "Studio"))
        let session = try #require(app.session)
        while session.list?.snapshot.count != 5 || session.list?.snapshot.row(at: 2)?.origin == nil || session.list?.snapshot.row(at: 3)?.origin == nil
            || session.accounts.contains(where: { $0.serverIdentities.isEmpty || $0.sidebar.status != .live }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        return session
    }

    @Test func listShowsSendersAndAccounts() async throws {
        let app = try await appWithMail(), session = try await addAccounts(to: app)
        app.finishSetup()
        let window = host(MailWindow(app: app))
        func text(_ cell: MessageCell) -> [String] { find(NSTextField.self, in: cell).map(\.stringValue) }
        func cell(_ sender: String) -> MessageCell? { find(MessageCell.self, in: window.contentView).first { text($0).contains(sender) } }
        try await settle(window) { cell("Bob Okafor") != nil && cell("Noor Haddad") != nil }
        let noor = try #require(cell("Noor Haddad")), ada = try #require(cell("Ada Byron"))
        let bob = try #require(cell("Bob Okafor")), mina = try #require(cell("Mina Park"))
        // The list says nothing about encryption or aliases. That's in the open message.
        #expect(!text(noor).contains("Encrypted message") && !find(NSImageView.self, in: noor).contains { !$0.isHidden && $0.image?.accessibilityDescription == "Encrypted" })
        #expect(!find(NSImageView.self, in: ada).contains { $0.image === NSImage.incognito })
        let origins = (0..<5).compactMap { session.list?.snapshot.row(at: $0)?.origin?.text }
        #expect(Set(origins) == ["Sent to your alias q7@mozmail.com and passed on by Firefox Relay", "Sent to your alias sales@example.com"])
        #expect(text(bob).contains("Home") && text(mina).contains("Studio") && !bob.accountTag.isHidden)
        app.update(app.accounts[1].id) { $0.name = "Workshop" }
        try await settle(window) { cell("Mina Park").map { text($0).contains("Workshop") } ?? false }

        // Account names in the sidebar can't be chosen, and everything else can.
        try await settle(window) { session.sidebar.rows.count > 10 }
        let sidebar = try #require(find(NSTableView.self, in: window.contentView).first { $0.accessibilityLabel() == "Accounts and labels" })
        let row = try #require(session.sidebar.rows.firstIndex { if case .account = $0 { true } else { false } })
        #expect(sidebar.delegate?.tableView?(sidebar, shouldSelectRow: row) == false && sidebar.delegate?.tableView?(sidebar, shouldSelectRow: row + 1) == true)

        // Clicking an account's name hides its labels, and that's kept.
        func accounts() -> [String] { session.sidebar.rows.compactMap { if case .account(let style, _) = $0 { style.name } else { nil } } }
        func labels(_ account: String) -> [String] {
            var names: [String] = []
            for row in session.sidebar.rows { if case .label(let style, let label, _) = row, style.name == account { names.append(label.name) } }
            return names
        }
        let home = labels("Home"), count = session.sidebar.rows.count
        try #require(home.count > 2)
        (sidebar.delegate as? SidebarTable.Controller)?.toggle(at: row)
        try await settle(window) { session.sidebar.rows.count == count - home.count }
        #expect(labels("Home").isEmpty && app.accounts[0].sidebar.isCollapsed && !labels("Workshop").isEmpty)
        let chevron = try #require((sidebar.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarTable.Cell)?.chevron)
        #expect(chevron.image?.accessibilityDescription == "Show folders" && !chevron.isHidden)
        (sidebar.delegate as? SidebarTable.Controller)?.toggle(at: row)
        try await settle(window) { labels("Home") == home }

        // A label with others inside folds with its arrow, and keeps that.
        let work = try #require(session.sidebar.rows.firstIndex { if case .label(_, let label, .some(false)) = $0 { true } else { false } })
        guard case .label(let workStyle, let workLabel, _) = session.sidebar.rows[work] else { return }
        let inside = labels(workStyle.name).count
        (sidebar.delegate as? SidebarTable.Controller)?.toggle(at: work)
        try await settle(window) { labels(workStyle.name).count < inside }
        #expect(app.accounts.first { $0.id == workStyle.id }?.sidebar.folded == [workLabel.id])
        let arrow = try #require((sidebar.view(atColumn: 0, row: work, makeIfNecessary: true) as? SidebarTable.Cell)?.chevron)
        #expect(!arrow.isHidden && arrow.image?.accessibilityDescription == "Show folders")
        arrow.performClick(nil)
        try await settle(window) { labels(workStyle.name).count == inside }

        // Settings chooses which labels, in which order, and the order of the accounts.
        let inbox = try #require(session.account(app.accounts[0].id)?.sidebar.labels.labels.first { $0.name == home[0] })
        app.update(app.accounts[0].id) { $0.sidebar.hidden = [inbox.id] }
        try await settle(window) { labels("Home") == Array(home.dropFirst()) }
        app.update(app.accounts[0].id) { $0.sidebar = .init(order: [home.last!, home[0]].compactMap { name in session.account(app.accounts[0].id)?.sidebar.labels.labels.first { $0.name == name }?.id }) }
        try await settle(window) { labels("Home").prefix(2) == [home.last!, home[0]] }
        app.moveAccount(app.accounts[1].id, to: 0)
        try await settle(window) { accounts() == ["Workshop", "Home"] }
        #expect(app.accounts.map(\.name) == ["Workshop", "Home"] && session.accounts.map(\.style.name) == ["Workshop", "Home"])

        let settings = host(AccountsView(app: app, selection: app.accounts[1].id, tab: .folders), width: 760, height: 560)
        func folderTable() -> NSTableView? { find(NSTableView.self, in: settings.contentView).first { $0.accessibilityLabel() == "Folders" } }
        try await settle(settings) { folderTable()?.numberOfRows == home.count }
        let folders = try #require(folderTable())
        let first = try #require(folders.view(atColumn: 0, row: 0, makeIfNecessary: true) as? FolderTable.Cell)
        #expect(first.checkbox.title == home.last! && first.checkbox.state == .on)
        if let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] {
            try await save(settings, "50-folders", to: folder)
            (sidebar.delegate as? SidebarTable.Controller)?.toggle(at: 0 + (session.sidebar.rows.firstIndex { if case .account = $0 { true } else { false } } ?? 0))
            try await settle(window) { session.sidebar.rows.contains { if case .account(_, true) = $0 { true } else { false } } }
            try await save(window, "51-collapsed", to: folder)
        }
        session.stop()
    }

    @Test func movesFoldersInSettings() async throws {
        func label(_ id: String, _ depth: Int = 0, parent: String? = nil) -> MailLabel {
            MailLabel(id: LabelID(rawValue: id), parentID: parent.map(LabelID.init(rawValue:)), name: id, role: nil, unread: 0, total: 0, depth: depth)
        }
        let labels = [label("inbox"), label("work"), label("a", 1, parent: "work"), label("trips")]
        let rows = await FolderRow.make(labels, SidebarSettings(hidden: [LabelID(rawValue: "work")]))
        #expect(rows.map(\.isShown) == [true, false, true, true] && rows.map(\.isUnderHidden) == [false, false, true, false])
        let order = await FolderRow.order(rows, moving: LabelID(rawValue: "trips"), to: 0)
        #expect(order.map(\.rawValue) == ["trips", "inbox", "work", "a"])
        #expect(await FolderRow.order(rows, moving: LabelID(rawValue: "inbox"), to: 4).map(\.rawValue) == ["work", "a", "trips", "inbox"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] != nil))
    func saveGmailPictures() async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["BUNKERLI_RENDER"]), gmail = FakeGmail()
        for name in ["Receipts", "Travel", "Travel/Lisbon"] { gmail.addLabel(name) }
        let mail: [(String, String, String, Set<String>, Set<String>)] = [
            ("Bob Okafor <bob@example.org>", "Lunch on Thursday?", "The usual place at noon, unless it rains.", ["\\Inbox"], []),
            ("Corner Books <orders@books.example>", "Your order has shipped", "It should arrive on Wednesday.", ["\\Inbox", "Receipts"], ["\\Seen"]),
            ("Mina Park <mina@example.org>", "Tickets to Lisbon", "Two seats by the window, as you asked.", ["\\Inbox", "\\Important", "Travel/Lisbon"], ["\\Flagged"]),
        ]
        for (number, (from, subject, text, labels, flags)) in mail.enumerated() {
            gmail.deliver("From: \(from)\nTo: me@gmail.com\nDelivered-To: me@gmail.com\nSubject: \(subject)\n\n\(text)\n", labels: labels, flags: flags, date: Date(timeIntervalSince1970: 1_797_240_000 + Double(number) * 600))
        }
        var environment = AppModel.Environment()
        environment.storage = InMemory()
        environment.keys = InMemory()
        environment.directory = AdaHasAKey()
        environment.cacheFile = { _ in nil }
        environment.outboxFile = { _ in nil }
        environment.indexFile = { _ in nil }
        environment.streams = gmail
        let app = AppModel(environment: environment)
        await app.start()
        try await save(host(AccountsView(app: app, isFirstScreen: true, newKind: .gmail), width: 820, height: 600), "40-gmail-setup", to: folder)
        _ = await app.add(.gmail, email: "me@gmail.com", password: "wrong")
        try await save(host(AccountsView(app: app, isFirstScreen: true, newKind: .gmail), width: 820, height: 600), "41-gmail-refused", to: folder)
        _ = try #require(await app.add(.gmail, email: "me@gmail.com", password: "abcdefghijklmnop", name: "Gmail"))
        try await save(host(AccountsView(app: app, isFirstScreen: true), width: 820, height: 600), "42-gmail-account", to: folder)
        app.finishSetup()
        let session = try #require(app.session), window = host(MailWindow(app: app))
        try await settle(window) { session.list?.snapshot.row(at: 0) != nil && session.sidebar.rows.count > 8 }
        session.select(message: session.list?.snapshot.row(at: 0))
        try await settle(window) { session.reader.state.isLoaded }
        try await save(window, "43-gmail-inbox", to: folder)
        session.stop()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] != nil))
    func saveAccountPictures() async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["BUNKERLI_RENDER"])
        let app = try await appWithMail()
        try await save(host(MailWindow(app: app), width: 820, height: 600), "30-first-screen", to: folder)
        let session = try await addAccounts(to: app), id = app.accounts[0].id
        app.update(id) { $0.aliases.added = ["old@example.net", "*@tess.example"] }
        try await save(host(AccountsView(app: app, isFirstScreen: true), width: 820, height: 600), "31-account", to: folder)
        try await save(host(AccountsView(app: app, isFirstScreen: true, tab: .aliases), width: 820, height: 600), "32-aliases", to: folder)
        app.finishSetup()
        let window = host(MailWindow(app: app))
        try await settle(window) { session.sidebar.rows.count > 10 }
        session.select(message: session.list?.snapshot.row(at: 2))
        try await settle(window) { session.reader.state.isLoaded }
        try await save(window, "33-inbox", to: folder)
        window.appearance = NSAppearance(named: .darkAqua)
        session.select(message: session.list?.snapshot.row(at: 3))
        try await settle(window) { if case .loaded(let message) = session.reader.state { message.id.rawValue == "alias2" } else { false } }
        try await save(window, "34-inbox-dark", to: folder)
        window.appearance = nil
        session.select(.allMail)
        try await settle(window) { session.listPlace == .allMail && session.list?.snapshot.row(at: 0) != nil }
        try await save(window, "52-all-mail", to: folder)
        session.select(.allInboxes)
        session.searchText = "harbour"
        try await settle(window) { session.showsResults && !session.isSearching }
        try await save(window, "53-search-everywhere", to: folder)
        session.select(.allInboxes)
        try await settle(window) { session.searchPlace == .allInboxes && !session.isSearching }
        try await save(window, "54-search-inboxes", to: folder)
        session.searchText = ""
        let (model, composing, _) = try await compose(session)
        model.to = "Ada Byron <ada@example.org>"
        model.subject = "The harbour plans"
        try await settle(composing) { model.status.recipientKeys?.to.found == 1 }
        try await save(composing, "35-recipient-key", to: folder)
        model.cc = "bob@example.org, Ada Byron <ada@example.org>"
        try await settle(composing) { model.status.recipientKeys?.cc.total == 2 }
        try await app.keys.store.importFile(try sample("me.sec.asc"))
        try await settle(composing) { model.status.recipientKeys?.to.found == 1 }
        model.cc = "Ada Byron <ada@example.org>"
        let encrypted = host(ComposeView(model: model) {}, width: 680, height: 560)
        try await settle(encrypted) { model.status.encryption.isEncrypted && model.status.recipientKeys != nil }
        try await save(encrypted, "38-encrypted", to: folder)
        model.cc = "bob@example.org, Ada Byron <ada@example.org>"
        try await settle(composing) { model.status.recipientKeys?.cc.total == 2 }
        try await save(encrypted, "36-recipient-keys-mixed", to: folder)
        try await save(host(SettingsView(app: app), width: 820, height: 600), "37-settings", to: folder)
        await model.discard()
        session.stop()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BUNKERLI_RENDER"] != nil))
    func savePictures() async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["BUNKERLI_RENDER"])
        let file = URL(filePath: #filePath).appending(path: "../../../.test-server.json").standardized
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: file))
        let client = try JMAPClient(sessionURL: config.url, credentials: StaticCredential.basic(user: config.user, password: config.password))
        let keys = KeysModel(store: KeyStore(storage: nil))
        try await save(host(KeySettings(model: keys), width: 520, height: 380), "11-settings-empty", to: folder)
        for file in ["me.sec.asc", "noor.pub.asc", "me-no-password.p12"] { await keys.importFile(try sample(file)) }
        keys.start()
        try await save(host(KeySettings(model: keys), width: 520, height: 380), "12-settings", to: folder)
        let session = makeSession(client, keys: keys.store)
        let window = host(SessionView(session: session))
        try await settle(window) { session.list?.snapshot.row(at: 5) != nil && session.accounts[0].sidebar.status == .live }
        try await save(window, "0-empty", to: folder)
        for index in 0..<6 {
            let row = try #require(session.list?.snapshot.row(at: index))
            session.select(message: row)
            try await settle(window) { if case .loaded(let message) = session.reader.state { message.id == row.id } else { false } }
            try await save(window, "\(index + 1)-message", to: folder)
        }
        let fields = find(NSSearchField.self, in: window.contentView?.superview)
        let field = try #require(fields.first)
        #expect(window.makeFirstResponder(field))
        session.searchText = "harbours"
        try await settle(window) { session.showsResults && !session.isSearching && session.list?.snapshot.row(at: 0) != nil }
        try await save(window, "9-search", to: folder)
        session.searchText = "nothingmatchesthis"
        try await settle(window) { session.list?.snapshot.count == 0 }
        try await save(window, "10-no-results", to: folder)
        session.searchText = ""
        window.appearance = NSAppearance(named: .darkAqua)
        session.select(message: session.list?.snapshot.row(at: 0))
        try await settle(window) { session.reader.state.isLoaded }
        try await save(window, "7-dark", to: folder)
        

        // A reply, with a file and a mistake in the recipients. Nothing here is sent or saved.
        let reply = try #require(await session.compose(.replyAll))
        let model = try #require(session.composers[reply])
        let composing = host(ComposeView(model: model) {}, width: 680, height: 560)
        model.attach([URL(filePath: #filePath)])
        try await settle(composing) { !model.status.attachments.isEmpty && !model.senders.isEmpty }
        try await save(composing, "13-reply", to: folder)
        model.to += ", bo"
        await model.send()
        composing.appearance = NSAppearance(named: .darkAqua)
        try await settle(composing) { model.status.problem != nil }
        try await save(composing, "14-reply-problem", to: folder)
        try await save(
            host(LabelPicker(session: session, model: LabelPickerModel(labels: session.accounts[0].sidebar.labels)) {}, width: 260, height: 320),
            "15-labels", to: folder)
        await model.discard()
        session.stop()

        let ownKeys = KeyStore(storage: nil)
        for file in ["me.sec.asc", "noor.pub.asc"] { try await ownKeys.importFile(try sample(file)) }
        let locked = try await signIn(FakeJMAPServer(messages: 12), keys: ownKeys)
        let (secret, secretWindow, _) = try await compose(locked)
        secret.to = "Noor Haddad <noor@example.org>"
        secret.subject = "The harbour hut"
        try await settle(secretWindow) { secret.encryptionText?.isEncrypted == true }
        try await save(secretWindow, "18-encrypted", to: folder)
        locked.stop()
        let keysModel = KeysModel(store: ownKeys)
        keysModel.identities = [.init(id: "1", name: "Tess Ter", email: "tess@example.com", signature: "")]
        keysModel.start()
        while keysModel.keys.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        try await save(host(KeySettings(model: keysModel), width: 760, height: 520), "19-keys", to: folder)
        try await save(host(MakeKeyView(model: keysModel), width: 420, height: 260), "20-make-key", to: folder)
        try await save(host(BackUpKeyView(model: keysModel, key: keysModel.keys[0]), width: 420, height: 240), "21-backup", to: folder)

        let server = FakeJMAPServer(messages: 12), other = try await signIn(server)
        server.refuseSending("forbiddenFrom")
        let (failing, _, _) = try await compose(other)
        failing.to = "ada@example.org"
        failing.subject = "Harbour plans"
        await failing.send()
        while other.accounts[0].outgoing.items.first?.needsAttention != true { try await Task.sleep(for: .milliseconds(5)) }
        try await save(host(SessionView(session: other)), "16-outbox", to: folder)
        try await save(host(OutboxList(session: other), width: 340, height: 160), "17-outbox-list", to: folder)
        other.stop()
    }
}

extension ReaderModel.State {
    fileprivate var isLoaded: Bool { if case .loaded = self { true } else { false } }
}
#endif
