import MailEngine
import MailPresentation
import SwiftUI
import WebKit

/// Shows a message body in WebKit's separate, sandboxed process.
///
/// Mail is hostile input, so several layers overlap: scripts are off, the content security policy
/// allows no remote sources, a content rule list blocks every request, and navigation is refused.
/// Nothing is stored between messages.
@MainActor
struct MessageBodyView {
    let message: ReadableMessage
    let allowsRemoteImages: Bool
    /// For mail on a white page while the system is dark. Attachments are shown as they are.
    var colors = MessageColors.original
    let loadAttachment: (MessageContent.Attachment) async throws -> Data
    let onLink: (URL) -> Void
    let onFailure: () -> Void
    /// Reports how tall the whole message is, so that it can be shown without scrolling by itself.
    var onHeight: ((CGFloat) -> Void)?
    var onDrawn: () -> Void = {}
    @Environment(\.colorScheme) private var scheme

    func makeCoordinator() -> MessageBodyController { .ready() }

    fileprivate func update(_ controller: MessageBodyController) {
        controller.loadAttachment = loadAttachment
        controller.onLink = onLink
        controller.onFailure = onFailure
        controller.onHeight = onHeight
        controller.onDrawn = onDrawn
        controller.show(message, allowsRemoteImages: allowsRemoteImages, colors: colors, isDark: scheme == .dark)
    }
}

#if os(macOS)
extension MessageBodyView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { context.coordinator.webView }
    func updateNSView(_ view: WKWebView, context: Context) { update(context.coordinator) }
}
#else
extension MessageBodyView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { context.coordinator.webView }
    func updateUIView(_ view: WKWebView, context: Context) { update(context.coordinator) }
}
#endif

