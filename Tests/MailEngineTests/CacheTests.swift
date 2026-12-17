import Foundation
import JMAP
import MailPresentation
import SQLite3
import Testing
import TestSupport

@testable import MailEngine

private let inbox = ListQuery(.label(LabelID(rawValue: "inbox")))
private func id(_ raw: String) -> MessageID { MessageID(rawValue: raw) }

private func first<T: Sendable>(_ stream: AsyncStream<T>, where matches: (T) -> Bool) async throws -> T {
    for await value in stream where matches(value) { return value }
    throw CancellationError()
}

nonisolated(nonsending) private func wait(until condition: () async -> Bool) async throws {
    while await !condition() { try await Task.sleep(for: .milliseconds(2)) }
}

/// A cache file in a folder of its own, deleted afterwards.
private final class TemporaryFile: Sendable {
    let folder: URL
    let key = MailCache.makeKey()
    var file: URL { folder.appending(path: "mail.cache") }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "bunkerli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func cache(limit: Int = MailCache.defaultLimit) -> MailCache { MailCache(file: file, key: key, limit: limit) }
    func store(key: Data? = nil, limit: Int = 1 << 20) throws -> EncryptedStore {
        try EncryptedStore.open(file, key: key ?? self.key, limit: limit)
    }

    func bytes() throws -> Data {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .reduce(into: Data()) { $0 += try Data(contentsOf: $1) }
    }
}

