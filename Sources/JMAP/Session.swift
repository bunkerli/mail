import Foundation

public struct Capability: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let core = Capability(rawValue: "urn:ietf:params:jmap:core")
    public static let mail = Capability(rawValue: "urn:ietf:params:jmap:mail")
    public static let submission = Capability(rawValue: "urn:ietf:params:jmap:submission")
}

/// The session resource (RFC 8620 §2).
public struct Session: Decodable, Sendable {
    public struct CoreLimits: Decodable, Sendable {
        public let maxConcurrentRequests: Int
        public let maxCallsInRequest: Int
        public let maxObjectsInGet: Int
        public let maxObjectsInSet: Int
        /// In bytes.
        public let maxSizeUpload: Int
    }

    public struct MailLimits: Decodable, Sendable {
        /// `nil` means no limit. A value of 1 means the server has folders, not labels.
        public let maxMailboxesPerEmail: Int?
    }

    public struct AccountInfo: Decodable, Sendable {
        public let name: String
        public let isPersonal: Bool
        public let isReadOnly: Bool
        public let mail: MailLimits?
        public let capabilities: Set<Capability>

        private enum Keys: CodingKey { case name, isPersonal, isReadOnly, accountCapabilities }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            name = try c.decode(String.self, forKey: .name)
            isPersonal = try c.decode(Bool.self, forKey: .isPersonal)
            isReadOnly = try c.decode(Bool.self, forKey: .isReadOnly)
            let caps = try c.nestedContainer(keyedBy: AnyKey.self, forKey: .accountCapabilities)
            capabilities = Set(caps.allKeys.map { Capability(rawValue: $0.stringValue) })
            mail = try caps.decodeIfPresent(MailLimits.self, forKey: AnyKey(Capability.mail.rawValue))
        }
    }

    public let limits: CoreLimits
    public let capabilities: Set<Capability>
    public let accounts: [Id<Account>: AccountInfo]
    public let primaryAccounts: [String: Id<Account>]
    public let username: String
    public let apiUrl: String
    public let downloadUrl: String
    public let uploadUrl: String
    public let eventSourceUrl: String
    public let state: String

    private enum Keys: CodingKey {
        case capabilities, accounts, primaryAccounts, username
        case apiUrl, downloadUrl, uploadUrl, eventSourceUrl, state
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let caps = try c.nestedContainer(keyedBy: AnyKey.self, forKey: .capabilities)
        capabilities = Set(caps.allKeys.map { Capability(rawValue: $0.stringValue) })
        limits = try caps.decode(CoreLimits.self, forKey: AnyKey(Capability.core.rawValue))
        accounts = try c.decode([Id<Account>: AccountInfo].self, forKey: .accounts)
        primaryAccounts = try c.decode([String: Id<Account>].self, forKey: .primaryAccounts)
        username = try c.decode(String.self, forKey: .username)
        apiUrl = try c.decode(String.self, forKey: .apiUrl)
        downloadUrl = try c.decode(String.self, forKey: .downloadUrl)
        uploadUrl = try c.decode(String.self, forKey: .uploadUrl)
        eventSourceUrl = try c.decode(String.self, forKey: .eventSourceUrl)
        state = try c.decode(String.self, forKey: .state)
    }

    public func primaryAccount(for capability: Capability) -> Id<Account>? {
        primaryAccounts[capability.rawValue]
    }
}
