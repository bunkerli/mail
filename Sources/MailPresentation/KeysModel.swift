import Foundation
import MailEngine
import Observation

/// The user's keys, and adding and removing them.
@MainActor @Observable
public final class KeysModel {
    public enum Problem: Equatable { case unreadable, notSaved, notRemoved, notMade, notExported }

    /// A key ready to be saved to a file.
    public struct Export: Sendable { public let name: String, data: Data }

    public private(set) var keys: [KeySummary] = []
    public private(set) var problem: Problem?
    /// The chosen file is locked, so ask for its password.
    public private(set) var needsPassword = false
    /// The last password given was wrong.
    public private(set) var passwordWasWrong = false
    public private(set) var isImporting = false
    public private(set) var export: Export?
    /// The user's addresses, to offer them for new keys.
    public internal(set) var identities: [MailIdentity] = []

    @ObservationIgnored let store: KeyStore
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var lockedFile: Data?

    nonisolated private static let maxFileBytes = 10 << 20

    init(store: KeyStore) {
        self.store = store
        // Reading the keys may make macOS ask for access, so this waits until they're needed.
    }

    isolated deinit { following?.cancel() }

    public func start() {
        guard following == nil else { return }
        following = Task { [weak self, store] in
            for await keys in await store.summaries() { self?.keys = keys }
        }
    }

    public func importFile(at url: URL) async {
        problem = nil
        guard let file = try? await Self.read(url) else { problem = .unreadable; return }
        await importFile(file)
    }

    public func importFile(_ file: Data) async {
        cancelImport()
        await run(file, password: "")
    }

    public func unlock(with password: String) async {
        guard let lockedFile else { return }
        await run(lockedFile, password: password)
    }

    public func cancelImport() {
        lockedFile = nil
        needsPassword = false
        passwordWasWrong = false
        problem = nil
    }

    public func remove(_ key: KeySummary) async {
        problem = nil
        do { try await store.remove(key.id) } catch { problem = .notRemoved }
    }

    /// The address to suggest for a new key: the first that doesn't have one, if any.
    public var suggestedIdentity: MailIdentity? {
        let taken = Set(keys.filter { $0.kind == .openPGPSecret }.flatMap(\.emails))
        let possible = identities.prefix(100).filter { !$0.email.hasPrefix("*") }
        return possible.first { !taken.contains($0.email.lowercased()) } ?? possible.first
    }

    /// Makes an OpenPGP key. Returns whether that worked.
    public func makeKey(name: String, email: String) async -> Bool {
        problem = nil
        do { try await store.makeKey(name: name, email: email) } catch {
            problem = error == .notSaved ? .notSaved : .notMade
            return false
        }
        return true
    }

    /// Prepares the public half for other people, or with a password, a copy of the whole key.
    public func export(_ key: KeySummary, password: String? = nil) async {
        problem = nil
        do {
            let data = if let password { try await store.exportSecret(key.id, password: password) } else { try await store.exportPublic(key.id) }
            let name = key.emails.first ?? "key"
            export = Export(name: password == nil ? "\(name) public key.asc" : "\(name) key backup.asc", data: data)
        } catch {
            problem = .notExported
        }
    }

    public func finishExport(succeeded: Bool) {
        export = nil
        if !succeeded { problem = .notExported }
    }

    private func run(_ file: Data, password: String) async {
        guard !isImporting else { return }
        isImporting = true
        defer { isImporting = false }
        do {
            try await store.importFile(file, password: password)
            cancelImport()
        } catch .needsPassword {
            passwordWasWrong = needsPassword
            lockedFile = file
            needsPassword = true
        } catch {
            cancelImport()
            problem = error == .notSaved ? .notSaved : .unreadable
        }
    }

    @concurrent
    private static func read(_ url: URL) async throws -> Data {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: maxFileBytes + 1), data.count <= maxFileBytes else { throw CocoaError(.fileReadTooLarge) }
        return data
    }
}