@MainActor
final class MessageBodyController: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
    static let scheme = "bunkerli-message"
    private static let maxInlineImageBytes = 20 << 20

    var webView: WKWebView { view }
    private let view: BodyWebView
    var loadAttachment: (MessageContent.Attachment) async throws -> Data = { _ in throw CancellationError() }
    var onLink: (URL) -> Void = { _ in }
    var onFinish: () -> Void = {}
    var onFailure: () -> Void = {}
    /// The message has its height and is on screen.
    var onDrawn: () -> Void = {}
    var onHeight: ((CGFloat) -> Void)? { didSet { view.passesOnScrolling = onHeight != nil } }

    // MARK: - Starting WebKit early

    /// Starting WebKit's process takes longer than everything else about opening a message. So a few are always
    /// waiting, and each is used for one message only, to keep messages apart.
    private static var spares: [MessageBodyController] = []
    private static let maxSpares = 2
    private static var refilling: Task<Void, Never>?

    static func ready() -> MessageBodyController {
        defer { prepare(after: .milliseconds(700)) }
        return spares.isEmpty ? MessageBodyController() : spares.removeFirst()
    }

    /// Adds what's missing, one at a time, and not while a message is being opened.
    static func prepare(after delay: Duration = .zero) {
        refilling?.cancel()
        refilling = Task {
            try? await Task.sleep(for: delay)
            _ = try? await rules(allowingRemoteImages: false)
            while !Task.isCancelled, spares.count < maxSpares {
                let spare = MessageBodyController()
                spare.webView.load(URLRequest(url: URL(string: "\(scheme)://message/0")!))
                spares.append(spare)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private var shown: (id: MessageID, remote: Bool, look: MessageLook)?
    private var message: ReadableMessage?
    /// Shown in place of a message.
    private var pdf: Data?
    private var allowsRemoteImages = false
    private var loads = 0
    private var loading: Task<Void, Never>?
    private var active: [ObjectIdentifier: Task<Void, Never>] = [:]

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsAirPlayForMediaPlayback = false
        let relay = SchemeRelay()
        config.setURLSchemeHandler(relay, forURLScheme: Self.scheme)
        config.setURLSchemeHandler(relay, forURLScheme: "cid")
        // Not empty, because iOS would make the page tiny to fit, and measure it like that.
        view = BodyWebView(frame: .init(x: 0, y: 0, width: 390, height: 600), configuration: config)
        super.init()
        relay.target = self
        view.onWidth = { [weak self] in self?.measure() }
        webView.navigationDelegate = self
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = false
        #if os(macOS)
        webView.setAccessibilityLabel("Message body")
        #else
        webView.accessibilityLabel = "Message body"
        #endif
    }

    func show(_ message: ReadableMessage, allowsRemoteImages: Bool, colors: MessageColors = .original, isDark: Bool = false) {
        let look = MessageLook(isOnWhite: message.document.isOnWhite, isDark: isDark, colors: colors)
        if let shown, shown == (message.id, allowsRemoteImages, look) { return }
        let isSame = shown?.id == message.id
        shown = (message.id, allowsRemoteImages, look)
        load(message, nil, allowsRemoteImages, look, keepsPlace: isSame)
    }

    /// WebKit draws it in its own process, so a harmful file can't do anything here.
    func show(pdf: Data) {
        guard self.pdf != pdf else { return }
        load(nil, pdf, false, .system)
    }

    private func load(_ message: ReadableMessage?, _ pdf: Data?, _ allowsRemoteImages: Bool, _ look: MessageLook, keepsPlace: Bool = false) {
        loading?.cancel()
        loading = Task {
            // Without the rules, show nothing rather than show it less protected.
            let rules: WKContentRuleList
            do {
                guard let compiled = try await Self.rules(allowingRemoteImages: allowsRemoteImages) else { throw CancellationError() }
                rules = compiled
            } catch {
                if !Task.isCancelled { onFailure() }
                return
            }
            var scripts = look.scripts(showsRemoteImages: allowsRemoteImages)
            // The system can turn dark while the user is reading.
            if keepsPlace, let y = try? await webView.evaluateJavaScript("scrollY", in: nil, contentWorld: .defaultClient) as? Double, y > 0 {
                scripts.append(WKUserScript(source: "scrollTo(0, \(y))", injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
            }
            guard !Task.isCancelled else { return }
            (self.message, self.pdf) = (message, pdf)
            self.allowsRemoteImages = allowsRemoteImages
            setAppearance(look)
            webView.configuration.userContentController.removeAllUserScripts()
            scripts.forEach(webView.configuration.userContentController.addUserScript)
            webView.configuration.userContentController.removeAllContentRuleLists()
            webView.configuration.userContentController.add(rules)
            loads += 1
            hasFinished = false
            webView.load(URLRequest(url: URL(string: "\(Self.scheme)://message/\(loads)")!))
        }
    }

    private func setAppearance(_ look: MessageLook) {
        #if os(macOS)
        webView.appearance = look.isLight ? NSAppearance(named: .aqua) : nil
        if look.isDarkened { webView.underPageBackgroundColor = NSColor(white: 0.12, alpha: 1) }
        #else
        webView.overrideUserInterfaceStyle = look.isLight ? .light : .unspecified
        if look.isDarkened { webView.underPageBackgroundColor = UIColor(white: 0.12, alpha: 1) }
        #endif
        if !look.isDarkened { webView.underPageBackgroundColor = nil }
    }

    private static var compiled: [Bool: WKContentRuleList] = [:]

    static func rules(allowingRemoteImages: Bool) async throws -> WKContentRuleList? {
        if let rules = compiled[allowingRemoteImages] { return rules }
        let images = #",{"trigger":{"url-filter":"^https://","resource-type":["image"]},"action":{"type":"ignore-previous-rules"}}"#
        // One rule per scheme, because these patterns can't contain alternatives.
        let local = [scheme, "cid", "data"].map {
            #",{"trigger":{"url-filter":"^\#($0):"},"action":{"type":"ignore-previous-rules"}}"#
        }
        let json = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}"# + local.joined()
            + (allowingRemoteImages ? images : "") + "]"
        let rules = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: allowingRemoteImages ? "mail-images-1" : "mail-1", encodedContentRuleList: json)
        compiled[allowingRemoteImages] = rules
        return rules
    }

    // MARK: - Serving the message

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
        if let pdf, url.scheme == Self.scheme { return respond(task, url, pdf, type: "application/pdf") }
        if loads == 0, url.scheme == Self.scheme { return respond(task, url, Data(), type: "text/html; charset=utf-8") }
        guard let message else { return task.didFailWithError(URLError(.badURL)) }
        if url.scheme == Self.scheme {
            respond(task, url, message.document.html, type: "text/html; charset=utf-8")
            return
        }
        let name = url.absoluteString.dropFirst("cid:".count).removingPercentEncoding ?? ""
        guard let image = message.inlineImages[name], image.size <= Self.maxInlineImageBytes else {
            return task.didFailWithError(URLError(.fileDoesNotExist))
        }
        let id = ObjectIdentifier(task)
        active[id] = Task {
            let data = try? await loadAttachment(image)
            // WebKit raises an exception if a stopped task gets an answer.
            guard !Task.isCancelled, active.removeValue(forKey: id) != nil else { return }
            if let data { respond(task, url, data, type: image.type) } else { task.didFailWithError(URLError(.cannotLoadFromNetwork)) }
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        active.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }

    private func respond(_ task: any WKURLSchemeTask, _ url: URL, _ data: Data, type: String) {
        let headers = [
            "Content-Type": type, "Content-Length": String(data.count), "X-Content-Type-Options": "nosniff",
            "Content-Security-Policy": MessageDocument.contentSecurityPolicy(allowingRemoteImages: allowsRemoteImages),
            "Referrer-Policy": "no-referrer", "X-DNS-Prefetch-Control": "off",
        ]
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
        task.didReceive(data)
        task.didFinish()
    }

    // MARK: - Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if url.scheme == Self.scheme, action.targetFrame?.isMainFrame == true, action.navigationType != .linkActivated {
            return .allow
        }
        if action.navigationType == .linkActivated, ["http", "https", "mailto"].contains(url.scheme?.lowercased()) {
            onLink(url)
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard loads > 0, webView.url?.lastPathComponent == String(loads) else { return }  // An empty one that was waiting.
        hasFinished = true
        measure()
        onFinish()
        if onHeight == nil { reportDrawn() }
    }

    // MARK: - Height

    private var hasFinished = false

    /// Only when the message or its width changes, and never because of the height. A page can be made
    /// to always want a bit more than it has.
    private func measure(then done: (() -> Void)? = nil) {
        guard hasFinished, let onHeight else { return }
        let script = "Math.max(document.documentElement.getBoundingClientRect().height, document.body.scrollHeight)"
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self, webView] result in
            guard let self, case .success(let value) = result, let height = value as? Double, height.isFinite else { return }
            #if os(macOS)
            let scale = 1.0
            #else
            let scale = webView.scrollView.zoomScale  // Wide mail is made smaller to fit.
            #endif
            onHeight(CGFloat((height * scale).rounded(.up)))
            if let done { done() } else { self.reportDrawn() }
        }
    }

    /// Two frames later, what WebKit drew for the new height has arrived. It's our own script, not the message's.
    private func reportDrawn() {
        let load = loads
        Task {
            try? await Task.sleep(for: .milliseconds(10))  // The new height takes effect first.
            _ = try? await webView.callAsyncJavaScript(
                "await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))", arguments: [:], in: nil, contentWorld: .defaultClient)
            guard load == loads else { return }
            // Once more, because iOS may have changed the scale while drawing. Only once, so it can't go on forever.
            if onHeight == nil { onDrawn() } else { measure(then: onDrawn) }
        }
    }
}

