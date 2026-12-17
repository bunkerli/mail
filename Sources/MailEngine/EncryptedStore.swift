import CryptoKit
import Foundation
import SQLite3

/// A size-capped table of encrypted values in one file. When it's full, the entries that went
/// unused the longest are deleted.
///
/// Someone with only the file can see how many entries there are and how big, but not their names
/// or contents. A value copied onto another name is rejected, because its name is authenticated.
final class EncryptedStore {
    struct Failure: Error { let code: Int32 }

    private static let format = 1
    /// Entries used at this time are never evicted.
    private static let pinned = Int.max

    private let database: Database
    private let encryption: SymmetricKey
    private let naming: SymmetricKey
    private let limit: Int
    private(set) var size: Int
    private var clock: Int

    /// Opens the file, or starts a new one if it's damaged, from another version, or has another key.
    ///
    /// `isDurable` makes sure that nothing written is lost in a power cut, which takes longer.
    static func open(_ file: URL, key: Data, limit: Int, isDurable: Bool = false) throws -> EncryptedStore {
        do {
            return try EncryptedStore(file, key, limit, isDurable)
        } catch let failure as Failure where isDurable && ![SQLITE_MISMATCH, SQLITE_NOTADB, SQLITE_CORRUPT].contains(failure.code) {
            throw failure  // Perhaps a full disk. What's in the file may still be fine.
        } catch {}
        try delete(file)
        return try EncryptedStore(file, key, limit, isDurable)
    }

    static func delete(_ file: URL) throws {
        for suffix in ["", "-wal", "-shm"] {
            do {
                try FileManager.default.removeItem(atPath: file.path(percentEncoded: false) + suffix)
            } catch CocoaError.fileNoSuchFile {}
        }
    }

    private init(_ file: URL, _ key: Data, _ limit: Int, _ isDurable: Bool) throws {
        guard key.count == 32 else { throw Failure(code: SQLITE_MISUSE) }
        func derive(_ purpose: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: .init(data: key), info: Data(purpose.utf8), outputByteCount: 32)
        }
        encryption = derive("bunkerli cache values")
        naming = derive("bunkerli cache names")
        self.limit = limit
        database = try Database(file)
        try database.run("PRAGMA journal_mode = WAL")
        try database.run("PRAGMA synchronous = \(isDurable ? "FULL" : "NORMAL")")
        try database.run(
            "CREATE TABLE IF NOT EXISTS entries (name BLOB PRIMARY KEY, used INTEGER NOT NULL, size INTEGER NOT NULL, value BLOB NOT NULL)")
        try database.run("CREATE INDEX IF NOT EXISTS age ON entries (used, size)")
        size = try database.integer("SELECT total(size) FROM entries")
        clock = try database.integer("SELECT ifnull(max(used), 0) FROM entries WHERE used < ?", .integer(Self.pinned))

        let version = try database.integer("PRAGMA user_version")
        if version == 0, size == 0 {
            try database.run("PRAGMA user_version = \(Self.format)")
            try write([("check", Data())], pinned: true)
        } else if version != Self.format || read("check") == nil {
            throw Failure(code: SQLITE_MISMATCH)
        }
    }

    /// `nil` if it was never stored, has been evicted, or can't be read.
    func read(_ name: String) -> Data? {
        let hashed = hash(name)
        var value: Data?
        try? database.run("SELECT value FROM entries WHERE name = ?", .data(hashed)) { value = $0.data(0) }
        guard let value, let box = try? AES.GCM.SealedBox(combined: value),
            let plain = try? AES.GCM.open(box, using: encryption, authenticating: hashed)
        else { return nil }
        clock += 1
        try? database.run(
            "UPDATE entries SET used = ? WHERE name = ? AND used < ?", .integer(clock), .data(hashed), .integer(Self.pinned))
        return plain
    }

    /// Writes all the values or none of them.
    func write(_ entries: [(name: String, value: Data)], pinned: Bool = false) throws {
        try transaction {
            for (name, value) in entries {
                let hashed = hash(name)
                try delete(hashed)
                let sealed = try AES.GCM.seal(value, using: encryption, authenticating: hashed).combined!
                // One value must not push out everything else.
                guard sealed.count <= limit / 4 else { continue }
                clock += 1
                let cost = sealed.count + 128
                try database.run(
                    "INSERT INTO entries (name, used, size, value) VALUES (?, ?, ?, ?)",
                    .data(hashed), .integer(pinned ? Self.pinned : clock), .integer(cost), .data(sealed))
                size += cost
            }
            try evict()
        }
    }

    func remove(_ names: [String]) throws {
        try transaction { for name in names { try delete(hash(name)) } }
    }

    func transaction(_ body: () throws -> Void) throws {
        let before = size
        try database.run("BEGIN IMMEDIATE")
        do {
            try body()
            try database.run("COMMIT")
        } catch {
            try? database.run("ROLLBACK")
            size = before
            throw error
        }
    }

    private func evict() throws {
        guard size > limit else { return }
        // Go a little below the limit, so this doesn't run on every write.
        let target = limit / 10 * 9
        while size > target {
            var oldest: [(name: Data, size: Int)] = []
            try database.run("SELECT name, size FROM entries WHERE used < ? ORDER BY used LIMIT 100", .integer(Self.pinned)) {
                oldest.append(($0.data(0), $0.integer(1)))
            }
            guard !oldest.isEmpty else { return }
            for entry in oldest where size > target {
                try database.run("DELETE FROM entries WHERE name = ?", .data(entry.name))
                size -= entry.size
            }
        }
    }

    private func delete(_ hashed: Data) throws {
        var old = 0
        try database.run("SELECT size FROM entries WHERE name = ?", .data(hashed)) { old = $0.integer(0) }
        guard old > 0 else { return }
        try database.run("DELETE FROM entries WHERE name = ?", .data(hashed))
        size -= old
    }

    private func hash(_ name: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(name.utf8), using: naming))
    }
}

/// The few parts of SQLite that the store needs. Not thread-safe, so its owner must be.
private final class Database {
    enum Value { case integer(Int), data(Data) }

    struct Row {
        fileprivate let statement: OpaquePointer
        func integer(_ column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }
        func data(_ column: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }

    private static let copiesValue = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    init(_ file: URL) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        try check(sqlite3_open_v2(file.path(percentEncoded: false), &handle, flags, nil))
        sqlite3_busy_timeout(handle, 1000)
    }

    deinit {
        statements.values.forEach { sqlite3_finalize($0) }
        sqlite3_close_v2(handle)
    }

    func run(_ sql: String, _ values: Value..., row: (Row) -> Void = { _ in }) throws {
        try run(sql, values, row: row)
    }

    func integer(_ sql: String, _ values: Value...) throws -> Int {
        var result = 0
        try run(sql, values) { result = $0.integer(0) }
        return result
    }

    private func run(_ sql: String, _ values: [Value], row: (Row) -> Void) throws {
        let statement = try prepared(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .integer(let value): try check(sqlite3_bind_int64(statement, position, Int64(value)))
            case .data(let data):
                try check(data.withUnsafeBytes {
                    sqlite3_bind_blob64(statement, position, $0.baseAddress, sqlite3_uint64($0.count), Self.copiesValue)
                })
            }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row(Row(statement: statement))
            case SQLITE_DONE: return
            case let code: throw EncryptedStore.Failure(code: code)
            }
        }
    }

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let statement = statements[sql] { return statement }
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
        guard let statement else { throw EncryptedStore.Failure(code: SQLITE_MISUSE) }
        statements[sql] = statement
        return statement
    }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw EncryptedStore.Failure(code: code) }
    }
}
