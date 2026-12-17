import Foundation
import JMAP
import Testing
import TestSupport

@testable import MailEngine

private func label(_ name: String) -> LabelID { LabelID(rawValue: name) }
private func list(_ name: String) -> ListQuery { ListQuery(.label(label(name))) }
private func id(_ raw: String) -> MessageID { MessageID(rawValue: raw) }
private let inbox = list("inbox")

private func first<T: Sendable>(_ stream: AsyncStream<T>, where matches: (T) -> Bool) async throws -> T {
    for await value in stream where matches(value) { return value }
    throw CancellationError()
}

nonisolated(nonsending) private func wait(until condition: () async -> Bool) async throws {
    while await !condition() { try await Task.sleep(for: .milliseconds(2)) }
}

/// Five single messages and a conversation: "a1" from someone else, the user's answer "a2" in Sent, and "a3".
private struct Mail {
    let server: FakeJMAPServer
    let account: MailAccount

    init(limits: MailAccount.Limits = .init(), cache: MailCache? = nil) async throws {
        let server = FakeJMAPServer(messages: 5)
        self.server = server
        server.addSendingLabels()
        server.link("a1", "a2", "a3")
        func message(_ id: String, _ from: String, in boxes: Set<String>, seen: Bool = true) {
            server.deliver(id, Data("From: \(from)\r\n\r\nText \(id)".utf8), from: from, type: "text/plain", text: "Text \(id)")
            server.setMailboxes(id, boxes, keywords: seen ? ["$seen"] : [])
        }
        message("a1", "ada@example.org", in: ["inbox"])
        message("a2", "me@example.com", in: ["sent"])
        message("a3", "bob@example.org", in: ["inbox"], seen: false)
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        account = MailAccount(backend: JMAPBackend(client: client), cache: cache, limits: limits)
        await account.setAliases(.init(), main: "me@example.com", identities: [])
    }

    func open(_ query: ListQuery = inbox) async throws -> (AsyncStream<MessageListSnapshot>, MessageListSnapshot) {
        let opened = await account.openList(query)
        try await account.sync()
        return (opened.snapshots, try await first(opened.snapshots) { $0.isLoaded })
    }
}

