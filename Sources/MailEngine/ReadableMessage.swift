import Foundation

/// A message made ready to show. Building one takes time proportional to its size, so it happens
/// off the main thread. Everything here is capped, however long the original is.
public struct ReadableMessage: Sendable, Identifiable {
    public static let maxAttachments = 50

    public let id: MessageID
    public let subject: String
    public private(set) var from: String
    public private(set) var key: MessageKey
    /// Set if it came through an alias. `from` is the original sender then.
    public private(set) var origin: AliasOrigin?
    public let to: String
    public let date: Date?
    public let attachments: [MessageContent.Attachment]
    public let hiddenAttachments: Int
    public let security: MessageSecurity
    public let isTruncated: Bool
    public let document: MessageDocument
    /// Images the HTML refers to by content id.
    public let inlineImages: [String: MessageContent.Attachment]
    /// Attachments that came out of an encrypted or signed message. The server can't provide these.
    private let parts: [AttachmentID: MIMEPart]
    /// What this was made from, for replies. Decrypted, if the message was encrypted.
    let content: MessageContent
    /// The subject that everyone on the way could read. An encrypted message may have another inside.
    let outerSubject: String

    /// Whether its text is here to be passed on. Not if it's encrypted and couldn't be opened.
    public var isReadable: Bool { security.problem == nil }

    /// Whether an answer may contain the decrypted text, if the answer is encrypted too.
    ///
    /// Someone could send the user a stolen encrypted message as if it were their own, and wait for an
    /// answer that quotes it decrypted. So the sender must be the one who signed it, if anyone did, and
    /// the answer has to go to the sender. Text that could have been tampered with isn't quoted either.
    var isSafeToQuote: Bool {
        guard security.encryption != .none else { return true }
        guard isReadable else { return false }
        let senders = Set(content.from.map { $0.email.lowercased() })
        guard content.replyTo.allSatisfy({ senders.contains($0.email.lowercased()) }) else { return false }
        return switch security.signature {
        case .valid: true
        case .none, .unknownSigner: security.allowsRemoteContent
        case .notChecked, .otherSigner, .untrusted, .changed, .notAccepted: false
        }
    }

    /// `nil` means the attachment has to be downloaded.
    @concurrent
    public func localData(of attachment: MessageContent.Attachment) async -> Data? { parts[attachment.id]?.decoded }

    init(_ content: MessageContent, security: MessageSecurity = .init(), parts: [AttachmentID: MIMEPart] = [:], outerSubject: String? = nil, isFile: Bool = false) {
        self.content = content
        self.outerSubject = outerSubject ?? content.subject
        id = content.id
        key = MessageKey(account: .first, id: content.id)
        subject = String(content.subject.prefix(1000))
        from = Self.summary(content.from)
        to = Self.summary(content.to + content.cc)
        date = content.sentAt
        self.security = security
        self.parts = parts
        isTruncated = content.isTruncated
        document = content.html.map { MessageDocument(html: $0, allowsRemoteContent: security.allowsRemoteContent) }
            ?? MessageDocument(text: content.text, showsQuotes: !isFile)

        let images = content.attachments.filter { $0.contentID != nil && $0.type.lowercased().hasPrefix("image/") }
        let inline = Dictionary(images.map { ($0.contentID!, $0) }) { first, _ in first }
        inlineImages = inline
        let listed = content.attachments.filter { attachment in
            // This one only holds a version number. The encrypted message is in the next.
            attachment.type != "application/pgp-encrypted" && !(content.html != nil && attachment.contentID.map { inline[$0] != nil } ?? false)
        }
        attachments = Array(listed.prefix(Self.maxAttachments))
        hiddenAttachments = max(0, listed.count - Self.maxAttachments)
    }

    /// Only changes what's shown. Answers still go to the address in the message, through the alias.
    mutating func setOrigin(_ row: MessageRow) {
        key = row.key
        origin = row.origin
        if let sender = row.origin?.sender { from = Self.summary([sender]) }
    }

    static func summary(_ addresses: [MailAddress]) -> String {
        let shown = addresses.prefix(10).map { address in
            let email = String(address.email.prefix(200))
            // Always show the address itself, because anyone can choose any name.
            guard let name = address.name, !name.isEmpty, name != address.email else { return email }
            return "\(name.prefix(100)) <\(email)>"
        }
        let more = addresses.count - shown.count
        return shown.joined(separator: ", ") + (more > 0 ? " and \(more) more" : "")
    }
}

