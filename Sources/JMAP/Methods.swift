import Foundation

public protocol JMAPEntity: Decodable, Sendable {
    static var typeName: String { get }
    static var capabilities: [Capability] { get }
}

public struct GetResponse<Entity: JMAPEntity>: Decodable, Sendable {
    public let state: String
    public let list: [Entity]
    public let notFound: [Id<Entity>]
}

/// `Foo/get`
public struct Get<Entity: JMAPEntity>: JMAPMethod {
    public typealias Response = GetResponse<Entity>
    public static var name: String { Entity.typeName + "/get" }
    public static var capabilities: [Capability] { Entity.capabilities }

    var accountId: Id<Account>
    var ids: Argument<[Id<Entity>]>?
    var properties: [String]?
    var body: BodyOptions?

    /// Omitting `ids` asks for every object, which is only sensible for small types like `Mailbox`.
    public init(
        _ accountId: Id<Account>, ids: Argument<[Id<Entity>]>? = nil, properties: [String]? = nil
    ) {
        self.accountId = accountId
        self.ids = ids
        self.properties = properties
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        try c.encode(accountId, forKey: "accountId")
        if let ids { try c.encode(ids, name: "ids") } else { try c.encodeNil(forKey: "ids") }
        try c.encodeIfPresent(properties, forKey: "properties")
        if let body {
            try c.encode(BodyPart.requestedProperties, forKey: "bodyProperties")
            try c.encode(true, forKey: "fetchTextBodyValues")
            try c.encode(true, forKey: "fetchHTMLBodyValues")
            try c.encode(body.maxBytes, forKey: "maxBodyValueBytes")
        }
    }

    struct BodyOptions: Sendable { var maxBytes: Int }
}

extension Get where Entity == Email {
    /// Also returns decoded text and HTML bodies, each cut off at `maxBytes`.
    public func includingBodies(maxBytes: Int) -> Self {
        var copy = self
        copy.body = BodyOptions(maxBytes: maxBytes)
        return copy
    }
}

public struct ChangesResponse<Entity: JMAPEntity>: Decodable, Sendable {
    public let oldState: String
    public let newState: String
    public let hasMoreChanges: Bool
    public let created: [Id<Entity>]
    public let updated: [Id<Entity>]
    public let destroyed: [Id<Entity>]
}

/// `Foo/changes`
public struct Changes<Entity: JMAPEntity>: JMAPMethod {
    public typealias Response = ChangesResponse<Entity>
    public static var name: String { Entity.typeName + "/changes" }
    public static var capabilities: [Capability] { Entity.capabilities }

    let accountId: Id<Account>
    let sinceState: String

    public init(_ accountId: Id<Account>, since state: String) {
        self.accountId = accountId
        sinceState = state
    }
}

public struct EmailQueryResponse: Decodable, Sendable {
    public let queryState: String
    public let position: Int
    public let ids: [Id<Email>]
    public let total: Int?
}

/// `Email/query`, always for a window and never for the whole mailbox.
public struct EmailQuery: JMAPMethod {
    public typealias Response = EmailQueryResponse
    public static let name = "Email/query"
    public static let capabilities: [Capability] = [.mail]

    struct Comparator: Encodable { let property: String; let isAscending: Bool }

    let accountId: Id<Account>
    let filter: EmailFilter?
    let sort = [Comparator(property: "receivedAt", isAscending: false)]
    let collapseThreads: Bool
    let position: Int
    let limit: Int
    let calculateTotal = true

    public init(
        _ accountId: Id<Account>, filter: EmailFilter?, collapseThreads: Bool, position: Int, limit: Int
    ) {
        self.accountId = accountId
        self.filter = filter
        self.collapseThreads = collapseThreads
        self.position = position
        self.limit = limit
    }
}

/// An `Email/query` filter (RFC 8621 §4.4.1).
public indirect enum EmailFilter: Encodable, Hashable, Sendable {
    case inMailbox(Id<Mailbox>)
    case text(String)
    case from(String)
    case to(String)
    case subject(String)
    case body(String)
    case hasKeyword(String)
    case notKeyword(String)
    case hasAttachment(Bool)
    /// Received at this time or later.
    case after(Date)
    case all([EmailFilter])
    case any([EmailFilter])
    case none([EmailFilter])

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        switch self {
        case .inMailbox(let id): try c.encode(id, forKey: "inMailbox")
        case .text(let v): try c.encode(v, forKey: "text")
        case .from(let v): try c.encode(v, forKey: "from")
        case .to(let v): try c.encode(v, forKey: "to")
        case .subject(let v): try c.encode(v, forKey: "subject")
        case .body(let v): try c.encode(v, forKey: "body")
        case .hasKeyword(let v): try c.encode(v, forKey: "hasKeyword")
        case .notKeyword(let v): try c.encode(v, forKey: "notKeyword")
        case .hasAttachment(let v): try c.encode(v, forKey: "hasAttachment")
        case .after(let v): try c.encode(v.formatted(.iso8601), forKey: "after")
        case .all(let f): try Self.encode("AND", f, in: &c)
        case .any(let f): try Self.encode("OR", f, in: &c)
        case .none(let f): try Self.encode("NOT", f, in: &c)
        }
    }

    private static func encode(
        _ op: String, _ conditions: [EmailFilter], in c: inout KeyedEncodingContainer<AnyKey>
    ) throws {
        try c.encode(op, forKey: "operator")
        try c.encode(conditions, forKey: "conditions")
    }
}

public struct EmailSetResponse: Decodable, Sendable {
    public let newState: String
    public let notUpdated: [Id<Email>: SetError]?
    public let notDestroyed: [Id<Email>: SetError]?
}