private func account(_ server: FakeJMAPServer, _ cache: MailCache?) throws -> MailAccount {
    let client = try JMAPClient(
        sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
    return MailAccount(backend: JMAPBackend(client: client), cache: cache)
}

/// Opens the inbox and one message, as an earlier run of the app would have, and waits for the disk.
private func useApp(_ server: FakeJMAPServer, _ cache: MailCache, reading message: String) async throws {
    let account = try account(server, cache)
    let list = await account.openList(inbox)
    _ = try await first(list.snapshots) { $0.isLoaded }
    _ = try await account.content(of: id(message))
    try await account.sync()
    #expect(await cache.account() != nil)
    #expect(await cache.list(inbox) != nil)
    await account.closeList(list.id)
}

@Suite(.timeLimit(.minutes(1))) struct DiskCache {
    /// Rows that an older version saved have no format, and their lists are loaded from the server again.
    @Test func forgetsRowsOfOlderVersions() throws {
        let row = MessageRow(
            id: id("m1"), conversationID: ConversationID(rawValue: "c1"), from: [], subject: "", preview: "", receivedAt: .now, hasAttachment: false,
            flags: .init(keywords: [], labels: []))
        let old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(MailCache.SavedRow(row: row, token: SyncToken(rawValue: "1")))) as! [String: Any]
        #expect(old["format"] as? Int == MailCache.SavedRow.currentFormat)
        let older = try JSONSerialization.data(withJSONObject: old.filter { $0.key != "format" })
        #expect(try JSONDecoder().decode(MailCache.SavedRow.self, from: older).format == nil)
    }

    @Test func showsMailFromTheLastRunWhileOffline() async throws {
        let (server, disk) = (FakeJMAPServer(messages: 500), try TemporaryFile())
        try await useApp(server, disk.cache(), reading: "m490")
        server.setOffline(true)
        server.resetCounters()

        let account = try account(server, disk.cache())
        await account.start()
        let list = await account.openList(inbox)
        let snapshot = try await first(list.snapshots) { $0.isLoaded }
        #expect(snapshot.count == 500)
        #expect(snapshot.row(at: 0)?.id == id("m499") && snapshot.row(at: 99)?.id == id("m400"))
        #expect(try await first(account.labels()) { !$0.labels.isEmpty }.id(of: .inbox) != nil)
        #expect(try await account.content(of: id("m490")).text == "Body m490")
        await #expect(throws: (any Error).self) { try await account.content(of: id("m491")) }
        await account.stop()
    }

    @Test func catchesUpOnWhatHappenedSinceTheLastRun() async throws {
        let (server, disk) = (FakeJMAPServer(messages: 60), try TemporaryFile())
        try await useApp(server, disk.cache(), reading: "m58")
        server.setSeen("m57", true, pushing: false)
        server.destroy("m58")
        server.deliver("new")
        server.resetCounters()

        let cache = disk.cache()
        let account = try account(server, cache)
        let list = await account.openList(inbox)
        let snapshot = try await first(list.snapshots) { $0.row(at: 0)?.id == id("new") }
        #expect(snapshot.count == 60)
        #expect(snapshot.row(at: 1)?.id == id("m59") && snapshot.row(at: 2)?.id == id("m57"))
        #expect(snapshot.row(at: 2)?.isUnread == false)
        #expect(server.fetchedRows == 1, "only the new message needs downloading")
        #expect(await cache.content(of: id("m58")) == nil, "deleted mail must not stay on disk")
        #expect(await cache.list(inbox)?.rows.contains { $0.row.id == id("m58") } == false)
    }

    /// A list that wasn't opened for a while has flags from before the last sync.
    @Test func rechecksRowsSavedAtAnEarlierTime() async throws {
        let (server, disk) = (FakeJMAPServer(messages: 10), try TemporaryFile())
        try await useApp(server, disk.cache(), reading: "m9")
        server.setSeen("m5", true, pushing: false)
        let other = try account(server, disk.cache())
        try await other.sync()  // Moves the sync position on without opening the inbox.

        let account = try account(server, disk.cache())
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.row(at: 4)?.isUnread == false }
    }

    @Test func startsAgainWhenTheServerForgotTheHistory() async throws {
        let (server, disk) = (FakeJMAPServer(messages: 10), try TemporaryFile())
        try await useApp(server, disk.cache(), reading: "m3")
        server.destroy("m3")
        server.forgetHistory()
        let cache = disk.cache()
        let account = try account(server, cache)
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.count == 9 && $0.row(at: 6)?.id == id("m2") }
        #expect(await cache.content(of: id("m3")) == nil)
    }

    @Test func searchesLeaveNothingOnDisk() async throws {
        let (server, disk) = (FakeJMAPServer(messages: 10), try TemporaryFile())
        let cache = disk.cache()
        let account = try account(server, cache)
        let query = try #require(ListQuery.search("m3", in: nil))
        let list = await account.openList(query)
        _ = try await first(list.snapshots) { $0.count == 1 }
        try await account.sync()
        #expect(await cache.list(query) == nil)
        #expect(await cache.list(inbox) == nil)
    }

    @Test func signingOutErasesTheFileForGood() async throws {
        let (server, disk) = (FakeJMAPServer(messages: 10), try TemporaryFile())
        let cache = disk.cache()
        try await useApp(server, cache, reading: "m3")
        await cache.erase()
        let late = try account(server, cache)
        _ = try await late.content(of: id("m4"))
        try await late.sync()
        #expect(try FileManager.default.contentsOfDirectory(atPath: disk.folder.path()).isEmpty)
    }

    @Test func theFileRevealsNoMail() async throws {
        let (server, disk) = (FakeJMAPServer(messages: 60), try TemporaryFile())
        let cache = disk.cache()
        try await useApp(server, cache, reading: "m42")
        let bytes = try disk.bytes()
        #expect(bytes.count > 10_000)
        // Nothing shorter than this, because encrypted bytes can contain a few letters by chance.
        for text in ["Subject", "Body m", "example.com", "inbox", "Inbox", "row m42", "content m42", "bplist"] {
            #expect(bytes.range(of: Data(text.utf8)) == nil, "found \(text)")
        }
        #expect(bytes.range(of: disk.key) == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct EncryptedStorage {
    @Test func staysUnderItsLimitAndKeepsWhatIsUsed() throws {
        let disk = try TemporaryFile()
        let limit = 1 << 20
        let store = try disk.store(limit: limit)
        try store.write([("pinned", Data("p".utf8))], pinned: true)
        try store.write([("favorite", Data("f".utf8))])
        for number in 0..<500 {
            try store.write([("\(number)", Data(count: 20_000))])
            #expect(store.read("favorite") != nil)
            #expect(store.size <= limit)
        }
        #expect(store.read("pinned") != nil && store.read("499") != nil && store.read("0") == nil)
        try store.write([("huge", Data(count: limit / 2))])
        #expect(store.read("huge") == nil && store.read("499") != nil, "one value can't push out the rest")
        #expect(try disk.bytes().count < limit * 2 + (5 << 20), "the file itself must stay small too")
    }

    @Test func remembersItsSizeAndOrderAfterReopening() throws {
        let disk = try TemporaryFile()
        var store: EncryptedStore? = try disk.store()
        for name in ["a", "b", "c"] { try store!.write([(name, Data(count: 250_000))]) }
        _ = store!.read("a")
        let size = store!.size
        store = nil
        let reopened = try disk.store()
        #expect(reopened.size == size)
        for name in ["d", "e"] { try reopened.write([(name, Data(count: 250_000))]) }
        #expect(reopened.read("a") != nil && reopened.read("b") == nil)
    }

    @Test func anotherKeyStartsEmpty() throws {
        let disk = try TemporaryFile()
        do { try disk.store().write([("a", Data("x".utf8))]) }
        let other = MailCache.makeKey()
        #expect(try disk.store(key: other).read("a") == nil)
        #expect(try disk.store(key: other).size < 1000)
    }

    @Test(arguments: [Data("not a database at all".utf8), Data(), Data(count: 100_000)])
    func survivesADamagedFile(_ contents: Data) throws {
        let disk = try TemporaryFile()
        try contents.write(to: disk.file)
        let store = try disk.store()
        try store.write([("a", Data("x".utf8))])
        #expect(store.read("a") == Data("x".utf8))
    }

    @Test func rejectsChangedOrSwappedValues() throws {
        let disk = try TemporaryFile()
        do { try disk.store().write([("a", Data("first".utf8)), ("b", Data("other".utf8))]) }
        var database: OpaquePointer?
        #expect(sqlite3_open(disk.file.path(), &database) == SQLITE_OK)
        // Give "a" the value of "b".
        let swap = """
            UPDATE entries SET value = (SELECT value FROM entries WHERE used < 1000 ORDER BY used DESC LIMIT 1)
            WHERE used = (SELECT min(used) FROM entries)
            """
        #expect(sqlite3_exec(database, swap, nil, nil, nil) == SQLITE_OK && sqlite3_changes(database) == 1)
        sqlite3_close(database)
        let store = try disk.store()
        #expect(store.read("a") == nil && store.read("b") == Data("other".utf8))
    }
}

