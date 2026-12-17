import Foundation
import JMAP
import Synchronization
import Testing
import TestSupport

@testable import MailEngine
@testable import MailPresentation

nonisolated(nonsending) private func wait(until condition: () async -> Bool) async throws {
    while await !condition() { try await Task.sleep(for: .milliseconds(2)) }
}
private func label(_ name: String) -> LabelID { LabelID(rawValue: name) }

@Suite struct Edits {
    private let labels = LabelSnapshot(labels: ["inbox", "archive", "trash", "junk", "sent", "work"].map { name in
        MailLabel(id: label(name), parentID: nil, name: name, role: MailLabel.Role(rawValue: name), unread: 0, total: 0, depth: 0)
    }, version: 1)
    private func flags(_ names: String...) -> MessageFlags { MessageFlags(keywords: [], labels: Set(names.map(label))) }

    @Test func junkReplacesAllLabelsAndComesBackToTheInbox() {
        let edit = ListEdit(.action(.junk), for: flags("inbox", "work"), labels: labels)
        let there = flags("inbox", "work").applying(edit.changes(for: flags("inbox", "work"), labels: labels)!)
        #expect(there.labels == [label("junk")] && there.keywords == ["$junk"])
        let back = there.applying(ListEdit(.action(.junk), for: there, labels: labels).changes(for: there, labels: labels)!)
        #expect(back.labels == [label("inbox")] && back.keywords == ["$notjunk"])
    }