/// One change to an email's mutable properties. Patching leaves concurrent changes to
/// other labels and flags alone.
public enum EmailPatch: Sendable, Hashable {
    case keyword(String, Bool)
    case mailbox(Id<Mailbox>, Bool)

    var path: String {
        switch self {
        case .keyword(let keyword, _): "keywords/" + Self.escape(keyword)
        case .mailbox(let id, _): "mailboxIds/" + Self.escape(id.rawValue)
        }
    }

    var isSet: Bool {
        switch self { case .keyword(_, let on), .mailbox(_, let on): on }
    }

    /// JSON Pointer escaping (RFC 6901).
    private static func escape(_ token: String) -> String {
        token.replacing("~", with: "~0").replacing("/", with: "~1")
    }
}

extension KeyedEncodingContainer where Key == AnyKey {
    fileprivate mutating func encode(_ patches: [EmailPatch], forKey key: String) throws {
        var patch = nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey(key))
        for change in patches {
            if change.isSet { try patch.encode(true, forKey: AnyKey(change.path)) } else { try patch.encodeNil(forKey: AnyKey(change.path)) }
        }
    }
}

/// `Email/set`, applying the same patches to each email, or deleting emails for good.
public struct EmailSet: JMAPMethod {
    public typealias Response = EmailSetResponse
    public static let name = "Email/set"
    public static let capabilities: [Capability] = [.mail]

    let accountId: Id<Account>
    let ids: [Id<Email>]
    let patches: [EmailPatch]
    let destroyed: [Id<Email>]

    public init(_ accountId: Id<Account>, update ids: [Id<Email>], patches: [EmailPatch]) {
        self.accountId = accountId
        self.ids = ids
        self.patches = patches
        destroyed = []
    }

    public init(_ accountId: Id<Account>, destroy ids: [Id<Email>]) {
        self.accountId = accountId
        self.ids = []
        patches = []
        destroyed = ids
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        try c.encode(accountId, forKey: "accountId")
        if !destroyed.isEmpty { return try c.encode(destroyed, forKey: "destroy") }
        var update = c.nestedContainer(keyedBy: AnyKey.self, forKey: "update")
        for id in ids { try update.encode(patches, forKey: id.rawValue) }
    }
}

/// What a `/set` or `/import` call made, when only one thing was asked for.
public struct CreateResponse<Entity>: Decodable, Sendable {
    struct Created: Decodable { let id: Id<Entity> }
    public let result: Result<Id<Entity>, SetError>

    private enum Keys: CodingKey { case created, notCreated }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if let made = try c.decodeIfPresent([String: Created].self, forKey: .created)?.values.first {
            result = .success(made.id)
        } else if let error = try c.decodeIfPresent([String: SetError].self, forKey: .notCreated)?.values.first {
            result = .failure(error)
        } else {
            throw JMAPError.malformedResponse("nothing created")
        }
    }
}

/// `Email/import`, for one uploaded message.
public struct EmailImport: JMAPMethod {
    public typealias Response = CreateResponse<Email>
    public static let name = "Email/import"
    public static let capabilities: [Capability] = [.mail]

    struct Message: Encodable {
        let blobId: Id<Blob>
        let mailboxIds: [Id<Mailbox>: Bool]
        let keywords: [String: Bool]
    }

    let accountId: Id<Account>
    let emails: [String: Message]

    public init(_ accountId: Id<Account>, blob: Id<Blob>, into mailbox: Id<Mailbox>, keywords: [String]) {
        self.accountId = accountId
        let keywords = Dictionary(uniqueKeysWithValues: keywords.map { ($0, true) })
        emails = ["new": Message(blobId: blob, mailboxIds: [mailbox: true], keywords: keywords)]
    }
}

/// `EmailSubmission/set`, to send one email. Recipients come from its headers. If it's accepted, the
/// server applies `patches` to the email in the same step.
public struct EmailSubmissionSet: JMAPMethod {
    public typealias Response = CreateResponse<EmailSubmission>
    public static let name = "EmailSubmission/set"
    public static let capabilities: [Capability] = [.submission, .mail]

    struct New: Encodable { let identityId: Id<Identity>, emailId: Id<Email> }

    let accountId: Id<Account>
    let new: New
    let patches: [EmailPatch]

    public init(_ accountId: Id<Account>, send email: Id<Email>, as identity: Id<Identity>, thenApply patches: [EmailPatch]) {
        self.accountId = accountId
        new = New(identityId: identity, emailId: email)
        self.patches = patches
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        try c.encode(accountId, forKey: "accountId")
        try c.encode(["new": new], forKey: "create")
        var updates = c.nestedContainer(keyedBy: AnyKey.self, forKey: "onSuccessUpdateEmail")
        try updates.encode(patches, forKey: "#new")
    }
}

public struct EmailSubmissionQueryResponse: Decodable, Sendable { public let ids: [Id<EmailSubmission>] }

/// `EmailSubmission/query`, for every attempt to send one email.
public struct EmailSubmissionQuery: JMAPMethod {
    public typealias Response = EmailSubmissionQueryResponse
    public static let name = "EmailSubmission/query"
    public static let capabilities: [Capability] = [.submission]

    let accountId: Id<Account>
    let filter: [String: [Id<Email>]]

    public init(_ accountId: Id<Account>, of email: Id<Email>) {
        self.accountId = accountId
        filter = ["emailIds": [email]]
    }
}

/// `Mailbox/set`, to create one mailbox.
public struct MailboxCreate: JMAPMethod {
    public typealias Response = CreateResponse<Mailbox>
    public static let name = "Mailbox/set"
    public static let capabilities: [Capability] = [.mail]

    let accountId: Id<Account>
    let create: [String: [String: String]]

    public init(_ accountId: Id<Account>, name: String) {
        self.accountId = accountId
        create = ["new": ["name": name]]
    }
}
