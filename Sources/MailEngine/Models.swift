import Foundation

public struct MessageID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// A mailbox on JMAP, a label on Gmail, or a folder on plain IMAP.
public struct LabelID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public struct AttachmentID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public struct MailLabel: Sendable, Identifiable, Equatable, Codable {
    public enum Role: String, Sendable, Codable { case inbox, archive, drafts, sent, trash, junk, all, important, flagged }

    public let id: LabelID
    public let parentID: LabelID?
    public let name: String
    public let role: Role?
    public let unread: Int
    public let total: Int
    /// Nesting level, worked out in advance so the sidebar needs no tree walk.
    public let depth: Int
}

public struct MailAddress: Sendable, Hashable, Codable {
    public let name: String?
    public let email: String
    public init(name: String?, email: String) { self.name = name; self.email = email }
    public var displayName: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? email }
}

/// The only parts of a message that can change after it's stored.
public struct MessageFlags: Sendable, Equatable, Codable {
    public var keywords: Set<String>
    public var labels: Set<LabelID>
    public init(keywords: Set<String>, labels: Set<LabelID>) { self.keywords = keywords; self.labels = labels }

    public func applying(_ changes: [MessageChange]) -> MessageFlags {
        changes.reduce(into: self) { $1.apply(to: &$0) }
    }
}

public struct MessageRow: Sendable, Identifiable, Equatable, Codable {
    public let id: MessageID
    public let conversationID: ConversationID
    public let from: [MailAddress]
    public let subject: String
    /// Empty for encrypted mail, because the server can't read the body.
    public let preview: String
    public let receivedAt: Date
    public let hasAttachment: Bool
    /// What the message's structure says. It doesn't mean that the user can open it.
    public let encryption: MessageSecurity.Encryption
    /// The addresses it was sent to, in lowercase. Only the first few.
    let recipients: [String]
    /// Who it was sent to, as an open message shows it. Rows saved by older versions don't have it.
    let to: String?
    /// The address it was delivered to, for when that isn't among the recipients, as in mailing lists.
    let deliveredTo: [String]
    let relay: Relay?
    public var flags: MessageFlags
    /// These are filled in by the account, and aren't saved.
    public internal(set) var account = AccountID.first
    public internal(set) var origin: AliasOrigin?
    /// Set if this row of a list stands for several messages.
    public internal(set) var conversation: Conversation?

    private enum CodingKeys: CodingKey {
        case id, conversationID, from, subject, preview, receivedAt, hasAttachment, encryption, recipients, to, deliveredTo, relay, flags
    }

    public init(
        id: MessageID, conversationID: ConversationID, from: [MailAddress], subject: String, preview: String,
        receivedAt: Date, hasAttachment: Bool, flags: MessageFlags
    ) {
        self.init(
            id: id, conversationID: conversationID, from: from, subject: subject, preview: preview, receivedAt: receivedAt, hasAttachment: hasAttachment,
            encryption: .none, recipients: [], deliveredTo: [], relay: nil, flags: flags)
    }

    init(
        id: MessageID, conversationID: ConversationID, from: [MailAddress], subject: String, preview: String, receivedAt: Date, hasAttachment: Bool,
        encryption: MessageSecurity.Encryption, recipients: [String], to: String? = nil, deliveredTo: [String],
        relay: Relay?, flags: MessageFlags
    ) {
        self.id = id; self.conversationID = conversationID; self.from = from; self.subject = subject
        self.preview = preview; self.receivedAt = receivedAt; self.hasAttachment = hasAttachment
        self.encryption = encryption; self.recipients = recipients; self.to = to; self.deliveredTo = deliveredTo; self.relay = relay
        self.flags = flags
    }

    public var key: MessageKey { MessageKey(account: account, id: id) }

    /// Who wrote it, also if a forwarding service put its own address there.
    public var sender: MailAddress? { origin?.sender ?? from.first }

    /// Like the next few, about the whole conversation if the row stands for one.
    public var isUnread: Bool { conversation?.isUnread ?? !flags.keywords.contains(Keyword.seen) }
    public var isFlagged: Bool { conversation?.isFlagged ?? flags.keywords.contains(Keyword.flagged) }
    public var showsAttachment: Bool { conversation?.hasAttachment ?? hasAttachment }
    public var shownEncryption: MessageSecurity.Encryption { conversation?.encryption ?? encryption }
    public var shownFlags: MessageFlags {
        guard let conversation else { return flags }
        var keywords = flags.keywords
        if conversation.isUnread { keywords.remove(Keyword.seen) } else { keywords.insert(Keyword.seen) }
        if conversation.isFlagged { keywords.insert(Keyword.flagged) } else { keywords.remove(Keyword.flagged) }
        return MessageFlags(keywords: keywords, labels: conversation.labels)
    }
    public var isDraft: Bool { flags.keywords.contains(Keyword.draft) }