@Suite struct SearchText {
    private typealias F = ListQuery.Filter
    private let label = LabelID(rawValue: "x")

    private func terms(_ text: String) -> [F]? {
        guard let query = ListQuery.search(text, in: nil), case .all(let filters) = query.filter else { return nil }
        return filters
    }

    @Test func readsWhatPeopleType() {
        #expect(terms("hello  world") == [.text("hello"), .text("world")])
        #expect(terms("from:ada subject:\"q4 report\"") == [.from("ada"), .subject("\"q4 report\"")])
        #expect(terms("“two words” is:unread has:attachment IS:Flagged") == [.text("\"two words\""), .unread, .hasAttachment, .flagged])
        #expect(terms("-from:bob -draft") == [.none([.from("bob")]), .none([.text("draft")])])
        #expect(terms("12:30 http://x.y") == [.text("12:30"), .text("http://x.y")])
        #expect(terms("\"unfinished phrase") == [.text("\"unfinished phrase\"")])
        #expect(terms("-") == [.text("-")])
        for empty in ["", "   ", "from:", "\"\"", "\" \""] { #expect(terms(empty) == nil, "\(empty)") }
        #expect(terms(String(repeating: "a ", count: 100_000))?.count == 20)
    }

    @Test func limitsWhereItLooks() {
        #expect(ListQuery.search("a", in: label)?.filter == .all([.label(label), .text("a")]))
        #expect(ListQuery.search("a", in: nil, hiding: [label])?.filter == .all([.none([.label(label)]), .text("a")]))
        func flags(_ labels: LabelID...) -> MessageFlags { MessageFlags(keywords: [], labels: Set(labels)) }
        #expect(ListQuery.search("a", in: label)!.isRuledOut(by: flags()))
        #expect(!ListQuery.search("a", in: label)!.isRuledOut(by: flags(label)))
        #expect(ListQuery.search("a", in: nil, hiding: [label])!.isRuledOut(by: flags(label)))
        #expect(!ListQuery.search("-a", in: nil, hiding: [label])!.isRuledOut(by: flags()))
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct Searching {
    private func session(_ server: FakeJMAPServer) async throws -> SessionModel {
        let session = try makeSession(server, try account(server, nil))
        try await wait { session.list?.snapshot.isLoaded == true && session.accounts[0].sidebar.status == .live }
        return session
    }

    @Test func searchesOnceTypingStopsAndReturnsToTheLabel() async throws {
        let server = FakeJMAPServer(messages: 300)
        let session = try await session(server)
        let inbox = session.list
        server.resetCounters()
        for text in ["m", "m1", "m12", "m123"] { session.searchText = text }
        #expect(session.isSearching && session.list === inbox, "the old list stays until there are results")
        try await wait { session.showsResults }
        #expect(session.list?.snapshot.count == 1 && session.list?.snapshot.row(at: 0)?.id == id("m123"))
        #expect(!session.isSearching)
        #expect(server.calls.filter { $0 == "Email/query" }.count == 1)

        session.select(message: session.list!.snapshot.row(at: 0))
        session.searchText = ""
        #expect(session.list === inbox && !session.showsResults)
        session.stop()
    }

    @Test func aSlowOldSearchCannotReplaceANewerOne() async throws {
        let server = FakeJMAPServer(messages: 50)
        let session = try await session(server)
        server.hold("Email/query")
        session.searchText = "m7"
        try await wait { server.heldCount("Email/query") == 1 }
        session.searchText = "m8"
        try await wait { server.heldCount("Email/query") == 2 }
        server.release("Email/query")
        try await wait { session.showsResults }
        #expect(session.list?.snapshot.row(at: 0)?.id == id("m8"))
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.list?.snapshot.row(at: 0)?.id == id("m8"))
        session.stop()
    }

    @Test func choosingALabelSearchesThere() async throws {
        let session = try await session(FakeJMAPServer(messages: 5)), inbox = session.list
        let place = session.place, work = LabelID(rawValue: "work")
        session.searchText = "m1"
        #expect(session.sidebarPlace == .allMail && session.place == place, "a search starts everywhere")
        try await wait { session.showsResults }
        #expect(session.list?.snapshot.count == 1)
        session.select(.label(.first, work))
        #expect(session.searchText == "m1" && session.sidebarPlace == .label(.first, work))
        try await wait { session.list?.snapshot.count == 0 }
        #expect(session.showsResults && session.list?.queries[.first] == ListQuery.search("m1", in: work))
        await session.arrival()
        #expect(session.showsResults, "the results stay until the search ends")
        session.searchText = ""
        #expect(!session.showsResults && session.list?.queries[.first] == ListQuery(.label(work)) && session.list !== inbox)

        // The next one starts everywhere again, and without another choice it leads back.
        session.searchText = "m2"
        #expect(session.sidebarPlace == .allMail)
        session.searchText = ""
        #expect(session.sidebarPlace == .label(.first, work))
        session.stop()
    }

    /// Everything stays as it is until the new list is there, and then changes at once.
    @Test func switchingNeverShowsAnUnfinishedList() async throws {
        let server = FakeJMAPServer(messages: 5), inbox = MailPlace.label(.first, LabelID(rawValue: "inbox")), work = MailPlace.label(.first, LabelID(rawValue: "work"))
        let session = try await session(server)
        try await wait { session.list?.snapshot.row(at: 0) != nil }
        let row = try #require(session.list?.snapshot.row(at: 0)), old = session.list
        session.select(message: row)
        try await wait { session.reader.page != nil }
        server.setDelay(.milliseconds(60))
        session.select(work)
        #expect(session.place == work && session.listPlace == inbox)
        while session.list === old {
            #expect(session.selectedMessage == row.key && session.reader.page != nil && session.listPlace == inbox)
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(session.list?.snapshot.isLoaded == true && session.listPlace == work)
        #expect(session.selectedMessage == nil && session.reader.page == nil)

        // A server that takes too long isn't waited for.
        server.setDelay(.seconds(5))
        session.select(inbox, patience: .milliseconds(30))
        await session.arrival()
        #expect(session.listPlace == inbox)
        session.stop()
    }

    @Test func offlineSearchSaysSo() async throws {
        let server = FakeJMAPServer(messages: 5)
        let session = try await session(server)
        server.setOffline(true)
        session.searchText = "m1"
        try await wait { session.showsResults }
        #expect(session.list?.snapshot.problem == .offline && session.list?.snapshot.isLoaded == false)
        session.stop()
    }
}
