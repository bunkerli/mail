import Foundation
import JMAP
import Testing
import TestSupport

@testable import MailEngine
@testable import MailPresentation

nonisolated(nonsending) private func wait(until condition: () async -> Bool) async throws {
    while await !condition() { try await Task.sleep(for: .milliseconds(2)) }
}
private func id(_ raw: String) -> MessageID { MessageID(rawValue: raw) }
private let inbox = ListQuery(.label(LabelID(rawValue: "inbox")))

/// Opening mail whose parts are still on their way.
@MainActor @Suite(.timeLimit(.minutes(1))) struct Reading {
    private func start(_ server: FakeJMAPServer) async throws -> SessionModel {
        server.addSendingLabels()
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let session = try makeSession(server, MailAccount(backend: JMAPBackend(client: client)))
        try await wait { session.list?.snapshot.row(at: 0) != nil && session.accounts[0].sidebar.status == .live }
        return session
    }
    private func row(_ session: SessionModel, _ index: Int) throws -> MessageRow { try #require(session.list?.snapshot.row(at: index)) }

    /// What the list knows is enough to open a message. Nothing may wait for the server first.
    @Test func aMessageOpensBeforeTheServerSaysAnything() async throws {
        let server = FakeJMAPServer(messages: 5), session = try await start(server), reader = session.reader
        server.hold("Email/get")
        for index in 0..<4 {
            let row = try row(session, index), start = ContinuousClock.now
            session.select(message: row)
            try await wait { reader.shown == row.key }
            #expect(ContinuousClock.now - start < .milliseconds(100))
            let message = try #require(reader.page?.messages.first)
            #expect(reader.page?.isAlone == true && message.id == row.key && message.isOpen && message.contents == nil && !session.canReply)
        }
        let page = try #require(reader.page)
        server.release("Email/get")
        try await wait { session.canReply }
        let message = page.messages[0], contents = try #require(message.contents)
        #expect(reader.page === page && contents.key == page.shown, "the text goes where it was missing")
        #expect(contents.from == message.row.fromLine && contents.to == message.row.toLine && contents.subject == message.row.subject, "nothing above it changes")
        session.stop()
    }

    /// Nobody has to click anything once the connection is back.
    @Test func aMessageLoadsByItselfOnceTheServerIsBack() async throws {
        let server = FakeJMAPServer(messages: 5), session = try await start(server), reader = session.reader
        server.setOffline(true)
        let row = try row(session, 2)
        session.select(message: row)
        try await wait { reader.newest?.isHeldUp == true }
        let page = try #require(reader.page)
        #expect(page.shown == row.key && reader.newest?.contents == nil)
        server.setOffline(false)
        try await wait { session.canReply }
        #expect(reader.page === page && reader.newest?.isHeldUp == false)
        session.stop()
    }

    /// New mail is in, but nobody has said yet what belongs to it.
    @Test func opensBeforeItsConversationIsKnown() async throws {
        let server = FakeJMAPServer(messages: 5), session = try await start(server), reader = session.reader
        let first = try row(session, 0)
        server.hold("Thread/get")
        server.link(first.id.rawValue, "m9")
        server.deliver("m9")
        try await wait { server.heldCount("Thread/get") > 0 }
        session.select(message: first)
        try await wait { session.canReply }
        let page = try #require(reader.page)
        #expect(page.messages.map(\.id) == [first.key] && page.isAlone)
        server.release("Thread/get")
        try await wait { page.messages.count == 2 }
        #expect(reader.page === page && page.messages[1].id == first.key && page.messages[1].isOpen && !page.messages[0].isOpen)
        #expect(page.arrived.count == 1 && page.isAlone && session.canReply, "what's being read stays where it is")
        session.stop()
    }

    @Test func aSlowMessageDoesNotCloseTheNextOne() async throws {
        let server = FakeJMAPServer(messages: 5), session = try await start(server), reader = session.reader
        server.hold("Email/get")
        session.select(message: try row(session, 0))
        try await wait { server.heldCount("Email/get") == 1 }
        server.stopHolding("Email/get")
        let next = try row(session, 1)
        session.select(message: next)
        try await wait { reader.shown == next.key && session.canReply }
        server.release("Email/get")
        try await Task.sleep(for: .milliseconds(50))
        #expect(reader.shown == next.key)
        session.stop()
    }

    @Test func aMessageThatVanishedDoesNotHoldUpTheRest() async throws {
        let server = FakeJMAPServer(messages: 3)
        server.link("m2", "m1")
        server.lose(["m1"])
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let account = MailAccount(backend: JMAPBackend(client: client))
        let row = try #require(try await account.row(of: id("m2")))
        let reading = await account.openConversation(row, in: inbox)
        try await Task.sleep(for: .milliseconds(200))
        var latest = reading.snapshots.makeAsyncIterator()
        let snapshot = await latest.next()
        #expect(snapshot?.isComplete == true && snapshot?.messages.map(\.id) == [id("m2")])
    }

    /// An answer from before new mail came in must not replace one from after.
    @Test func mailComingInDoesNotLeaveAConversationUnfinished() async throws {
        let server = FakeJMAPServer(messages: 3)
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let account = MailAccount(backend: JMAPBackend(client: client))
        let row = try #require(try await account.row(of: id("m2")))
        server.hold("Thread/get")
        let reading = await account.openConversation(row, in: inbox)
        try await wait { server.heldCount("Thread/get") == 1 }
        server.stopHolding("Thread/get")
        server.link("m2", "m9")
        server.deliver("m9")
        try await account.sync()
        server.release("Thread/get")
        try await Task.sleep(for: .milliseconds(100))
        var latest = reading.snapshots.makeAsyncIterator()
        let snapshot = await latest.next()
        #expect(snapshot?.isComplete == true && snapshot?.messages.map(\.id) == [id("m2"), id("m9")])
    }
}
