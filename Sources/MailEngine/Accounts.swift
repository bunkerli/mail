import Foundation
import Security

/// Identifies one of the user's accounts on this device. Never sent anywhere.
public struct AccountID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// The only account that earlier versions had.
    public static let first = AccountID(rawValue: "primary")
    public static func new() -> AccountID { AccountID(rawValue: UUID().uuidString) }
}

/// Servers number messages for each account separately, so an id alone can mean several messages.
public struct MessageKey: Hashable, Sendable {
    public let account: AccountID
    public let id: MessageID
    public init(account: AccountID, id: MessageID) { self.account = account; self.id = id }
}

public enum AccountColor: String, Codable, Sendable, CaseIterable, Hashable {
    case blue, orange, green, purple, pink, teal, red, brown

    /// The first that isn't in use, so that accounts are easy to tell apart.
    public static func unused(by accounts: [AccountColor]) -> AccountColor {
        allCases.first { !accounts.contains($0) } ?? allCases[accounts.count % allCases.count]
    }
}

/// How an account is shown next to its mail.
public struct AccountStyle: Sendable, Hashable, Identifiable {
    public let id: AccountID
    public let name: String
    public let color: AccountColor
    public init(id: AccountID, name: String, color: AccountColor) { self.id = id; self.name = name; self.color = color }
}

/// How an account looks in the sidebar.
public struct SidebarSettings: Codable, Sendable, Hashable {
    /// Labels in the order the user put them. Missing ones keep the server's order, after these.
    public var order: [LabelID] = []
    /// Labels left out, with everything below them.
    public var hidden: Set<LabelID> = []
    /// Shows only the account's name.
    public var isCollapsed = false
    /// Labels whose labels inside aren't shown.
    public var folded: Set<LabelID> = []

    public init(order: [LabelID] = [], hidden: Set<LabelID> = [], isCollapsed: Bool = false, folded: Set<LabelID> = []) {
        self.order = order; self.hidden = hidden; self.isCollapsed = isCollapsed; self.folded = folded
    }

    /// Earlier versions saved less. Failing here would lose the whole account.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        order = (try? values.decodeIfPresent([LabelID].self, forKey: .order)) ?? []
        hidden = (try? values.decodeIfPresent(Set<LabelID>.self, forKey: .hidden)) ?? []
        isCollapsed = (try? values.decodeIfPresent(Bool.self, forKey: .isCollapsed)) ?? false
        folded = (try? values.decodeIfPresent(Set<LabelID>.self, forKey: .folded)) ?? []
    }

    /// The labels in the user's order, each below its parent. Never call this on the main actor: it
    /// takes as long as there are labels.
    public func arranged(_ labels: [MailLabel], includingHidden: Bool = false) -> [MailLabel] {
        arrange(labels, includingHidden: includingHidden).map(\.label)
    }

    /// The same for the sidebar, which leaves out what's inside folded labels. `folding` is `nil` for a label
    /// with nothing inside, or else whether it's folded.
    public func sidebar(_ labels: [MailLabel]) -> [(label: MailLabel, folding: Bool?)] {
        arrange(labels, includingHidden: false, unfolding: false)
    }

    private func arrange(_ labels: [MailLabel], includingHidden: Bool, unfolding: Bool = true) -> [(label: MailLabel, folding: Bool?)] {
        let known = Set(labels.map(\.id))
        let rank = Dictionary(order.enumerated().map { ($1, $0) }) { first, _ in first }
        var children: [LabelID?: [Int]] = [:]
        for (index, label) in labels.enumerated() {
            children[label.parentID.flatMap { known.contains($0) && $0 != label.id ? $0 : nil }, default: []].append(index)
        }
        for parent in Array(children.keys) {
            children[parent]!.sort { (rank[labels[$0].id] ?? .max, $0) < (rank[labels[$1].id] ?? .max, $1) }
        }
        var result: [(label: MailLabel, folding: Bool?)] = [], visited = Set<Int>()
        result.reserveCapacity(labels.count)
        // Each with whether it's left out because of a label above it.
        var next = (children[nil] ?? []).reversed().map { ($0, false) }
        while let (index, isUnderHidden) = next.popLast() {
            guard visited.insert(index).inserted else { continue }
            let label = labels[index], inside = children[label.id] ?? []
            let isHidden = isUnderHidden || (!includingHidden && hidden.contains(label.id))
            let isFolded = !unfolding && folded.contains(label.id)
            if !isHidden { result.append((label, inside.isEmpty ? nil : isFolded)) }
            next += inside.reversed().map { ($0, isHidden || isFolded) }
        }
        // Parents that point at each other never reach the top. Better shown out of place than lost.
        if visited.count < labels.count {
            for (index, label) in labels.enumerated() where !visited.contains(index) && (includingHidden || !hidden.contains(label.id)) {
                result.append((label, nil))
            }
        }
        return result
    }
}

