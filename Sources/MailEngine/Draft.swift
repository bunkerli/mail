import Foundation

/// A message being written. Recipients stay as typed, because half an address is normal while typing.
public struct Draft: Sendable, Codable, Equatable, Identifiable {
    public struct Attachment: Sendable, Codable, Equatable, Identifiable {
        public let id: UUID
        public let name: String
        public let type: String
        public let size: Int
    }

    /// The message this one answers or passes on, to mark it as such once this is sent.
    struct Origin: Codable, Equatable { let id: MessageID, keyword: String }

    public let id: UUID
    public var from: MailIdentity?
    public var to = "", cc = "", bcc = "", subject = "", text = ""
    public internal(set) var attachments: [Attachment] = []
    var references: [String] = []
    var origin: Origin?
    /// Some of its files couldn't be loaded, so the version on the server must stay.
    var keepsServerVersion = false
    /// It answers an encrypted message, which isn't quoted.
    public internal(set) var leavesOutOriginal = false
    /// It contains text that arrived encrypted, so it must never leave here readable.
    var needsEncryption = false
    /// Its subject arrived encrypted too. S/MIME mail has a readable subject otherwise.
    var hidesSubject = false
    /// The version of this draft on the server, which the next one replaces.
    var saved: MessageID?

    /// It has nothing to do with other mail in its account, so it can be sent from another one.
    public var isMovable: Bool { origin == nil && saved == nil && !needsEncryption }

    public init(id: UUID = UUID(), from: MailIdentity? = nil) { self.id = id; self.from = from }