@Suite(.timeLimit(.minutes(1))) struct Conversations {
    @Test func oneRowStandsForTheWholeConversation() async throws {
        let mail = try await Mail()
        let (_, snapshot) = try await mail.open()
        #expect(snapshot.count == 6 && snapshot.row(at: 1)?.conversation == nil)
        let row = try #require(snapshot.row(at: 0)), conversation = try #require(row.conversation)
        #expect(row.id == id("a3") && conversation.count == 3 && conversation.senders == "ada, me, bob")
        #expect(row.isUnread && !row.isFlagged && row.shownFlags.labels == [label("inbox"), label("sent")])
        // Any of its messages leads to the row.
        #expect(["a1", "a2", "a3"].allSatisfy { snapshot.index(of: MessageKey(account: .first, id: id($0))) == 0 })
    }

    @Test func singleMessagesNeedNoExtraRequests() async throws {
        let server = FakeJMAPServer(messages: 120)
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let account = MailAccount(backend: JMAPBackend(client: client))
        let opened = await account.openList(inbox)
        _ = try await first(opened.snapshots) { $0.row(at: 70) != nil }
        #expect(server.calls.count == 6 && server.fetchedRows == 100, "two pages, one request each")
        server.setSeen("m5", true, pushing: false)
        server.resetCounters()
        try await account.sync()
        #expect(!server.calls.contains("Thread/get"), "reading something doesn't change who belongs together")
    }

    @Test func anAnswerMovesTheConversationUpAndKeepsItsPlace() async throws {
        let mail = try await Mail()
        let (stream, before) = try await mail.open()
        mail.server.deliver("m9")
        try await mail.account.sync()
        #expect(try await first(stream) { $0.count == 7 }.index(of: before.row(at: 0)!.key) == 1)
        mail.server.link("a1", "a2", "a3", "a4")
        mail.server.deliver("a4")
        try await mail.account.sync()
        let after = try await first(stream) { $0.row(at: 0)?.id == id("a4") }
        #expect(after.count == 7 && after.row(at: 0)?.conversation?.count == 4 && after.row(at: 1)?.id == id("m9"))
        #expect(after.index(of: before.row(at: 0)!.key) == 0, "the selection follows")
        mail.server.destroy("a4")
        try await mail.account.sync()
        #expect(try await first(stream) { $0.row(at: 1)?.id == id("a3") }.row(at: 1)?.conversation?.count == 3)
    }

    /// The same message may be answered from another device, without anything new in this list.
    @Test func mailInOtherPlacesCountsToo() async throws {
        let mail = try await Mail()
        let (stream, _) = try await mail.open()
        mail.server.link("a1", "a2", "a3", "a4")
        mail.server.deliver("a4")
        mail.server.setMailboxes("a4", ["sent"], keywords: ["$seen"])
        try await mail.account.sync()
        let row = try await first(stream) { $0.row(at: 0)?.conversation?.count == 4 }.row(at: 0)
        #expect(row?.id == id("a3") && row?.conversation?.senders == "ada, me, bob, a")
    }

    @Test func trashCountsOnlyInTheTrash() async throws {
        let mail = try await Mail()
        mail.server.setMailboxes("a1", ["trash"], keywords: ["$flagged"])
        let (_, snapshot) = try await mail.open()
        #expect(snapshot.row(at: 0)?.conversation?.count == 2 && snapshot.row(at: 0)?.isFlagged == false)
        let (_, trash) = try await mail.open(list("trash"))
        #expect(trash.count == 1 && trash.row(at: 0)?.id == id("a1") && trash.row(at: 0)?.conversation == nil)
    }

    @Test func longConversationsAreLoadedInPart() async throws {
        var limits = MailAccount.Limits()
        (limits.messagesPerRow, limits.messagesPerConversation) = (5, 8)
        let server = FakeJMAPServer(messages: 0)
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let account = MailAccount(backend: JMAPBackend(client: client), limits: limits)
        for number in 0..<300 {
            if number > 0 { server.link("l0", "l\(number)") }
            server.deliver("l\(number)")
        }
        let opened = await account.openList(inbox)
        try await account.sync()
        let row = try #require(try await first(opened.snapshots) { $0.isLoaded }.row(at: 0))
        #expect(row.conversation?.count == 300 && server.fetchedRows <= 12, "only the newest few")
        let reading = await account.openConversation(row, in: inbox)
        let some = try await first(reading.snapshots) { $0.isComplete }
        #expect(some.messages.map(\.id) == (292..<300).map { id("l\($0)") } && some.earlier == 292)
        await account.showEarlier(in: reading.id)
        #expect(try await first(reading.snapshots) { $0.messages.count == 16 }.earlier == 284)
        // Acting on it still reaches all of it.
        try await account.toggle(label("work"), on: row, in: inbox, supportsLabels: true)
        #expect((0..<300).allSatisfy { server.mailboxes(of: "l\($0)") == ["inbox", "work"] })
        await #expect(throws: BackendError.notFound, "this server has no trash") { try await account.perform(.trash, on: row, in: inbox) }
    }

    @Test func conversationsAreThereWithoutAConnection() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "c"), key = MailCache.makeKey()
        let mail = try await Mail(cache: MailCache(file: file, key: key))
        _ = try await mail.open()
        let server = mail.server
        server.setOffline(true)
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let account = MailAccount(backend: JMAPBackend(client: client), cache: MailCache(file: file, key: key))
        await account.setAliases(.init(), main: "me@example.com", identities: [])
        let opened = await account.openList(inbox)
        let row = try #require(try await first(opened.snapshots) { $0.row(at: 0) != nil }.row(at: 0))
        #expect(row.conversation?.count == 3 && row.conversation?.senders == "ada, me, bob")
        let reading = await account.openConversation(row, in: inbox)
        #expect(try await first(reading.snapshots) { $0.isComplete }.messages.map(\.id) == ["a1", "a2", "a3"].map(id))
        // And they're brought up to date afterwards.
        server.setOffline(false)
        server.link("a1", "a4")
        server.deliver("a4")
        // The first try may join one that began without a connection.
        do { try await account.sync() } catch { try await account.sync() }
        #expect(try await first(opened.snapshots) { $0.row(at: 0)?.id == id("a4") }.row(at: 0)?.conversation?.count == 4)
    }

    /// A page that was on its way while an answer arrived may still have the old conversation in it.
    @Test func anAnswerDuringALoadIsNotMissed() async throws {
        let mail = try await Mail()
        let (stream, _) = try await mail.open()
        let sent = await mail.account.openList(list("sent"))
        _ = try await first(sent.snapshots) { $0.isLoaded }
        mail.server.hold("Email/query")
        let late = await mail.account.openList(ListQuery(.label(label("archive"))))
        try await wait { mail.server.heldCount("Email/query") == 1 }
        mail.server.stopHolding("Email/query")
        mail.server.link("a1", "a5")
        mail.server.deliver("a5")
        try await mail.account.sync()
        mail.server.release("Email/query")
        _ = try await first(late.snapshots) { $0.isLoaded }
        #expect(try await first(stream) { $0.row(at: 0)?.id == id("a5") }.row(at: 0)?.conversation?.count == 4)
        #expect(try await first(sent.snapshots) { $0.row(at: 0)?.conversation?.count == 4 }.count == 1)
    }

    @Test func survivesTheServerForgettingItsHistory() async throws {
        let mail = try await Mail()
        let (stream, _) = try await mail.open()
        mail.server.link("a1", "a4")
        mail.server.deliver("a4")
        mail.server.forgetHistory()
        try await mail.account.sync()
        #expect(try await first(stream) { $0.row(at: 0)?.id == id("a4") }.row(at: 0)?.conversation?.count == 4)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ReadingConversations {
    @Test func followsChangesWhileItIsOpen() async throws {
        let mail = try await Mail()
        let (_, snapshot) = try await mail.open()
        let reading = await mail.account.openConversation(snapshot.row(at: 0)!, in: inbox)
        let start = try await first(reading.snapshots) { $0.isComplete }
        #expect(start.messages.map(\.id) == ["a1", "a2", "a3"].map(id) && start.earlier == 0)
        #expect(start.messages.map(\.isUnread) == [false, false, true] && start.messages.allSatisfy { $0.conversation == nil })
        try await mail.account.apply([.markRead(true)], to: [id("a3")])
        _ = try await first(reading.snapshots) { $0.messages.last?.isUnread == false }
        mail.server.link("a1", "a4")
        mail.server.deliver("a4")
        try await mail.account.sync()
        _ = try await first(reading.snapshots) { $0.messages.map(\.id) == ["a1", "a2", "a3", "a4"].map(id) && $0.isComplete }
        mail.server.destroy("a2")
        try await mail.account.sync()
        _ = try await first(reading.snapshots) { $0.messages.map(\.id) == ["a1", "a3", "a4"].map(id) }
        for gone in ["a1", "a3", "a4"] { mail.server.destroy(gone) }
        try await mail.account.sync()
        _ = try await first(reading.snapshots) { $0.messages.isEmpty }
        await mail.account.closeConversation(reading.id)
    }

    @Test func withoutGroupingItIsJustTheMessage() async throws {
        let mail = try await Mail()
        let single = ListQuery(.label(label("inbox")), groupsConversations: false)
        let (_, snapshot) = try await mail.open(single)
        #expect(snapshot.count == 7 && snapshot.row(at: 0)?.conversation == nil)
        let reading = await mail.account.openConversation(snapshot.row(at: 0)!, in: single)
        #expect(try await first(reading.snapshots) { $0.isComplete }.messages.map(\.id) == [id("a3")])
        try await mail.account.perform(.archive, on: snapshot.row(at: 0)!, in: single)
        #expect(mail.server.mailboxes(of: "a3") == ["archive"] && mail.server.mailboxes(of: "a1") == ["inbox"])
        mail.server.destroy("a3")
        try await mail.account.sync()
        _ = try await first(reading.snapshots) { $0.messages.isEmpty }
    }

    @Test func staysOpenWhenItsRowsLeaveTheCache() async throws {
        var limits = MailAccount.Limits()
        limits.cachedRows = 160
        let mail = try await Mail(limits: limits)
        let (_, snapshot) = try await mail.open()
        for (round, query) in [inbox, ListQuery(.label(label("inbox")), groupsConversations: false)].enumerated() {
            let reading = await mail.account.openConversation(snapshot.row(at: 0)!, in: query)
            let count = try await first(reading.snapshots) { $0.isComplete }.messages.count
            for number in 0..<200 { mail.server.deliver("n\(round)-\(number)") }
            try await mail.account.sync()
            // An update comes only if something in it has changed.
            let isOn = round == 0
            try await mail.account.apply([.flag(isOn)], to: [id("a3")])
            #expect(try await first(reading.snapshots) { $0.messages.last?.isFlagged == isOn }.messages.count == count)
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ActingOnConversations {
    @Test func archivingTakesOnlyWhatIsInTheInbox() async throws {
        let mail = try await Mail()
        mail.server.setMailboxes("a1", ["inbox", "work"], keywords: ["$seen"])
        let (stream, snapshot) = try await mail.open()
        mail.server.hold("Email/set")
        async let archiving: Void = mail.account.perform(.archive, on: snapshot.row(at: 0)!, in: inbox)
        #expect(try await first(stream) { $0.count == 5 }.row(at: 0)?.id == id("m4"), "gone at once")
        mail.server.release("Email/set")
        try await archiving
        #expect(mail.server.mailboxes(of: "a1") == ["work"] && mail.server.mailboxes(of: "a2") == ["sent"])
        #expect(mail.server.mailboxes(of: "a3") == ["archive"])
    }

    @Test func aRefusedChangeComesBack() async throws {
        let mail = try await Mail()
        let (stream, snapshot) = try await mail.open()
        mail.server.reject(["a1", "a3"])
        await #expect(throws: PartialFailure.self) { try await mail.account.perform(.archive, on: snapshot.row(at: 0)!, in: inbox) }
        let after = try await first(stream) { $0.count == 6 }
        #expect(after.row(at: 0)?.conversation?.count == 3)
    }

    @Test func trashTakesEverythingButUnsentText() async throws {
        let mail = try await Mail()
        mail.server.link("a1", "a4")
        mail.server.deliver("a4")
        mail.server.setMailboxes("a4", ["drafts"], keywords: ["$draft", "$seen"])
        let (stream, snapshot) = try await mail.open()
        #expect(snapshot.row(at: 0)?.conversation?.count == 4)
        try await mail.account.perform(.trash, on: snapshot.row(at: 0)!, in: inbox)
        #expect(["a1", "a2", "a3"].allSatisfy { mail.server.mailboxes(of: $0) == ["trash"] } && mail.server.mailboxes(of: "a4") == ["drafts"])
        _ = try await first(stream) { $0.count == 5 }
    }

    /// A sync asks for flags, the user changes them meanwhile, and only then does the older answer arrive.
    @Test func anOlderAnswerDoesNotUndoAChange() async throws {
        let mail = try await Mail()
        let (stream, snapshot) = try await mail.open()
        let account = mail.account, a3 = id("a3")
        mail.server.setMailboxes("a3", ["inbox"], keywords: ["$flagged"])
        mail.server.hold("Email/get")
        let syncing = Task { try await account.sync() }
        try await wait { mail.server.heldCount("Email/get") == 1 }
        mail.server.stopHolding("Email/get")
        try await account.apply([.markRead(true)], to: [a3])
        mail.server.hold("Email/query")  // The list after this sync's flags, but before the next one's.
        mail.server.release("Email/get")
        try await wait { mail.server.heldCount("Email/query") == 1 }
        let between = try #require(try await account.row(of: a3))
        #expect(!between.isUnread && between.isFlagged)
        // The server still has the last word.
        mail.server.setMailboxes("a3", ["inbox"], keywords: [])
        mail.server.release("Email/query")
        try await syncing.value
        try await account.sync()
        _ = try await first(stream) { $0.row(at: 0)?.isUnread == true && $0.row(at: 0)?.isFlagged == false }
        #expect(snapshot.count == 6)

        // What's already as the user wants it isn't a problem.
        try await account.perform(ListEdit(.action(.toggleRead), turnsOn: false), on: [try #require(try await account.row(of: a3))], in: inbox)
    }

    @Test func readAndFlagWorkBothWays() async throws {
        let mail = try await Mail()
        mail.server.setMailboxes("a1", ["inbox"])
        let (stream, snapshot) = try await mail.open()
        func unread() -> [String] { ["a1", "a2", "a3"].filter { !mail.server.isSeen($0) } }
        #expect(unread() == ["a1", "a3"])
        try await mail.account.perform(.toggleRead, on: snapshot.row(at: 0)!, in: inbox)
        #expect(unread().isEmpty)
        let read = try await first(stream) { $0.row(at: 0)?.isUnread == false }
        try await mail.account.perform(.toggleRead, on: read.row(at: 0)!, in: inbox)
        #expect(unread() == ["a3"], "only the newest becomes unread")

        func flagged() -> [String] { ["a1", "a2", "a3"].filter { mail.server.keywords(of: $0).contains("$flagged") } }
        mail.server.setMailboxes("a1", ["inbox"], keywords: ["$seen", "$flagged"])
        try await mail.account.sync()
        let marked = try await first(stream) { $0.row(at: 0)?.isFlagged == true }
        try await mail.account.perform(.toggleFlag, on: marked.row(at: 0)!, in: inbox)
        #expect(flagged().isEmpty)
        try await mail.account.perform(ListEdit(.action(.toggleFlag), turnsOn: true), on: [marked.row(at: 0)!], in: inbox)
        #expect(flagged() == ["a3"])
    }

    @Test func labelsGoOnAllOfItAndComeOff() async throws {
        let mail = try await Mail()
        let (_, snapshot) = try await mail.open()
        let row = snapshot.row(at: 0)!, work = label("work")
        try await mail.account.toggle(work, on: row, in: inbox, supportsLabels: true)
        #expect(["a1", "a2", "a3"].allSatisfy { mail.server.mailboxes(of: $0).contains("work") } && mail.server.mailboxes(of: "a2").contains("sent"))
        try await mail.account.perform(ListEdit(.label(work), turnsOn: false), on: [row], in: inbox)
        #expect(["a1", "a2", "a3"].allSatisfy { !mail.server.mailboxes(of: $0).contains("work") })
        // Where labels are folders, the sent copy stays where it is.
        try await mail.account.toggle(work, on: row, in: inbox, supportsLabels: false)
        #expect(mail.server.mailboxes(of: "a1") == ["work"] && mail.server.mailboxes(of: "a2") == ["sent"] && mail.server.mailboxes(of: "a3") == ["work"])
    }

    @Test func allInboxesCombinesConversations() async throws {
        let mail = try await Mail()
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: try await Mail().server)
        let other = MailAccount(id: .new(), backend: JMAPBackend(client: client))
        let combined = CombinedList([.init(account: mail.account, query: inbox), .init(account: other, query: inbox)])
        let stream = await combined.open()
        let snapshot = try await first(stream) { $0.count == 12 && $0.row(at: 11) != nil }
        let rows = (0..<12).compactMap(snapshot.row(at:)).filter { $0.conversation != nil }
        #expect(rows.map { $0.conversation?.count } == [3, 3] && Set(rows.map(\.account)).count == 2)
        #expect(rows.allSatisfy { snapshot.index(of: MessageKey(account: $0.account, id: id("a1"))) == snapshot.index(of: $0.key) })
        await combined.close()
    }
}

extension MailAccount {
    /// What one click on a row does.
    func perform(_ action: MessageAction, on row: MessageRow, in query: ListQuery) async throws {
        try await perform(ListEdit(.action(action), for: row.shownFlags, labels: currentLabels), on: [row], in: query)
    }
    func toggle(_ label: LabelID, on row: MessageRow, in query: ListQuery, supportsLabels: Bool) async throws {
        try await perform(ListEdit(.label(label), for: row.shownFlags, labels: currentLabels), on: [row], in: query, supportsLabels: supportsLabels)
    }
}

extension MessageAction {
    func changes(for flags: MessageFlags, labels: LabelSnapshot) -> [MessageChange]? { ListEdit(.action(self), for: flags, labels: labels).changes(for: flags, labels: labels) }
}

extension MessageFlags {
    func changes(toggling label: LabelID, labels: LabelSnapshot, supportsLabels: Bool) -> [MessageChange]? {
        ListEdit(.label(label), for: self, labels: labels).changes(for: self, labels: labels, supportsLabels: supportsLabels)
    }
}