    /// Who wrote it, with the address, because anyone can choose any name.
    public var fromLine: String { ReadableMessage.summary(origin?.sender.map { [$0] } ?? from) }

    public var toLine: String { to ?? recipients.prefix(10).joined(separator: ", ") }

    /// The messages whose place in a list is this row.
    public var keys: [MessageKey] { (conversation?.members ?? []).map { MessageKey(account: account, id: $0) } + [key] }
}

public enum Keyword {
    public static let seen = "$seen"
    public static let flagged = "$flagged"
    public static let answered = "$answered"
    public static let forwarded = "$forwarded"
    public static let draft = "$draft"
    public static let junk = "$junk"
    public static let notJunk = "$notjunk"
}

public struct MessageContent: Sendable, Codable {
    /// What the message's structure says. It doesn't mean a signature was checked, or who encrypted it.
    public enum Protection: String, Sendable, Codable { case none, signed, openPGPEncrypted, smime }

    public struct Attachment: Sendable, Equatable, Codable {
        public let id: AttachmentID
        public let name: String?
        public let type: String
        public let size: Int
        /// The name an HTML body uses to show this attachment inline.
        public let contentID: String?
    }

    public let id: MessageID
    public let from: [MailAddress]
    public let to: [MailAddress]
    public let cc: [MailAddress]
    public let replyTo: [MailAddress]
    public let subject: String
    public let sentAt: Date?
    public let text: String
    public let html: String?
    /// The body was longer than the download limit and has been cut short.
    public let isTruncated: Bool
    public let attachments: [Attachment]
    public let protection: Protection
    /// The complete original message, needed to decrypt it or check its signature.
    public let raw: AttachmentID?
    /// For editing drafts and for replies. Missing from messages cached by older versions.
    public var bcc: [MailAddress]?
    /// This message's own id, and those of the messages it follows, without angle brackets.
    public var messageID: String?
    public var references: [String]?
    /// The sender's OpenPGP key, if it came along and the server confirmed who sent it.
    var senderKey: Data?
}

/// An address the user can send from.
public struct MailIdentity: Sendable, Hashable, Codable, Identifiable {
    public let id: String
    public let name: String
    /// May be `*@example.com`, meaning any address there.
    public let email: String
    public let signature: String

    func owns(_ address: String) -> Bool {
        let address = address.lowercased(), email = email.lowercased()
        return email.hasPrefix("*@") ? address.hasSuffix(email.dropFirst()) : address == email
    }
}

public struct ListQuery: Sendable, Hashable {
    public indirect enum Filter: Sendable, Hashable {
        case label(LabelID)
        case text(String), from(String), to(String), subject(String), body(String)
        case unread, flagged, hasAttachment
        /// Received at this time or later.
        case since(Date)
        case all([Filter]), any([Filter]), none([Filter])
    }

    public var filter: Filter
    public var groupsConversations: Bool

    public init(_ filter: Filter, groupsConversations: Bool = true) {
        self.filter = filter
        self.groupsConversations = groupsConversations
    }

    /// Whether a message's labels alone show that it isn't in this list. Says nothing about the
    /// parts of a search that only the server can judge.
    public func isRuledOut(by flags: MessageFlags) -> Bool { Self.isRuledOut(filter, flags.labels) }

    private static func isRuledOut(_ filter: Filter, _ labels: Set<LabelID>) -> Bool {
        switch filter {
        case .label(let id): !labels.contains(id)
        case .all(let filters): filters.contains { isRuledOut($0, labels) }
        case .none(let filters): filters.contains { if case .label(let id) = $0 { labels.contains(id) } else { false } }
        default: false
        }
    }
}

public enum MessageChange: Sendable, Hashable {
    case setKeyword(String, Bool)
    case addLabel(LabelID)
    case removeLabel(LabelID)

    public static func markRead(_ read: Bool) -> Self { .setKeyword(Keyword.seen, read) }
    public static func flag(_ on: Bool) -> Self { .setKeyword(Keyword.flagged, on) }

    func apply(to flags: inout MessageFlags) {
        switch self {
        case .setKeyword(let keyword, true): flags.keywords.insert(keyword)
        case .setKeyword(let keyword, false): flags.keywords.remove(keyword)
        case .addLabel(let id): flags.labels.insert(id)
        case .removeLabel(let id): flags.labels.remove(id)
        }
    }
}