#if os(macOS)
/// Lets the page around it scroll when the message itself is shown whole.
private final class BodyWebView: WKWebView {
    var passesOnScrolling = false
    var onWidth: () -> Void = {}

    override func scrollWheel(with event: NSEvent) {
        // Wide messages can still be moved sideways.
        if passesOnScrolling, abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) { nextResponder?.scrollWheel(with: event) } else {
            super.scrollWheel(with: event)
        }
    }

    override func setFrameSize(_ size: NSSize) {
        let old = frame.width
        super.setFrameSize(size)
        if size.width != old { onWidth() }
    }
}

#else
/// Lets the page around it scroll when the message itself is shown whole. UIKit does that by itself if
/// there's nothing to scroll here, so this only keeps the edges from bouncing.
private final class BodyWebView: WKWebView {
    var passesOnScrolling = false {
        didSet {
            guard passesOnScrolling != oldValue else { return }
            scrollView.bounces = !passesOnScrolling
            scrollView.contentInsetAdjustmentBehavior = passesOnScrolling ? .never : .automatic
            scrollView.showsVerticalScrollIndicator = !passesOnScrolling
            scrollView.scrollsToTop = !passesOnScrolling
        }
    }
    var onWidth: () -> Void = {}
    private var lastWidth: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width != lastWidth else { return }
        lastWidth = bounds.width
        onWidth()
    }
}
#endif

/// `WKWebView` keeps its scheme handlers alive, which would form a cycle with the controller.
@MainActor
private final class SchemeRelay: NSObject, WKURLSchemeHandler {
    weak var target: MessageBodyController?
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) { target?.webView(webView, start: task) }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { target?.webView(webView, stop: task) }
}