    /// Messages saved by older versions lack the newest properties, and mustn't be lost over that.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        from = try values.decodeIfPresent(MailIdentity.self, forKey: .from)
        to = try values.decode(String.self, forKey: .to)
        cc = try values.decode(String.self, forKey: .cc)
        bcc = try values.decode(String.self, forKey: .bcc)
        subject = try values.decode(String.self, forKey: .subject)
        text = try values.decode(String.self, forKey: .text)
        attachments = try values.decode([Attachment].self, forKey: .attachments)
        references = try values.decode([String].self, forKey: .references)
        origin = try values.decodeIfPresent(Origin.self, forKey: .origin)
        keepsServerVersion = try values.decode(Bool.self, forKey: .keepsServerVersion)
        leavesOutOriginal = try values.decode(Bool.self, forKey: .leavesOutOriginal)
        needsEncryption = try values.decodeIfPresent(Bool.self, forKey: .needsEncryption) ?? false
        hidesSubject = try values.decodeIfPresent(Bool.self, forKey: .hidesSubject) ?? false
        saved = try values.decodeIfPresent(MessageID.self, forKey: .saved)
    }

    public enum Kind: Sendable, Hashable { case reply, replyAll, forward }

    /// Longer originals are cut, so the text stays quick to edit.
    static let maxQuoteBytes = 100 << 10

    /// Starts an answer to `message`, or passes it on.
    ///
    /// If it was encrypted, its text and hidden subject are left out, or else `quotesEncrypted` makes
    /// sure that they can only leave here encrypted.
    @concurrent
    static func make(
        _ kind: Kind, _ original: ReadableMessage, from identities: [MailIdentity], quotesEncrypted: Bool = false
    ) async -> Draft {
        let message = original.content
        let wasEncrypted = original.security.encryption != .none
        let leavesOut = wasEncrypted && !quotesEncrypted
        // addy.io can put the alias itself in From. Answering that would only reach the user.
        let relayed = original.origin.flatMap { Relay.replyAddress(for: $0, from: message.from) }
        let wasSentByUser = relayed == nil && message.from.contains { sender in identities.contains { $0.owns(sender.email) } }
        var draft = Draft(from: identity(for: message, wasSentByUser, identities))
        if kind != .forward {
            let isUser = { (address: MailAddress) in identities.contains { $0.owns(address.email) } }
            let sender = relayed.map { [$0] } ?? (message.replyTo.isEmpty ? message.from : message.replyTo)
            var to = wasSentByUser ? message.to : sender
            var cc: [MailAddress] = []
            if kind == .replyAll {
                if !wasSentByUser { to += message.to.filter { !isUser($0) } }
                cc = message.cc.filter { !isUser($0) }
            }
            var seen: Set<String> = []
            let isNew = { (address: MailAddress) in seen.insert(address.email.lowercased()).inserted }
            draft.to = AddressList.format(to.filter(isNew))
            draft.cc = AddressList.format(cc.filter(isNew))
            draft.references = Array(((message.references ?? []) + (message.messageID.map { [$0] } ?? [])).suffix(20))
        }
        draft.leavesOutOriginal = leavesOut
        draft.needsEncryption = wasEncrypted && quotesEncrypted
        draft.hidesSubject = draft.needsEncryption && original.outerSubject != message.subject
        draft.subject = prefixed(leavesOut ? original.outerSubject : message.subject, kind == .forward ? "Fwd:" : "Re:")
        draft.origin = Origin(id: message.id, keyword: kind == .forward ? Keyword.forwarded : Keyword.answered)
        draft.text = signature(draft.from)
        if !leavesOut { draft.text += quote(message, kind) }
        return draft
    }

    /// Continues a draft that's on the server.
    @concurrent
    static func editing(_ original: ReadableMessage, identities: [MailIdentity]) async -> Draft {
        let message = original.content
        var draft = Draft(from: identity(for: message, true, identities))
        draft.to = AddressList.format(message.to)
        draft.cc = AddressList.format(message.cc)
        draft.bcc = AddressList.format(message.bcc ?? [])
        draft.subject = message.subject
        draft.text = readableText(message)
        draft.references = message.references ?? []
        draft.saved = message.id
        // It may quote something secret. That can't be seen any more, so assume it.
        draft.needsEncryption = original.security.encryption != .none
        draft.hidesSubject = draft.needsEncryption && original.outerSubject != message.subject
        return draft
    }

    static func new(from identities: [MailIdentity]) -> Draft {
        var draft = Draft(from: identities.first.map(concrete))
        draft.text = signature(draft.from)
        return draft
    }

    /// Answers from the address that the message was sent to.
    private static func identity(for message: MessageContent, _ wasSentByUser: Bool, _ identities: [MailIdentity]) -> MailIdentity? {
        for address in wasSentByUser ? message.from : message.to + message.cc {
            guard let identity = identities.first(where: { $0.owns(address.email) }) else { continue }
            return MailIdentity(id: identity.id, name: identity.name, email: address.email, signature: identity.signature)
        }
        return identities.first.map(concrete)
    }

    /// `*@example.com` isn't an address. Without a better idea, use one that always has to work.
    private static func concrete(_ identity: MailIdentity) -> MailIdentity {
        guard identity.email.hasPrefix("*@") else { return identity }
        return MailIdentity(
            id: identity.id, name: identity.name, email: "postmaster" + identity.email.dropFirst(), signature: identity.signature)
    }

    private static func prefixed(_ subject: String, _ prefix: String) -> String {
        let subject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let others = prefix == "Re:" ? ["re:"] : ["fwd:", "fw:"]
        return others.contains { subject.lowercased().hasPrefix($0) } ? subject : "\(prefix) \(subject)"
    }

    private static func signature(_ identity: MailIdentity?) -> String {
        let signature = (identity?.signature ?? "").trimmingCharacters(in: .newlines)
        return signature.isEmpty ? "" : "\n\n-- \n\(signature)"
    }

    private static func readableText(_ message: MessageContent) -> String {
        let hasText = message.text.contains { !$0.isWhitespace }
        return hasText ? message.text.replacing("\r\n", with: "\n") : message.html.map(HTMLText.plain) ?? ""
    }

    private static func quote(_ message: MessageContent, _ kind: Kind) -> String {
        let full = readableText(message)
        var text = full
        if full.utf8.count > maxQuoteBytes { text = String(decoding: full.utf8.prefix(maxQuoteBytes), as: UTF8.self) }
        while text.last?.isWhitespace == true { text.removeLast() }
        if message.isTruncated || full.utf8.count > maxQuoteBytes { text += "\n[…]" }
        let date = message.sentAt.map { $0.formatted(date: .abbreviated, time: .shortened) }
        if kind == .forward {
            let lines = [
                "---------- Forwarded message ----------", "From: \(AddressList.format(message.from))", date.map { "Date: \($0)" },
                "Subject: \(message.subject)", "To: \(AddressList.format(message.to))",
                message.cc.isEmpty ? nil : "Cc: \(AddressList.format(message.cc))",
            ]
            return "\n\n" + lines.compactMap { $0 }.joined(separator: "\n") + "\n\n" + text
        }
        let quoted = text.split(separator: "\n", omittingEmptySubsequences: false).map { Quote.line($0) }
        let intro = [date.map { "On \($0)" }, "\(AddressList.format(message.from)) wrote:"].compactMap { $0 }.joined(separator: ", ")
        return "\n\n\(intro)\n" + quoted.joined(separator: "\n")
    }
}

