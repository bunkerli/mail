import CryptoKit
import Foundation

/// Keeps recently used mail on disk, encrypted, so the app can show something before it reaches the
/// server. It's only ever a copy: anything missing or unreadable is loaded from the server again.
public actor MailCache {
    struct SavedAccount: Codable, Equatable {
        /// Everything up to this point in the server's history has been applied to the cache.
        let token: SyncToken
        let labels: [MailLabel]
    }

    /// The start of a list. The rows are stored by message, so that deleting a message removes its
    /// row from every list.
    struct SavedList: Codable, Equatable {
        let ids: [MessageID]
        let total: Int
        let version: String
        /// The newest messages of conversations that have more than one.
        var conversations: [ConversationID: [MessageID]]?
    }

    struct SavedRow: Codable {
        let row: MessageRow
        /// When the row's flags were known to be right.
        let token: SyncToken
        /// Rows made by an older version may lack what a newer one finds out, such as who really sent a
        /// message. Those are loaded again. Count it up when that happens.
        var format: Int? = SavedRow.currentFormat
        static let currentFormat = 3
    }

    public static let defaultLimit = 200 << 20

    private enum State { case unopened, open(EncryptedStore), unavailable }

    private let file: URL
    private let key: Data
    private let limit: Int
    private var state = State.unopened
    /// Messages deleted while the app runs, so a download that finishes late can't save them again.
    private var removed: Set<MessageID> = []

    /// `key` is 32 random bytes. The file is opened on first use.
    public init(file: URL, key: Data, limit: Int = MailCache.defaultLimit) {
        self.file = file; self.key = key; self.limit = limit
    }

    /// In the system's cache folder, which isn't backed up and may be emptied when space is short.
    public static func defaultFile(for account: AccountID = .first, isDevelopment: Bool = false) throws -> URL {
        try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: (isDevelopment ? "development" : "mail") + suffix(account) + ".cache")
    }

    /// The first account keeps the name that the file had when there was only one.
    static func suffix(_ account: AccountID) -> String {
        account == .first ? "" : "-" + account.rawValue.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    public static func makeKey() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    /// Deletes the file. Nothing is read or written after this.
    public func erase() {
        state = .unavailable
        try? EncryptedStore.delete(file)
    }

    private var store: EncryptedStore? {
        if case .unopened = state {
            state = (try? EncryptedStore.open(file, key: key, limit: limit)).map(State.open) ?? .unavailable
        }
        return if case .open(let store) = state { store } else { nil }
    }

    var size: Int { store?.size ?? 0 }

    // MARK: - Contents

    func account() -> SavedAccount? { value("account") }
    func content(of id: MessageID) -> MessageContent? { value(Self.name(content: id)) }

    /// The rows may be incomplete, because each can be evicted separately.
    func list(_ query: ListQuery) -> (list: SavedList, rows: [SavedRow])? {
        guard let name = Self.name(list: query), let list: SavedList = value(name) else { return nil }
        let others = (list.conversations ?? [:]).values.joined()
        let rows: [SavedRow] = (list.ids + Set(others).subtracting(list.ids)).compactMap { value(Self.name(row: $0)) }
        guard rows.allSatisfy({ $0.format == SavedRow.currentFormat }) else { return nil }
        return (list, rows)
    }

    /// An encrypted or signed message as it was sent. It's never saved decrypted.
    func original(of id: MessageID) -> Data? { store?.read(Self.name(original: id)) }
    func save(original: Data, of id: MessageID) {
        if !removed.contains(id) { try? store?.write([(Self.name(original: id), original)], pinned: false) }
    }

    /// Keys found for someone the user writes to. They stay until signing out: were one to disappear,
    /// the next message to that person would go out unencrypted.
    func keys(of address: String) -> FoundKeys? { value("keys of " + address) }
    func save(_ keys: FoundKeys, of address: String) {
        var owners: [String] = value("key owners") ?? []
        if !owners.contains(address) {
            owners.append(address)
            write([("key owners", owners)], pinned: true)
        }
        write([("keys of " + address, keys)], pinned: true)
    }

    /// Who the user writes with, a page of messages at a time, and how far that has got.
    func people(page: Int) -> [AddressBook.Message]? { value("people \(page)") }
    func peoplePosition() -> AddressBook.Position? { value("people") }
    /// Returns whether that worked.
    func save(people pages: [Int: [AddressBook.Message]], _ position: AddressBook.Position) -> Bool {
        // Together, so the position never says more than what's there.
        write(pages.map { ("people \($0)", $1) } + [("people", position)], pinned: true)
    }

    /// For noticing new mail after a restart.
    func seen() -> Arrivals.Seen? { value("seen") }
    func save(_ seen: Arrivals.Seen) { write([("seen", seen)], pinned: true) }

    func save(_ account: SavedAccount) { write([("account", account)], pinned: true) }
    func save(_ content: MessageContent) {
        if !removed.contains(content.id) { write([(Self.name(content: content.id), content)]) }
    }

    func save(_ list: SavedList, _ rows: [MessageRow], at token: SyncToken, for query: ListQuery) {
        guard let name = Self.name(list: query) else { return }
        write(rows.map { (Self.name(row: $0.id), SavedRow(row: $0, token: token)) } + [(name, list)])
    }

    /// Forgets messages that were deleted on the server.
    func remove(_ ids: [MessageID]) {
        guard !ids.isEmpty else { return }
        removed.formUnion(ids)
        try? store?.remove(ids.flatMap { [Self.name(row: $0), Self.name(content: $0), Self.name(original: $0)] })
    }

    /// Starts again with an empty file, apart from other people's keys.
    func removeAll() {
        guard case .open = state else { return }
        let owners: [String] = value("key owners") ?? []
        let found = owners.compactMap { owner in keys(of: owner).map { (owner, $0) } }
        state = .unopened
        try? EncryptedStore.delete(file)
        for (owner, keys) in found { save(keys, of: owner) }
    }

    private static func name(row id: MessageID) -> String { "row " + id.rawValue }
    private static func name(content id: MessageID) -> String { "content " + id.rawValue }
    private static func name(original id: MessageID) -> String { "original " + id.rawValue }
    /// Only labels are saved. Searches aren't, so no trace of them stays on disk.
    private static func name(list query: ListQuery) -> String? {
        guard case .label(let label) = query.filter else { return nil }
        return (query.groupsConversations ? "conversations " : "messages ") + label.rawValue
    }

    private func value<T: Decodable>(_ name: String) -> T? {
        store?.read(name).flatMap { try? PropertyListDecoder().decode(T.self, from: $0) }
    }

    @discardableResult
    private func write(_ entries: [(String, any Encodable)], pinned: Bool = false) -> Bool {
        guard let store else { return false }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        do {
            var encoded: [(name: String, value: Data)] = []
            for (name, value) in entries { encoded.append((name, try encoder.encode(value))) }
            try store.write(encoded, pinned: pinned)
            return true
        } catch { return false }  // A full disk, say. The mail is still on the server.
    }
}