/// A message body as a web page that can't run scripts or contact anyone.
public struct MessageDocument: Sendable {
    public let html: Data
    /// The body refers to images that would load if the user asked for them. Only `https` ones do.
    public let hasRemoteContent: Bool
    /// It has a white page, also in dark mode. `MailUI` can darken it.
    public let isOnWhite: Bool

    public static func contentSecurityPolicy(allowingRemoteImages: Bool) -> String {
        "default-src 'none'; img-src cid: data:\(allowingRemoteImages ? " https:" : ""); "
            + "style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-src 'none'"
    }

    init(html body: String, allowsRemoteContent: Bool = true) {
        isOnWhite = true
        let range = NSRange(body.startIndex..., in: body)
        hasRemoteContent = allowsRemoteContent && Self.remoteContent.firstMatch(in: body, range: range) != nil
        // Most HTML mail assumes a white page, so don't apply dark mode to it, even if it asks for that.
        // `MessageLook` darkens it if the user wants that.
        // Frames, media and form fields can't work here, so don't show empty boxes or invite typing.
        html = Self.page(
            body,
            style: "html{color-scheme:light!important;background:#fff}body{margin:16px;font:14px -apple-system}img{max-width:100%}"
                + Quote.style + "iframe,object,embed,video,audio,input,select,textarea{display:none!important}")
    }

    /// `showsQuotes` puts a bar next to quoted lines instead of ">".
    init(text: String, showsQuotes: Bool = true) {
        (hasRemoteContent, isOnWhite) = (false, false)
        html = Self.page(
            "<pre>" + (showsQuotes ? Self.quoted(text) : Self.linked(text)) + "</pre>",
            style: "html{color-scheme:light dark}body{margin:16px}" + Quote.style
                + "pre>blockquote{color:color-mix(in srgb,currentColor 75%,transparent)}"
                + "pre{font:14px/1.45 -apple-system;white-space:pre-wrap;overflow-wrap:anywhere;margin:0}")
    }

    private static func page(_ body: String, style: String) -> Data {
        // On a phone, the page is as wide as the screen. Wider mail is made smaller to fit.
        Data("<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><style>\(style)</style></head><body>\(body)".utf8)
    }

    private static let remoteContent = try! NSRegularExpression(
        // Stopping at the next "<" keeps this linear for a body made of tags that never end.
        pattern: #"<(?:img|source|image)\b[^<>]{0,2000}?(?:src|srcset|href)\s*=\s*["']?\s*https://"#
            + #"|\bbackground\s*=\s*["']?\s*https://|url\(\s*["']?\s*https://"#,
        options: .caseInsensitive)

    private static func quoted(_ text: String) -> String {
        var levels: [Int] = []
        let lines = text.replacing("\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map { line in
            let marks = Quote.marks(in: line)
            levels.append(marks.level)
            return line.utf16.dropFirst(marks.length)
        }
        guard levels.contains(where: { $0 > 0 }) else { return linked(text) }
        // Links are found in the whole text at once, which is much faster. That keeps the lines as they are.
        let shown = linked(lines.map { String(Substring($0)) }.joined(separator: "\n")).split(separator: "\n", omittingEmptySubsequences: false)
        var result = "", level = 0
        for (index, line) in shown.enumerated() {
            let next = index < levels.count ? levels[index] : 0
            if next > level { result += String(repeating: "<blockquote type=\"cite\">", count: next - level) }
            if next < level { result += String(repeating: "</blockquote>", count: level - next) }
            if next == level, index > 0 { result += "\n" }
            result += line
            level = next
        }
        return result + String(repeating: "</blockquote>", count: level)
    }

    private static func linked(_ text: String) -> String {
        let whole = text as NSString
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return escaped(text)
        }
        var result = ""
        var position = 0
        for match in detector.matches(in: text, range: NSRange(location: 0, length: whole.length)) {
            guard let url = match.url, ["http", "https", "mailto"].contains(url.scheme?.lowercased()) else { continue }
            result += escaped(whole.substring(with: NSRange(location: position, length: match.range.location - position)))
            result += "<a href=\"\(escaped(url.absoluteString))\">\(escaped(whole.substring(with: match.range)))</a>"
            position = match.range.upperBound
        }
        return result + escaped(whole.substring(from: position))
    }

    static func escaped(_ text: String) -> String {
        text.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;")
            .replacing("\"", with: "&quot;")
    }
}