/// The text of an HTML message, for quoting it. Only approximate, and never used to show a message.
enum HTMLText {
    private static let breaks: Set<String> = ["br", "p", "div", "li", "tr", "table", "ul", "ol", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "pre", "hr"]
    private static let hidden: Set<String> = ["style", "script", "head", "title"]
    private static let names: [Substring: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—", "hellip": "…",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "bull": "•", "middot": "·", "euro": "€", "pound": "£", "copy": "©",
        "reg": "®", "trade": "™", "auml": "ä", "ouml": "ö", "uuml": "ü", "Auml": "Ä", "Ouml": "Ö", "Uuml": "Ü", "szlig": "ß",
        "eacute": "é", "egrave": "è", "agrave": "à", "ccedil": "ç",
    ]

    /// Takes time in proportion to the length, whatever the input.
    static func plain(_ html: String) -> String {
        let source = Array(html.utf8)
        var result: [UInt8] = []
        var position = 0
        var hiddenIn: String?
        var pendingSpace = false
        // How often each line was quoted. Empty lines have no level of their own.
        var level = 0, levels: [Int?] = [nil]

        func lineBreak() {
            pendingSpace = false
            // At most one empty line in a row.
            // Not `suffix(2)`: compared with a list, it goes through the whole text each time.
            if let last = result.last, last != 0x0a || result.count < 2 || result[result.count - 2] != 0x0a {
                result.append(0x0a)
                levels.append(nil)
            }
        }
        func add(_ text: [UInt8]) {
            if pendingSpace, !result.isEmpty, result.last != 0x0a { result.append(0x20) }
            pendingSpace = false
            result += text
            levels[levels.count - 1] = level
        }
        while position < source.count {
            let byte = source[position]
            if byte == UInt8(ascii: "<") {
                if source[position...].prefix(4).elementsEqual("<!--".utf8) {
                    position = end(of: "-->", in: source, after: position + 4)
                    continue
                }
                var name = "", cursor = position + 1
                let isClosing = cursor < source.count && source[cursor] == UInt8(ascii: "/")
                if isClosing { cursor += 1 }
                while cursor < source.count, name.utf8.count < 20, Character(UnicodeScalar(source[cursor])).isASCIIAlphanumeric {
                    name.unicodeScalars.append(UnicodeScalar(source[cursor] | 0x20))
                    cursor += 1
                }
                guard !name.isEmpty || isClosing || (cursor < source.count && source[cursor] == UInt8(ascii: "!")) else {
                    if hiddenIn == nil { add([byte]) }  // Just a "<" in the text.
                    position += 1
                    continue
                }
                position = end(of: ">", in: source, after: cursor)
                if let open = hiddenIn {
                    if isClosing, name == open { hiddenIn = nil }
                } else if hidden.contains(name) {
                    if !isClosing { hiddenIn = name }
                } else if breaks.contains(name) {
                    if name == "br" || !result.isEmpty && result.last != 0x0a || name == "p" { lineBreak() }
                    if name == "li", !isClosing { add(Array("- ".utf8)) }
                    if name == "blockquote" { level = max(0, level + (isClosing ? -1 : 1)) }
                }
                continue
            }
            position += 1
            guard hiddenIn == nil else { continue }
            if byte == 0x20 || (0x09...0x0d).contains(byte) {
                pendingSpace = true
                continue
            }
            if byte == UInt8(ascii: "&"), let length = source[position...].prefix(12).firstIndex(of: UInt8(ascii: ";")) {
                let name = Substring(decoding: source[position..<length], as: UTF8.self)
                if let text = names[name] ?? number(name) {
                    add(Array(text.utf8))
                    position = length + 1
                    continue
                }
            }
            add([byte])
        }
        guard levels.contains(where: { $0 ?? 0 > 0 }) else {
            return String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lines = result.split(separator: 0x0a, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        // An empty line is quoted if both of its neighbours are. There's never more than one in a row.
        return lines.indices.map { index in
            let neighbours = (index > 0 ? levels[index - 1] ?? 0 : 0, index + 1 < levels.count ? levels[index + 1] ?? 0 : 0)
            return Quote.line(lines[index], level: min(levels[index] ?? min(neighbours.0, neighbours.1), Quote.maxLevel))
        }
        .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func number(_ name: Substring) -> String? {
        guard name.hasPrefix("#") else { return nil }
        let digits = name.dropFirst()
        let value = digits.lowercased().hasPrefix("x") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
        return value.flatMap(UnicodeScalar.init).map { $0.value < 0x20 ? " " : String(Character($0)) }
    }

    private static func end(of marker: String, in source: [UInt8], after start: Int) -> Int {
        let marker = Array(marker.utf8)
        var position = start
        while position + marker.count <= source.count {
            if source[position] == marker[0], source[position..<(position + marker.count)].elementsEqual(marker) { return position + marker.count }
            position += 1
        }
        return source.count
    }
}

extension Character {
    fileprivate var isASCIIAlphanumeric: Bool { isASCII && (isLetter || isNumber) }
}