public struct StoredAccount: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable { case jmap, gmail }

    public let id: AccountID
    public let kind: Kind
    public let sessionURL: URL
    public let user: String
    public var password: String
    /// Unlocks the mail kept on disk. Without one, nothing is kept.
    public var cacheKey: Data?
    /// The user's main address here. Every other address is an alias.
    public let email: String
    public var name: String
    public var color: AccountColor
    public var aliases: AliasSettings
    public var sidebar: SidebarSettings

    public static let gmailURL = URL(string: "imaps://imap.gmail.com")!

    public init(
        id: AccountID = .first, kind: Kind = .jmap, sessionURL: URL, user: String, password: String, cacheKey: Data? = nil, email: String? = nil,
        name: String? = nil, color: AccountColor = .blue, aliases: AliasSettings = .init(), sidebar: SidebarSettings = .init()
    ) {
        self.id = id; self.kind = kind; self.sessionURL = sessionURL; self.user = user; self.password = password; self.cacheKey = cacheKey
        self.email = email ?? user
        self.name = name ?? Self.defaultName(for: email ?? user)
        self.color = color; self.aliases = aliases; self.sidebar = sidebar
    }

    /// Earlier versions saved only how to sign in.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decodeIfPresent(AccountID.self, forKey: .id) ?? .first, kind: try values.decodeIfPresent(Kind.self, forKey: .kind) ?? .jmap,
            sessionURL: try values.decode(URL.self, forKey: .sessionURL),
            user: try values.decode(String.self, forKey: .user), password: try values.decode(String.self, forKey: .password),
            cacheKey: try values.decodeIfPresent(Data.self, forKey: .cacheKey), email: try values.decodeIfPresent(String.self, forKey: .email),
            name: try values.decodeIfPresent(String.self, forKey: .name),
            color: try values.decodeIfPresent(AccountColor.self, forKey: .color) ?? .blue,
            aliases: try values.decodeIfPresent(AliasSettings.self, forKey: .aliases) ?? .init(),
            sidebar: try values.decodeIfPresent(SidebarSettings.self, forKey: .sidebar) ?? .init())
    }

    public var style: AccountStyle { AccountStyle(id: id, name: name.isEmpty ? Self.defaultName(for: email) : name, color: color) }

    public static func defaultName(for email: String) -> String {
        email.split(separator: "@").dropFirst().last.map(String.init) ?? email
    }
}

public struct KeychainError: Error, Sendable {
    public let status: OSStatus
    /// The device hasn't been unlocked yet. Trying again later will work.
    public var isLocked: Bool { status == errSecInteractionNotAllowed }
}

public protocol AccountStorage: Sendable {
    func load() async throws -> [StoredAccount]
    func save(_ accounts: [StoredAccount]) async throws
}

/// Where the Keychain items of this build are. Debug builds have their own, so that working on Bunkerli Mail can't
/// touch the accounts and keys of the installed app.
enum KeychainName {
    #if DEBUG
    static let prefix = "bunkerli-mail.dev."
    #else
    static let prefix = "bunkerli-mail."
    #endif
}

/// Keeps the sign-in details in the Keychain, on this device only. It's an actor because Keychain
/// calls block, and may wait for the user.
public actor CredentialStore: AccountStorage {
    private let service: String

    public init() { service = KeychainName.prefix + "account" }
    init(service: String) { self.service = service }

    public func load() throws -> [StoredAccount] {
        if let data = try read("accounts") { return try JSONDecoder().decode([StoredAccount].self, from: data) }
        // Earlier versions had a single account.
        return try read("primary").map { [try JSONDecoder().decode(StoredAccount.self, from: $0)] } ?? []
    }

    public func save(_ accounts: [StoredAccount]) throws {
        if accounts.isEmpty {
            try delete("accounts")
        } else {
            let value: [CFString: Any] = [
                kSecValueData: try JSONEncoder().encode(accounts), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            // Replaced in one step, so a failure can't lose the other accounts.
            var status = SecItemUpdate(query("accounts") as CFDictionary, value as CFDictionary)
            if status == errSecItemNotFound { status = SecItemAdd(query("accounts").merging(value) { $1 } as CFDictionary, nil) }
            guard status == errSecSuccess else { throw KeychainError(status: status) }
        }
        try delete("primary")
    }

    private func query(_ name: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: name]
    }

    private func read(_ name: String) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query(name).merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return data
    }

    private func delete(_ name: String) throws {
        let status = SecItemDelete(query(name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
