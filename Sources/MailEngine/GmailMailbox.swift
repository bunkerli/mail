import Foundation
import IMAP
import Synchronization

/// How to sign in to Gmail. The password can be replaced while the account is in use.
public final class GmailAccess: Sendable {
    /// Gmail turns further connections away at 15, and the user may have other mail programs.
    static let maxSessions = 4

    let user: String
    let opener: any ByteStreamOpener
    private let password: Mutex<String>
    private let shelf = Shelf()

    public init(user: String, password: String, opener: any ByteStreamOpener = TLSOpener()) {
        self.user = user
        self.opener = opener
        self.password = Mutex(Self.cleaned(password))
    }

    public func replace(with new: String) { password.withLock { $0 = Self.cleaned(new) } }
    var currentPassword: String { password.withLock { $0 } }

    /// Google shows app passwords in groups of four letters, but the spaces aren't part of them.
    private static func cleaned(_ password: String) -> String {
        let compact = password.filter { !$0.isWhitespace }
        return compact.count == 16 && compact.allSatisfy { $0.isASCII && $0.isLetter } ? compact : password
    }

    func connect() async throws -> IMAPSession {
        do {
            return try await IMAPSession.open(opener, host: "imap.gmail.com", user: user, password: currentPassword)
        } catch IMAPError.signIn {
            throw BackendError.needsSignIn
        }
    }

    /// Lends a connection to `body`, which then has it alone. Don't use it any longer than that.
    func use<T: Sendable>(isolation: isolated (any Actor)? = #isolation, _ body: (IMAPSession) async throws -> T) async throws -> T {
        try await shelf.waitForTurn()
        let session: IMAPSession
        do {
            session = if let kept = await shelf.take() { kept } else { try await connect() }
        } catch {
            await shelf.endTurn(nil)
            throw error
        }
        do {
            let result = try await body(session)
            await shelf.endTurn(session)
            return result
        } catch let error as IMAPError {
            // The server said no, but the connection is fine.
            await shelf.endTurn(session)
            throw error
        } catch {
            session.close()
            // What broke this connection broke the others too. Finding that out one by one takes long.
            if error is URLError { await shelf.clear() }
            await shelf.endTurn(nil)
            throw error
        }
    }

    /// Ends connections that nobody is using.
    public func disconnect() async { await shelf.clear() }

    private actor Shelf {
        private var kept: [IMAPSession] = []
        private var lent = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func waitForTurn() async throws {
            if lent < GmailAccess.maxSessions { lent += 1 } else { await withCheckedContinuation { waiting.append($0) } }
            // The turn has to be given back, also by someone who no longer needs it.
            if Task.isCancelled {
                endTurn(nil)
                throw CancellationError()
            }
        }

        func take() async -> IMAPSession? {
            while let session = kept.popLast() {
                let idle = ContinuousClock.now - (await session.lastUse)
                if idle < .seconds(20) { return session }
                // The connection may have died in the meantime, such as while the Mac was asleep. Finding out
                // now means that nothing has to be tried twice later.
                if idle < .seconds(600), (try? await session.run([.raw("NOOP")], timeout: .seconds(5))) != nil { return session }
                session.close()
            }
            return nil
        }

        func endTurn(_ session: IMAPSession?) {
            if let session { kept.append(session) }
            if waiting.isEmpty { lent -= 1 } else { waiting.removeFirst().resume() }
        }

        func clear() {
            kept.forEach { $0.close() }
            kept = []
        }
    }
}

