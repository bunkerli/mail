import Foundation

public struct Mailbox: JMAPEntity, Identifiable {
    public static let typeName = "Mailbox"
    public static let capabilities: [Capability] = [.mail]

    public let id: Id<Mailbox>
    public let name: String
    public let parentId: Id<Mailbox>?
    public let role: String?
    public let sortOrder: Int
    public let totalEmails: Int
    public let unreadEmails: Int
    public let totalThreads: Int
    public let unreadThreads: Int
}

public struct Identity: JMAPEntity, Identifiable {
    public static let typeName = "Identity"
    public static let capabilities: [Capability] = [.submission]

    public let id: Id<Identity>
    public let name: String
    /// May be a wildcard such as `*@example.com`, meaning any address at that domain.
    public let email: String
    public let replyTo: [EmailAddress]?
    public let bcc: [EmailAddress]?
    public let textSignature: String
    public let htmlSignature: String
}

/// One header of an email, as it was sent: `value` starts after the colon, with folded lines kept.
public struct EmailHeader: Codable, Sendable, Hashable {
    public let name: String
    public let value: String
}

public struct EmailAddress: Codable, Sendable, Hashable {
    public let name: String?
    public let email: String

    public init(name: String?, email: String) {
        self.name = name
        self.email = email
    }
}

/// An email. Every property but `id` is optional, because callers fetch only what they need.
public struct Email: JMAPEntity, Identifiable {
    public static let typeName = "Email"
    public static let capabilities: [Capability] = [.mail]

    public let id: Id<Email>
    public let blobId: Id<Blob>?
    public let threadId: String?
    public let mailboxIds: [Id<Mailbox>: Bool]?
    public let keywords: [String: Bool]?
    public let size: Int?
    public let receivedAt: Date?
    public let sentAt: Date?
    public let from: [EmailAddress]?
    public let to: [EmailAddress]?
    public let cc: [EmailAddress]?
    public let bcc: [EmailAddress]?
    public let replyTo: [EmailAddress]?
    /// Without angle brackets, like the next one.
    public let messageId: [String]?
    public let references: [String]?
    public let subject: String?
    public let preview: String?
    public let hasAttachment: Bool?
    public let bodyStructure: BodyPart?
    public let bodyValues: [String: BodyValue]?
    public let textBody: [BodyPart]?
    public let htmlBody: [BodyPart]?
    public let attachments: [BodyPart]?
    /// Every header with that name, from the top, as it was sent.
    public let autocryptHeaders: [String]?
    public let authenticationResults: [String]?
    public let receivedHeaders: [String]?
    public let deliveredTo: [String]?
    public let contentType: String?
    public let simpleLoginType: String?
    public let simpleLoginFrom: String?
    public let anonAddySender: [String]?
    /// All of them, from the top.
    public let headers: [EmailHeader]?

    private enum CodingKeys: String, CodingKey {
        case id, blobId, threadId, mailboxIds, keywords, size, receivedAt, sentAt, from, to, cc, bcc, replyTo, messageId, references,
            subject, preview, hasAttachment, bodyStructure, bodyValues, textBody, htmlBody, attachments, headers
        case autocryptHeaders = "header:Autocrypt:asRaw:all"
        case authenticationResults = "header:Authentication-Results:asRaw:all"
        case receivedHeaders = "header:Received:asRaw:all"
        case deliveredTo = "header:Delivered-To:asRaw:all"
        case contentType = "header:Content-Type:asRaw"
        case simpleLoginType = "header:X-SimpleLogin-Type:asRaw"
        case simpleLoginFrom = "header:X-SimpleLogin-Original-From:asRaw"
        case anonAddySender = "header:X-AnonAddy-Original-Sender:asRaw:all"
    }
}

/// The emails of one conversation, oldest first. (`Thread` would be mistaken for Foundation's.)
public struct EmailThread: JMAPEntity, Identifiable {
    public static let typeName = "Thread"
    public static let capabilities: [Capability] = [.mail]

    public let id: Id<EmailThread>
    public let emailIds: [Id<Email>]
}

/// A request to send an email, and what became of it.
public struct EmailSubmission: JMAPEntity, Identifiable {
    public static let typeName = "EmailSubmission"
    public static let capabilities: [Capability] = [.submission]

    public struct DeliveryStatus: Decodable, Sendable {
        /// "queued", "yes", "no" or "unknown"
        public let delivered: String
    }

    public let id: Id<EmailSubmission>
    /// By recipient address.
    public let deliveryStatus: [String: DeliveryStatus]?
}

public struct BodyPart: Decodable, Sendable {
    static let requestedProperties = [
        "partId", "blobId", "size", "name", "type", "charset", "disposition", "cid", "subParts",
    ]

    public let partId: String?
    public let blobId: Id<Blob>?
    public let size: Int?
    public let name: String?
    public let type: String?
    public let disposition: String?
    public let cid: String?
    public let subParts: [BodyPart]?
}

public struct BodyValue: Decodable, Sendable {
    public let value: String
    public let isTruncated: Bool
}