    @Test func movingTakesOffOnlyTheLabelOnScreen() {
        func moved(_ from: MessageFlags, to: String, source: String?, supportsLabels: Bool = true) -> MessageFlags? {
            ListEdit(.move(to: label(to)), turnsOn: true).changes(for: from, labels: labels, from: source.map(label), supportsLabels: supportsLabels).map(from.applying)
        }
        #expect(moved(flags("inbox", "archive"), to: "work", source: "inbox")?.labels == [label("archive"), label("work")])
        #expect(moved(flags("inbox", "work"), to: "work", source: "inbox")?.labels == [label("work")])
        #expect(moved(flags("inbox"), to: "work", source: nil)?.labels == [label("inbox"), label("work")])
        #expect(moved(flags("inbox"), to: "work", source: "inbox", supportsLabels: false)?.labels == [label("work")])
        #expect(moved(flags("work"), to: "work", source: "work") == nil)
        #expect(moved(flags("junk"), to: "inbox", source: "junk")?.keywords == ["$notjunk"])
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct SelectingSeveral {
    private func start(_ count: Int) async throws -> (SessionModel, FakeJMAPServer) {
        let server = FakeJMAPServer(messages: count)
        server.addSendingLabels()
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let session = try makeSession(server, MailAccount(backend: JMAPBackend(client: client)))
        try await wait { session.list?.snapshot.row(at: 0) != nil && session.accounts[0].sidebar.labels.id(of: .trash) != nil && session.accounts[0].sidebar.status == .live }
        return (session, server)
    }
    private func rows(_ session: SessionModel, _ indexes: Int...) -> [MessageRow] { indexes.compactMap { session.list?.snapshot.row(at: $0) } }

    @Test func actsOnAllOfThem() async throws {
        let (session, server) = try await start(10)
        let chosen = rows(session, 1, 2, 4), ids = chosen.map(\.id.rawValue), next = rows(session, 5)[0].key
        session.select(chosen)
        #expect(session.selectedMessage == nil && session.reader.messages.isEmpty && session.selection.keys.count == 3 && session.canReply == false)
        // One of them is read, so first they all become read.
        server.setSeen(ids[1], true)
        try await wait { session.selection.rows.contains { !$0.isUnread } }
        #expect(session.edit(selected: .toggleRead)?.turnsOn == true)
        session.perform(.toggleRead)
        try await wait { ids.allSatisfy(server.isSeen) && session.selectedFlags?.keywords.contains("$seen") == true }
        session.perform(.toggleRead)
        try await wait { !ids.contains(where: server.isSeen) }
        #expect(session.selection.keys.count == 3)

        session.toggle(label("work"))
        try await wait { ids.allSatisfy { server.mailboxes(of: $0) == ["inbox", "work"] } && session.selectedFlags?.labels.contains(label("work")) == true }
        server.setMailboxes(ids[0], ["inbox"])
        try await wait { session.selectedFlags?.labels.contains(label("work")) == false }
        session.toggle(label("work"))
        try await wait { server.mailboxes(of: ids[0]) == ["inbox", "work"] }
        #expect(server.mailboxes(of: ids[1]) == ["inbox", "work"], "it had the label already")

        session.perform(.archive)
        #expect(session.selectedMessage == next, "what's below them")
        try await wait { ids.allSatisfy { server.mailboxes(of: $0) == ["work"] } && session.list?.snapshot.count == 7 }
        #expect(session.notice == nil)
        session.stop()
    }

    @Test func rowsFarAwayAreLoadedFirst() async throws {
        let (session, server) = try await start(1_200)
        let first = rows(session, 0)
        #expect(session.list?.snapshot.row(at: 400) == nil)
        // New mail arrives in between, so every place is off by one.
        server.deliver("late")
        session.select(first, loading: [RowSpan(0..<400, first: first[0].key, last: nil)])
        #expect(session.isSelecting && !session.canPerform(.trash) && session.selectedFlags == nil)
        session.perform(.trash)
        #expect(server.mailboxes(of: first[0].id.rawValue) == ["inbox"])
        try await wait { !session.isSelecting }
        #expect(session.selection.keys.count == 400 && session.selection.keys.first == first[0].key && Set(session.selection.keys).count == 400)
        session.perform(.trash)
        try await wait { session.list?.snapshot.count == 801 }
        #expect(server.mailboxes(of: "late") == ["inbox"])
        #expect(server.calls.filter { $0 == "Email/set" }.count <= 5, "four for these, and one because the next message was opened")

        // Without an answer, nothing stays selected, rather than some of it.
        let top = rows(session, 0)
        server.setOffline(true)
        session.select(top, loading: [RowSpan(0..<500, first: top[0].key, last: nil)])
        try await wait { !session.isSelecting }
        #expect(session.selection.keys.isEmpty)
        session.stop()
    }

    @Test func droppingMovesOrAdds() async throws {
        let (session, server) = try await start(6)
        func place(_ name: String) -> MailPlace { .label(.first, label(name)) }
        func drop(_ index: Int, _ name: String, adding: Bool = false) -> String {
            session.dragged = rows(session, index)
            let id = session.dragged[0].id.rawValue
            if let drop = session.drop(on: place(name), adding: adding) { session.accept(drop, on: place(name)) } else { Issue.record("not allowed") }
            return id
        }
        session.dragged = rows(session, 0)
        for name in ["inbox", "sent", "drafts"] { #expect(session.drop(on: place(name), adding: false) == nil, "\(name)") }
        #expect(session.drop(on: .allInboxes, adding: false) == nil && session.drop(on: .label(.new(), label("work")), adding: false) == nil)
        let added = drop(5, "work", adding: true)
        try await wait { server.mailboxes(of: added) == ["inbox", "work"] }
        let moved = drop(0, "work")
        #expect(session.dragged.isEmpty)
        try await wait { server.mailboxes(of: moved) == ["work"] && session.list?.snapshot.count == 5 }
        let trashed = drop(0, "trash", adding: true)
        try await wait { server.mailboxes(of: trashed) == ["trash"] && session.list?.snapshot.count == 4 }
        let junk = drop(0, "junk")
        try await wait { server.mailboxes(of: junk) == ["junk"] && server.keywords(of: junk).contains("$junk") }
        session.stop()
    }

    @Test func mailStaysInItsAccount() async throws {
        let (session, server) = try await start(2)
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let backend = JMAPBackend(client: client), other = AccountID(rawValue: "other"), account = MailAccount(id: other, backend: backend)
        session.add(AccountSession(account: account, outbox: Outbox(backend: backend, account: account, undoPeriod: 0), keys: KeyStore(storage: nil), email: "you@example.com"))
        try await wait { session.accounts.count == 2 && session.accounts[1].sidebar.labels.id(of: .trash) != nil }
        session.dragged = rows(session, 0)
        #expect(session.dragged.count == 1 && session.drop(on: .label(.first, label("work")), adding: false) == .move)
        #expect(session.drop(on: .label(other, label("work")), adding: false) == nil && session.drop(on: .label(other, label("trash")), adding: false) == nil)
        session.stop()
    }

    @Test func junkLeavesWhatTheUserWrote() async throws {
        let (session, server) = try await start(1)
        for (id, mailbox) in [("own", "sent"), ("spam", "inbox")] {
            server.link("own", "spam")
            server.deliver(id)
            server.setMailboxes(id, [mailbox])
        }
        try await wait { session.list?.snapshot.row(at: 0)?.conversation?.count == 2 }
        session.perform(.junk, on: rows(session, 0))
        try await wait { server.mailboxes(of: "spam") == ["junk"] }
        #expect(server.mailboxes(of: "own") == ["sent"])
        session.stop()
    }

    @Test func emptyingDeletesOnlyWhatIsNowhereElse() async throws {
        let (session, server) = try await start(5)
        server.setMailboxes("m0", ["trash"])
        server.setMailboxes("m1", ["trash", "work"])
        session.empty(label("inbox"), in: .first)  // Only the trash and junk can be emptied.
        session.empty(label("trash"), in: .first)
        try await wait { server.mailboxes(of: "m1") == ["work"] }
        let backend = session.accounts[0].account
        try await wait { await (try? backend.row(of: MessageID(rawValue: "m0"))) == .some(nil) }
        var there: [String] = []
        for id in ["m0", "m1", "m2"] { if try await backend.row(of: MessageID(rawValue: id)) != nil { there.append(id) } }
        #expect(there == ["m1", "m2"] && session.notice == nil)
        session.stop()
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct Notifying {
    private final class Screen: MailNotifier {
        var shown: [MailNotification] = [], asked = 0
        func requestPermission() async -> Bool { asked += 1; return false }
        func show(_ notifications: [MailNotification]) { shown += notifications }
    }
    private func row(_ id: String, _ name: String, _ subject: String) -> MessageRow {
        MessageRow(
            id: .init(rawValue: id), conversationID: .init(rawValue: id), from: [MailAddress(name: name, email: "x@example.org")], subject: subject,
            preview: "SECRET", receivedAt: .now, hasAttachment: false, flags: .init(keywords: [], labels: []))
    }

    @Test func showNoMoreThanAllowed() {
        let rows = [row("a", "Ada", "Plans"), row("b", "Bob\u{07}\u{202E}\nBcc: me", "")]
        #expect(MailNotification.make(for: rows, .subject).map { [$0.title, $0.body] } == [["Bob Bcc: me", "No subject"], ["Ada", "Plans"]])
        #expect(MailNotification.make(for: rows, .sender).map(\.body) == ["New message", "New message"])
        #expect(MailNotification.make(for: rows, .off).isEmpty && MailNotification.make(for: [], .subject).isEmpty)
        let many = MailNotification.make(for: (0..<9).map { row("\($0)", "P\($0 / 2)", "S") }, .subject)
        #expect(many.map(\.title) == ["9 new messages"] && many[0].body == "P0, P1, P2 and others" && many[0].message == nil)
    }

    @Test func newMailIsShownOnceAndCanBeOpened() async throws {
        let server = FakeJMAPServer(messages: 5), screen = Screen()
        server.addSendingLabels()
        let settings = try #require(UserDefaults(suiteName: "bunkerli-\(UUID().uuidString)"))
        var environment = AppModel.Environment()
        environment.storage = OneAccount()
        environment.keys = NoStoredKeys()
        environment.directory = nil
        environment.transport = server
        environment.cacheFile = { _ in nil }
        environment.outboxFile = { _ in nil }
        environment.settings = settings
        let app = AppModel(environment: environment)
        app.notifier = screen
        #expect(screen.asked == 0, "not before there's an account")
        await app.start()
        let session = try #require(app.session)
        try await wait { session.list?.snapshot.row(at: 0) != nil && session.accounts[0].sidebar.status == .live && screen.asked > 0 && app.areNotificationsBlocked }
        try await Task.sleep(for: .milliseconds(100))
        #expect(screen.shown.isEmpty, "what was there isn't new")

        func deliver(_ id: String, at time: String) {
            server.deliver(id, Data("From: Ada <ada@example.org>\r\nTo: me@example.com\r\nSubject: \(id)\r\n\r\nHello".utf8), from: "ada@example.org", type: "text/plain", text: "Hello", receivedAt: "2026-12-14T\(time):00Z")
        }
        deliver("alias1", at: "10:00")
        try await wait { screen.shown.count == 1 }
        #expect(screen.shown[0].title == "Ada" && screen.shown[0].body == "alias1")
        // While there's no connection, and something old that comes back to the inbox.
        server.setOffline(true)
        server.dropPushConnections()
        deliver("alias2", at: "10:05")
        deliver("old", at: "08:00")
        server.setOffline(false)
        try await wait { screen.shown.count >= 2 }
        server.destroy("m0")
        try await Task.sleep(for: .milliseconds(100))
        #expect(screen.shown.map(\.body) == ["alias1", "alias2"])

        session.select(.label(.first, label("archive")))
        await session.reveal(try #require(screen.shown[1].message))
        #expect(session.place == .label(.first, label("inbox")) && session.selectedMessage?.id.rawValue == "alias2")
        try await wait { session.canReply }

        app.notificationDetail = .off
        deliver("alias3", at: "10:10")
        try await Task.sleep(for: .milliseconds(150))
        #expect(screen.shown.count == 2)
        #expect(AppModel(environment: environment).notificationDetail == .off, "the choice is kept")
        session.stop()
    }
}

extension Notifying {
    /// iOS can start the app in the background, before the device is unlocked.
    @Test func checksInTheBackground() async throws {
        let server = FakeJMAPServer(messages: 5), screen = Screen(), storage = OneAccount()
        server.addSendingLabels()
        var environment = AppModel.Environment()
        environment.storage = storage
        environment.keys = NoStoredKeys()
        environment.directory = nil
        environment.transport = server
        environment.cacheFile = { _ in nil }
        environment.outboxFile = { _ in nil }
        environment.settings = try #require(UserDefaults(suiteName: "bunkerli-\(UUID().uuidString)"))
        environment.waitsForUnlock = true
        let app = AppModel(environment: environment)
        app.notifier = screen
        storage.isLocked.withLock { $0 = true }
        await app.checkInBackground()
        #expect(app.state == .starting && app.session == nil, "not the first screen")
        storage.isLocked.withLock { $0 = false }
        await app.checkInBackground()
        let session = try #require(app.session)
        await app.enterBackground()
        server.deliver("alias1", Data("From: Ada <ada@example.org>\r\nTo: me@example.com\r\nSubject: Hi\r\n\r\nHello".utf8), from: "ada@example.org", type: "text/plain", text: "Hello", receivedAt: "2026-12-14T10:00:00Z")
        await app.checkInBackground()
        try await wait { screen.shown.count == 1 }
        await app.checkInBackground()
        #expect(screen.shown.map(\.title) == ["Ada"], "reported once")
        session.stop()
    }
}

private final class OneAccount: AccountStorage {
    let isLocked = Mutex(false)
    func load() async throws -> [StoredAccount] {
        if isLocked.withLock({ $0 }) { throw KeychainError(status: errSecInteractionNotAllowed) }
        return [StoredAccount(id: .first, sessionURL: FakeJMAPServer.sessionURL, user: "me@example.com", password: "one", cacheKey: MailCache.makeKey())]
    }
    func save(_ accounts: [StoredAccount]) async throws {}
}
private struct NoStoredKeys: KeyStorage {
    func load() throws -> [StoredKey] { [] }
    func save(_ key: StoredKey) throws {}
    func delete(_ id: String) throws {}
}