/// Keeps a `GmailIndex` up to date with the server, and on disk.
actor GmailMailbox {
    /// The folders that Gmail gives a special meaning, by the names they have in the user's language.
    struct Folders: Sendable, Equatable {
        var all = "", inbox = "INBOX"
        var trash: String?, junk: String?, drafts: String?, sent: String?, important: String?, starred: String?
        /// Everything that can be opened, including the above.
        var listed: [IMAPSession.Listed] = []

        func name(of folder: GmailIndex.Folder) -> String? {
            switch folder {
            case .all: all
            case .trash: trash
            case .junk: junk
            }
        }
    }

    /// What became of a message that was given to Gmail for sending.
    struct Handover: Codable, Sendable, Equatable {
        /// Without angle brackets.
        let messageID: String
        let date: Date
        var isDone: Bool
    }

    static let items = "X-GM-MSGID X-GM-THRID X-GM-LABELS FLAGS INTERNALDATE"
    private static let firstMessages = 500, messagesAtOnce = 5_000
    /// Checked on every sync, in case the server doesn't count a new label as a change.
    private static let recent = 200

    nonisolated let access: GmailAccess
    private let file: URL?
    private let key: Data?
    private var store: EncryptedStore?
    private var index = GmailIndex()
    private var isRestored = false
    private var folders: Folders?
    private var syncing: Task<Void, any Error>?
    private var needsAnotherSync = false
    private var hasSynced = false
    private var handovers: [String: Handover] = [:]
    private var isErased = false
    private var lists: [ListQuery: (revision: UInt32, ids: [UInt64], version: String)] = [:]
    private var counted: (revision: UInt32, counts: [LabelID: GmailIndex.Count])?

    init(access: GmailAccess, file: URL?, key: Data?) { self.access = access; self.file = file; self.key = key }

    // MARK: - Asking

    /// Waits until there's something to show.
    func ready() async throws {
        restore()
        if !hasSynced, index.entries.isEmpty { try await sync() }
    }

    var token: SyncToken { index.token }
    var isComplete: Bool { index.isComplete }
    func changes(since token: SyncToken) throws -> MessageChanges { try index.changes(since: token) }
    func flags(of ids: [UInt64]) -> [UInt64: MessageFlags] {
        ids.reduce(into: [:]) { result, id in index.entries[id].map { result[id] = index.flags(of: $0) } }
    }
    func entries(_ ids: [UInt64]) -> [GmailIndex.Entry] { ids.compactMap { index.entries[$0] } }
    func members(of threads: [UInt64]) -> [UInt64: [UInt64]] {
        threads.reduce(into: [:]) { result, thread in
            let members = index.members(of: thread)
            if !members.isEmpty { result[thread] = members }
        }
    }

    func list(_ query: ListQuery, _ found: [ListQuery.Filter: Set<UInt64>]) -> (ids: [UInt64], version: String) {
        if found.isEmpty, let known = lists[query], known.revision == index.revision { return (known.ids, known.version) }
        let ids = index.list(query, found)
        // Depends only on the order, so it also means something after a restart.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for id in ids { hash = (hash ^ id) &* 0x0000_0100_0000_01b3 }
        let version = String(hash, radix: 36)
        if found.isEmpty {
            if lists.count > 20 { lists = [:] }
            lists[query] = (index.revision, ids, version)
        }
        return (ids, version)
    }

    func counts() -> [LabelID: GmailIndex.Count] {
        if let counted, counted.revision == index.revision { return counted.counts }
        let counts = index.counts()
        counted = (index.revision, counts)
        return counts
    }

    /// Which messages these are, for an answer to a search.
    func ids(of uids: [UInt32], in folder: GmailIndex.Folder) -> Set<UInt64> {
        let known = index.uids(in: folder)
        return Set(uids.compactMap { known[$0] })
    }

    // MARK: - Folders

    func currentFolders() async throws -> Folders {
        if let folders { return folders }
        return try await reloadFolders()
    }

    @discardableResult
    func reloadFolders() async throws -> Folders {
        var new = Folders()
        for folder in try await access.use({ try await $0.folders() }) where !folder.attributes.contains("\\noselect") {
            new.listed.append(folder)
            func has(_ attribute: String) -> Bool { folder.attributes.contains(attribute) }
            if has("\\all") { new.all = folder.name }
            if has("\\trash") { new.trash = folder.name }
            if has("\\junk") { new.junk = folder.name }
            if has("\\drafts") { new.drafts = folder.name }
            if has("\\sent") { new.sent = folder.name }
            if has("\\important") { new.important = folder.name }
            if has("\\flagged") { new.starred = folder.name }
            if folder.name.uppercased() == "INBOX" { new.inbox = folder.name }
        }
        // The user can hide it in Gmail's settings. Nothing works without it.
        guard !new.all.isEmpty else { throw BackendError.rejected("noAllMail") }
        folders = new
        return new
    }

    // MARK: - Syncing

    /// Brings the index up to date. Calls made during a sync share one more run, because what they're
    /// about may have come too late for the current one.
    func sync() async throws {
        if let syncing {
            needsAnotherSync = true
            return try await syncing.value
        }
        restore()
        let task = Task {
            defer { syncing = nil }
            repeat {
                needsAnotherSync = false
                try await syncOnce(limit: index.entries.isEmpty ? Self.firstMessages : 0)
            } while needsAnotherSync
            hasSynced = true
        }
        syncing = task
        try await task.value
    }

    /// Collects some more of a mailbox that's new here. Returns whether there's still more.
    func collectMore() async throws -> Bool {
        if let syncing { try? await syncing.value }
        guard syncing == nil else { return true }
        if hasSynced, index.isComplete { return false }
        let task = Task {
            defer { syncing = nil }
            try await syncOnce(limit: Self.messagesAtOnce)
        }
        syncing = task
        try await task.value
        return !index.isComplete
    }

    /// `limit` is how many messages to add that were there before.
    private func syncOnce(limit: Int) async throws {
        let folders = try await currentFolders()
        try await access.use { session in
            var gone: [(GmailIndex.Folder, [UInt32])] = []
            for folder in GmailIndex.Folder.allCases {
                guard let name = folders.name(of: folder) else {
                    index.states[folder] = .init(isComplete: true)
                    continue
                }
                gone.append((folder, try await sync(folder, name, session, limit, folders)))
            }
            // Only now, because a message that's gone from one folder may have turned up in the next.
            for (folder, uids) in gone { uids.forEach { index.remove($0, from: folder) } }
        }
        save()
    }

    /// Returns what isn't in the folder any more.
    private func sync(
        _ folder: GmailIndex.Folder, _ name: String, _ session: IMAPSession, _ limit: Int, _ folders: Folders
    ) async throws -> [UInt32] {
        if folder != .all, let state = index.states[folder], state.isComplete {
            // Usually nothing has happened there.
            let now = try await session.status(name)
            if now.uidValidity == state.uidValidity, now.changeNumber == state.changeNumber, now.changeNumber != nil, now.uidNext <= state.highest + 1,
                now.count == index.count(in: folder) + state.surplus
            { return [] }
        }
        let opened = try await session.select(name)
        if let state = index.states[folder], state.uidValidity != opened.uidValidity { index.removeAll(in: folder) }
        var state = index.states[folder] ?? .init(uidValidity: opened.uidValidity)

        let known = index.uids(in: folder)
        if !known.isEmpty {
            if let since = state.changeNumber, let now = opened.changeNumber, now != since {
                _ = try await add("1:\(state.highest)", options: "CHANGEDSINCE \(since)", folder, session, folders)
            }
            _ = try await add(UIDSet(known.keys.sorted().suffix(Self.recent)).text, folder, session, folders)
            // "9:*" means the last message if there's none from 9 on.
            if opened.uidNext > state.highest + 1, opened.uidNext - state.highest < UInt32(Self.messagesAtOnce) {
                state.highest = max(state.highest, try await add("\(state.highest + 1):*", after: state.highest, folder, session, folders))
            }
        }
        var gone: [UInt32] = []
        if !state.isComplete || opened.count != index.count(in: folder) + state.surplus {
            let all = Set(opened.count == 0 ? [] : try await session.search([.raw("ALL")]))
            let here = index.uids(in: folder)
            gone = here.keys.filter { !all.contains($0) }
            let missing = all.filter { here[$0] == nil }.sorted(by: >)
            // A mailbox that's already in here only lacks what's new, and that can't wait.
            let room = state.isComplete ? missing.count : here.isEmpty ? max(limit, Self.firstMessages) : limit
            for chunk in Array(missing.prefix(room)).chunked(1_000) { _ = try await add(UIDSet(chunk).text, folder, session, folders) }
            state.isComplete = missing.count <= room
            state.highest = max(state.highest, all.max() ?? 0)
            state.surplus = state.isComplete ? opened.count - (index.count(in: folder) - gone.count) : 0
        }
        state.changeNumber = opened.changeNumber
        index.states[folder] = state
        return gone
    }

    /// Puts messages in the index. Returns the highest number among them.
    private func add(
        _ range: String, options: String = "", after lowest: UInt32 = 0, _ folder: GmailIndex.Folder, _ session: IMAPSession, _ folders: Folders
    ) async throws -> UInt32 {
        var highest: UInt32 = 0
        for message in try await session.fetch(range, Self.items, options: options) where message.uid > lowest {
            guard let found = Self.read(message, folder, folders) else { continue }
            index.put(found, in: folder)
            highest = max(highest, message.uid)
        }
        return highest
    }

    static func read(_ message: IMAPSession.Fetched, _ folder: GmailIndex.Folder, _ folders: Folders) -> GmailIndex.Found? {
        guard let id = message["X-GM-MSGID"]?.number, id != 0, let thread = message["X-GM-THRID"]?.number else { return nil }
        let marks = Set((message["FLAGS"]?.list ?? []).compactMap { $0.text?.lowercased() })
        var flags: GmailIndex.Flags = []
        if marks.contains("\\seen") { flags.insert(.seen) }
        if marks.contains("\\flagged") { flags.insert(.flagged) }
        if marks.contains("\\answered") { flags.insert(.answered) }
        if marks.contains("\\draft") { flags.insert(.draft) }
        if marks.contains("$forwarded") { flags.insert(.forwarded) }
        var labels: [String] = []
        switch folder {
        // Whatever else they had, it doesn't count there.
        case .trash: labels = [folders.trash].compactMap { $0 }
        case .junk: labels = [folders.junk].compactMap { $0 }
        case .all:
            labels = [folders.all]
            for label in (message["X-GM-LABELS"]?.list ?? []).compactMap(\.text) {
                switch label.lowercased() {
                case "\\inbox": labels.append(folders.inbox)
                case "\\sent": folders.sent.map { labels.append($0) }
                case "\\draft", "\\drafts":
                    folders.drafts.map { labels.append($0) }
                    flags.insert(.draft)
                case "\\important": folders.important.map { labels.append($0) }
                case "\\starred": flags.insert(.flagged)
                case let other where other.hasPrefix("\\"): break
                default: labels.append(label)
                }
            }
        }
        return GmailIndex.Found(
            id: id, thread: thread, uid: message.uid, date: date(message["INTERNALDATE"]?.text ?? ""), flags: flags, labels: labels.map(LabelID.init))
    }

    /// Reads "17-Jul-1996 02:44:25 -0700". Runs for every message, so it's not a formatter.
    static func date(_ text: String) -> UInt32 {
        let parts = text.split { " -:".contains($0) }.map(String.init)
        guard parts.count == 7, let day = Int(parts[0]), let year = Int(parts[2]), let hour = Int(parts[3]), let minute = Int(parts[4]),
            let second = Int(parts[5]), let zone = Int(parts[6].filter(\.isNumber)),
            let month = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"].firstIndex(of: parts[1].lowercased()),
            (1970...2105).contains(year), (1...31).contains(day)
        else { return 0 }
        // Days since 1970, counting years from March, so that the leap day comes last.
        let shifted = month >= 2 ? year : year - 1, monthFromMarch = (month + 10) % 12
        let days = 365 * shifted + shifted / 4 - shifted / 100 + shifted / 400 + (153 * monthFromMarch + 2) / 5 + day - 1 - 719_468
        let offset = (zone / 100 * 60 + zone % 100) * 60 * (text.split(separator: " ").last?.hasPrefix("-") == true ? -1 : 1)
        return UInt32(clamping: days * 86_400 + hour * 3_600 + minute * 60 + second - offset)
    }

    /// Asks the server about these messages now, instead of believing what's known. Leaves out those that
    /// are gone.
    func refresh(_ ids: [UInt64]) async throws -> [UInt64: MessageFlags] {
        let folders = try await currentFolders()
        var missing = Set(ids)
        for (folder, entries) in Dictionary(grouping: entries(ids), by: \.folder) {
            guard let name = folders.name(of: folder) else { continue }
            for chunk in entries.map(\.uid).chunked(1_000) {
                let found = try await access.use { session in
                    try await session.use(name)
                    return try await session.fetch(UIDSet(chunk).text, Self.items)
                }
                for found in found.compactMap({ Self.read($0, folder, folders) }) {
                    index.put(found, in: folder)
                    missing.remove(found.id)
                }
            }
        }
        // They have moved, or are gone.
        if !missing.isEmpty { try await sync() }
        return flags(of: ids)
    }

    /// What another question happened to say about messages. Only where they're known to be.
    func noticed(_ found: [GmailIndex.Found], in folder: GmailIndex.Folder) {
        for found in found where index.entries[found.id].map({ $0.folder == folder && $0.uid == found.uid }) == true { index.put(found, in: folder) }
    }

    /// Where messages are after they have moved, if the server said so.
    func moved(_ uids: [UInt32: UInt32], from old: GmailIndex.Folder, to new: GmailIndex.Folder, _ folders: Folders) {
        guard let label = folders.name(of: new) else { return }
        let known = index.uids(in: old)
        for (before, after) in uids {
            guard let id = known[before], let entry = index.entries[id] else { continue }
            index.put(
                .init(id: id, thread: entry.thread, uid: after, date: entry.date, flags: entry.flags, labels: [LabelID(rawValue: label)]), in: new)
        }
    }

    func deleted(_ uids: [UInt32], from folder: GmailIndex.Folder) {
        uids.forEach { index.remove($0, from: folder) }
        save()
    }

    // MARK: - Sending

    func handover(of draft: String) -> Handover? { restore(); return handovers[draft] }
    func note(_ handover: Handover?, of draft: String) {
        restore()
        handovers[draft] = handover
        // Long done.
        for (id, old) in handovers where old.date < Date(timeIntervalSinceNow: -7 * 86_400) { handovers[id] = nil }
        write([("handovers", handovers)])
    }

    // MARK: - Disk

    /// Next to the cache, but apart from it: the cache is emptied when its position is lost, and that position
    /// is found with this.
    private func restore() {
        guard !isRestored else { return }
        isRestored = true
        guard let file, let key, !isErased else { return }
        store = try? EncryptedStore.open(file, key: key, limit: .max, isDurable: true)
        let decoder = PropertyListDecoder()
        func value<T: Decodable>(_ name: String) -> T? { store?.read(name).flatMap { try? decoder.decode(T.self, from: $0) } }
        handovers = value("handovers") ?? [:]
        if let header: GmailIndex.Header = value("index"), let saved = GmailIndex(header, page: { store?.read("page \($0)") }) { index = saved }
    }

    private func save() {
        guard store != nil, let (header, pages) = index.takeChanges() else { return }
        write([("index", header)], pages.map { ("page \($0)", $1) })
    }

    private func write(_ values: [(String, any Encodable)], _ data: [(name: String, value: Data)] = []) {
        guard let store else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        do {
            // Together, so the header never says more than what's there.
            try store.write(data + values.map { ($0, try encoder.encode($1)) }, pinned: true)
        } catch {
            // Without some of its pages, what's on disk is useless. Better to collect it again than to be wrong.
            try? store.remove(["index"])
        }
    }

    func erase() {
        isErased = true
        syncing?.cancel()
        store = nil
        index = GmailIndex()
        handovers = [:]
        if let file { try? EncryptedStore.delete(file) }
    }
}
