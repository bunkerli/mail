import Foundation
import JMAP
import MailPresentation
import Testing
import TestSupport

@testable import MailEngine

/// One signed-in device. A second one with the same file is the same device after a restart.
private final class Device: Sendable {
    let server: FakeJMAPServer
    let account: MailAccount
    let outbox: Outbox

    init(_ server: FakeJMAPServer, file: URL? = nil, key: Data? = nil, undoPeriod: TimeInterval = 0) throws {
        self.server = server
        let client = try JMAPClient(
            sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let backend = JMAPBackend(client: client)
        account = MailAccount(backend: backend)
        outbox = Outbox(backend: backend, account: account, file: file, key: key, deliveryChecks: [.milliseconds(5)], undoPeriod: undoPeriod)
    }

    func start() async throws {
        await outbox.start()
        await account.start()
        _ = try await identities()
    }
    func stop() async {
        await outbox.stop()
        await account.stop()
    }
    func identities() async throws -> [MailIdentity] {
        for await list in await outbox.identities() where !list.isEmpty { return list }
        throw CancellationError()
    }
    func waitForOutbox(_ matches: (OutboxSnapshot) -> Bool) async throws -> OutboxSnapshot {
        for await snapshot in await outbox.snapshots() where matches(snapshot) { return snapshot }
        throw CancellationError()
    }
    func problem(_ id: UUID) async -> DraftStatus.Problem? {
        var status = await outbox.status(of: id).makeAsyncIterator()
        return await status.next()?.problem
    }
    /// Writes a message as a user would.
    func write(to: String = "ada@example.org", subject: String = "Hello", text: String = "Hi Ada") async -> UUID {
        let draft = await outbox.compose()
        await outbox.apply(.to(to), to: draft.id)
        await outbox.apply(.subject(subject), to: draft.id)
        await outbox.apply(.text(at: 0, length: 0, with: text), to: draft.id)
        return draft.id
    }
    /// Opens a message as the window does.
    func open(_ id: String) async throws -> ReadableMessage {
        ReadableMessage(try await account.content(of: MessageID(rawValue: id)))
    }
}

@MainActor func makeSession(_ server: FakeJMAPServer, _ account: MailAccount) throws -> SessionModel {
    let client = try JMAPClient(
        sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
    return makeSession(account, Outbox(backend: JMAPBackend(client: client), account: account, undoPeriod: 0))
}

@MainActor func makeSession(_ account: MailAccount, _ outbox: Outbox, keys: KeyStore = KeyStore(storage: nil)) -> SessionModel {
    let session = SessionModel(keys: keys)
    session.add(AccountSession(account: account, outbox: outbox, keys: keys, email: "me@example.com"))
    return session
}

/// Most tests have only one account.
extension MessageListSnapshot {
    func index(of id: MessageID) -> Int? { index(of: MessageKey(account: .first, id: id)) }
}

private func makeServer() -> FakeJMAPServer {
    let server = FakeJMAPServer(messages: 3)
    server.addSendingLabels()
    return server
}

private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

nonisolated(nonsending) private func wait(until condition: () async -> Bool) async throws {
    while await !condition() { try await Task.sleep(for: .milliseconds(2)) }
}

@Suite(.timeLimit(.minutes(1))) struct Sending {
    @Test func messageGoesOutOnceAndMovesToSent() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        let id = await device.write()
        #expect(await device.outbox.send(id))
        try await wait { server.messages(in: "sent").count == 1 }
        let sent = server.sent
        #expect(sent.count == 1 && sent[0].identity == "i1")
        let raw = text(sent[0].raw)
        #expect(raw.contains("From: Tess Ter <me@example.com>\r\nTo: ada@example.org\r\nSubject: Hello\r\n") && raw.hasSuffix("\r\n\r\nHi Ada\r\n"))
        #expect(server.messages(in: "drafts").isEmpty)
        #expect(server.keywords(of: server.messages(in: "sent")[0].id) == ["$seen"])
        _ = try await device.waitForOutbox { $0.total == 0 }
        #expect(await device.outbox.unsentCount() == 0)
        await device.stop()
    }

    @Test func missingOrWrongRecipientsStopIt() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        let id = await device.write(to: " ")
        #expect(await !device.outbox.send(id))
        #expect(await device.problem(id) == .noRecipients)
        await device.outbox.apply(.to("ada@example.org, bo"), to: id)
        #expect(await device.problem(id) == nil, "typing clears the message")
        #expect(await !device.outbox.send(id))
        #expect(await device.problem(id) == .invalidRecipients(["bo"]))
        #expect(server.sent.isEmpty && !server.calls.contains("upload"))
        await device.stop()
    }

    /// The worst time to lose the connection is after the server sent the message.
    @Test(arguments: ["Email/import", "EmailSubmission/set", "EmailSubmission/get"])
    func lostAnswerDoesNotSendItTwice(_ method: String) async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.loseAnswer(to: method)
        let id = await device.write()
        #expect(await device.outbox.send(id))
        if method != "EmailSubmission/get" { _ = try await device.waitForOutbox { $0.items.first?.state == .waiting } }
        try await wait { await device.outbox.unsentCount() == 0 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(server.sent.count == 1 && server.messages(in: "sent").count == 1 && server.messages(in: "drafts").isEmpty)
        await device.stop()
    }

    @Test func waitsForTheConnection() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.setOffline(true)
        let id = await device.write()
        #expect(await device.outbox.send(id))
        _ = try await device.waitForOutbox { $0.items.first?.state == .waiting }
        #expect(await device.outbox.unsentCount() == 1)
        server.setOffline(false)
        server.dropPushConnections()
        try await wait { server.sent.count == 1 }
        await device.stop()
    }

    @Test func refusedMessageComesBackAndCanBeFixed() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.refuseSending("forbiddenFrom")
        let id = await device.write()
        #expect(await device.outbox.send(id))
        _ = try await device.waitForOutbox { $0.items.first?.state == .failed("forbiddenFrom", wasSending: true) }
        #expect(server.messages(in: "drafts").isEmpty, "no second copy to send by mistake")

        server.refuseSending(nil)
        let draft = try #require(await device.outbox.reopen(id))
        #expect(draft.text == "Hi Ada" && draft.to == "ada@example.org")
        await device.outbox.apply(.from(try await device.identities()[1]), to: id)
        #expect(await device.outbox.send(id))
        try await wait { server.sent.count == 1 }
        #expect(server.sent[0].identity == "i2" && text(server.sent[0].raw).contains("From: sales@example.com\r\n"))
        await device.stop()
    }

    /// "Try Again" on a draft that couldn't be saved must never send it.
    @Test func retryingAFailedDraftOnlySavesIt() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.refuseImports("overQuota")
        let id = await device.write()
        await device.outbox.close(id)
        _ = try await device.waitForOutbox { $0.items.first?.state == .failed("overQuota", wasSending: false) }
        server.refuseImports(nil)
        await device.outbox.retry(id)
        try await wait { server.messages(in: "drafts").count == 1 }
        _ = try await device.waitForOutbox { $0.total == 0 }
        #expect(server.sent.isEmpty)
        await device.stop()
    }

    /// The outbox is used while an upload is waiting for its answer. Neither may undo the other.
    @Test func writingDuringAnUploadLosesNothing() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.hold("Email/import")
        #expect(await device.outbox.send(await device.write(subject: "First")))
        try await wait { server.heldCount("Email/import") == 1 }
        var others: [UUID] = []
        for number in 0..<20 { others.append(await device.write(subject: "Other \(number)", text: "Text \(number)")) }
        server.release("Email/import")
        try await wait { server.sent.count == 1 }
        for (number, id) in others.enumerated() {
            #expect(await device.outbox.send(id))
            try await wait { server.sent.count == number + 2 }
            #expect(text(server.sent[number + 1].raw).contains("Subject: Other \(number)\r\n"))
        }
        #expect(server.sent.count == 21 && text(server.sent[0].raw).contains("Subject: First\r\n"))
        await device.stop()
    }

    @Test func oneStuckMessageDoesNotHoldUpOthers() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.refuseSending("forbiddenToSend")
        _ = await device.outbox.send(await device.write(subject: "First"))
        _ = try await device.waitForOutbox { $0.items.first?.needsAttention == true }
        server.refuseSending(nil)
        _ = await device.outbox.send(await device.write(subject: "Second"))
        try await wait { server.sent.count == 1 }
        #expect(text(server.sent[0].raw).contains("Subject: Second"))
        await device.stop()
    }

    @Test func saysWhoDidNotAcceptIt() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.refuseDelivery(to: ["nobody@example.org"])
        let id = await device.write(to: "ada@example.org, nobody@example.org")
        #expect(await device.outbox.send(id))
        _ = try await device.waitForOutbox { $0.items.first?.state == .undelivered(["nobody@example.org"]) }
        #expect(await device.outbox.unsentCount() == 0)
        #expect(await device.outbox.reopen(id) == nil, "it was already sent")
        await device.outbox.dismiss(id)
        _ = try await device.waitForOutbox { $0.total == 0 }
        await device.stop()
    }

    @Test func replyMarksTheOriginal() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        let draft = await device.outbox.compose(.reply, try await device.open("m1"))
        #expect(draft.to == "a@example.com" && draft.subject == "Re: Subject m1" && draft.text.hasSuffix("> Body m1"))
        #expect(await device.outbox.send(draft.id))
        try await wait { server.keywords(of: "m1").contains("$answered") }
        #expect(!server.keywords(of: "m0").contains("$answered"))
        await device.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct UndoingSend {
    private func isHeld(_ snapshot: OutboxSnapshot) -> Bool { if case .held = snapshot.items.first?.state { true } else { false } }

    @Test func nothingLeavesUntilTheTimeIsUp() async throws {
        let server = makeServer(), device = try Device(server, undoPeriod: 0.6)
        try await device.start()
        let id = await device.write(), start = ContinuousClock.now
        #expect(await device.outbox.send(id))
        _ = try await device.waitForOutbox(isHeld)
        #expect(!server.calls.contains("upload") && server.sent.isEmpty)
        _ = try await device.waitForOutbox { $0.total == 0 }
        #expect(server.sent.count == 1 && ContinuousClock.now - start >= .milliseconds(600))
        #expect(await device.outbox.reopen(id) == nil, "too late")
        await device.stop()
    }

    @Test func takenBackItNeverGoes() async throws {
        let server = makeServer(), device = try Device(server, undoPeriod: 0.3)
        try await device.start()
        let id = await device.write(text: "Not yet")
        #expect(await device.outbox.send(id))
        #expect(await device.outbox.reopen(id)?.text.contains("Not yet") == true)
        try await Task.sleep(for: .milliseconds(600))
        #expect(server.sent.isEmpty && !server.calls.contains("upload"))
        // It can be sent again, or kept as a draft.
        #expect(await device.outbox.send(id))
        _ = try await device.waitForOutbox(isHeld)
        _ = await device.outbox.reopen(id)
        await device.outbox.close(id)
        _ = try await device.waitForOutbox { $0.total == 0 }
        #expect(server.sent.isEmpty && server.messages(in: "drafts").count == 1)
        await device.stop()
    }

    @Test func sendsAtOnceWhenTheAppQuits() async throws {
        let server = makeServer(), device = try Device(server, undoPeriod: 60)
        try await device.start()
        for subject in ["One", "Two"] { #expect(await device.outbox.send(await device.write(subject: subject))) }
        await device.outbox.sendWaiting(for: .seconds(20))
        #expect(server.sent.count == 2)
        // Without a connection, quitting doesn't take forever, and the message stays.
        #expect(await device.outbox.send(await device.write(subject: "Three")))
        server.setOffline(true)
        await device.outbox.sendWaiting(for: .milliseconds(300))
        #expect(server.sent.count == 2)
        #expect(await device.outbox.unsentCount() == 1)
        await device.stop()
    }

    /// The trouble with one message mustn't make the next one wait longer than it has to.
    @Test func aHeldMessageDoesNotWaitForAnother() async throws {
        let server = makeServer(), device = try Device(server, undoPeriod: 0.5)
        try await device.start()
        server.loseAnswer(to: "Email/import")
        #expect(await device.outbox.send(await device.write(subject: "Stuck")))
        _ = try await device.waitForOutbox { $0.items.first?.state == .waiting }
        // It's tried again when the next one is sent, and then it waits for four seconds.
        server.loseAnswer(to: "EmailSubmission/set")
        let start = ContinuousClock.now
        #expect(await device.outbox.send(await device.write(subject: "Next")))
        _ = try await device.waitForOutbox { !$0.items.contains { $0.subject == "Next" } }
        #expect(ContinuousClock.now - start < .seconds(3))
        await device.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct Drafts {
    private func original(_ id: String = "o1@example.com") -> Data {
        Data("Message-ID: <\(id)>\r\nTo: ada@example.org\r\nSubject: Plan\r\n\r\nOld text".utf8)
    }

    @Test func closingKeepsWhatWasWritten() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        let id = await device.write()
        await device.outbox.close(id)
        try await wait { server.messages(in: "drafts").count == 1 }
        #expect(server.keywords(of: server.messages(in: "drafts")[0].id) == ["$draft", "$seen"])
        #expect(text(server.messages(in: "drafts")[0].raw).contains("Hi Ada") && server.sent.isEmpty)
        _ = try await device.waitForOutbox { $0.total == 0 }
        await device.stop()
    }

    @Test func untouchedMessagesLeaveNothingBehind() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.addDraft("draft1", original(), text: "Old text")
        for draft in [
            await device.outbox.compose(), await device.outbox.compose(.reply, try await device.open("m1")),
            try #require(await device.outbox.edit(try await device.open("draft1"))),
        ] { await device.outbox.close(draft.id) }
        #expect(await device.outbox.unsentCount() == 0)
        #expect(!server.calls.contains("upload") && server.messages(in: "drafts").map(\.id) == ["draft1"])
        await device.stop()
    }

    @Test func editingReplacesTheOldVersion() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.addDraft("draft1", original(), text: "Old text")
        let draft = try #require(await device.outbox.edit(try await device.open("draft1")))
        #expect(draft.to == "ada@example.org" && draft.subject == "Plan" && draft.text == "Old text")
        #expect(await device.outbox.edit(try await device.open("draft1"))?.id == draft.id, "opening it again shows the same one")
        await device.outbox.apply(.text(at: 0, length: 3, with: "New"), to: draft.id)
        await device.outbox.close(draft.id)
        try await wait { server.messages(in: "drafts").map(\.id) != ["draft1"] && server.messages(in: "drafts").count == 1 }
        #expect(text(server.messages(in: "drafts")[0].raw).contains("New text"))

        let next = try #require(await device.outbox.edit(try await device.open(server.messages(in: "drafts")[0].id)))
        #expect(await device.outbox.send(next.id))
        try await wait { server.messages(in: "drafts").isEmpty && server.messages(in: "sent").count == 1 }
        await device.stop()
    }

    @Test func failedSaveKeepsTheOldVersion() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.addDraft("draft1", original(), text: "Old text")
        let draft = try #require(await device.outbox.edit(try await device.open("draft1")))
        await device.outbox.apply(.subject("New"), to: draft.id)
        server.refuseImports("tooLarge")
        await device.outbox.close(draft.id)
        _ = try await device.waitForOutbox { $0.items.first?.needsAttention == true }
        #expect(server.messages(in: "drafts").map(\.id) == ["draft1"])
        await device.stop()
    }

    @Test func draftWithMissingFilesIsNotReplaced() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.addDraft("draft1", original(), text: "Old text")
        server.loseAnswer(to: "download")
        let draft = try #require(await device.outbox.edit(ReadableMessage(MessageContent(
            id: .init(rawValue: "draft1"), from: [], to: [], cc: [], replyTo: [], subject: "Plan", sentAt: nil, text: "Old text", html: nil,
            isTruncated: false, attachments: [.init(id: .init(rawValue: "f"), name: "a.pdf", type: "application/pdf", size: 1, contentID: nil)],
            protection: .none, raw: nil))))
        for await status in await device.outbox.status(of: draft.id) where status.problem == .missingFiles { break }
        await device.outbox.apply(.subject("New"), to: draft.id)
        await device.outbox.close(draft.id)
        _ = try await device.waitForOutbox { $0.total == 0 }
        try await wait { server.messages(in: "drafts").count == 2 }
        #expect(server.messages(in: "drafts").map(\.id).contains("draft1"), "only this version has the file")
        await device.stop()
    }

    @Test func discardedDraftGoesToTheTrash() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        server.addDraft("draft1", original(), text: "Old text")
        let draft = try #require(await device.outbox.edit(try await device.open("draft1")))
        await device.outbox.discard(draft.id)
        try await wait { server.mailboxes(of: "draft1") == ["trash"] }
        #expect(await device.outbox.unsentCount() == 0)
        await device.stop()
    }

    /// Saving would lose what's missing here.
    @Test func partlyLoadedAndLockedDraftsStayUntouched() async throws {
        let device = try Device(makeServer())
        func message(isTruncated: Bool, _ security: MessageSecurity) -> ReadableMessage {
            ReadableMessage(MessageContent(
                id: .init(rawValue: "d"), from: [], to: [], cc: [], replyTo: [], subject: "", sentAt: nil, text: "x", html: nil,
                isTruncated: isTruncated, attachments: [], protection: .none, raw: nil), security: security)
        }
        #expect(await device.outbox.edit(message(isTruncated: true, .init())) == nil)
        #expect(await device.outbox.edit(message(isTruncated: false, .init(encryption: .openPGP, problem: .noKey))) == nil)
        #expect(await device.outbox.edit(message(isTruncated: false, .init())) != nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct Attachments {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bunkerli-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func filesAreCopiedRightAway() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Notes.txt")
        try Data("first".utf8).write(to: file)
        let id = await device.write()
        await device.outbox.attach([file, folder, folder.appending(path: "gone.txt")], to: id)
        #expect(await device.problem(id) == .unreadableFile("gone.txt"))
        try Data("second".utf8).write(to: file)
        #expect(await device.outbox.send(id))
        try await wait { server.sent.count == 1 }
        let parts = MIMEContents(MIMEPart(server.sent[0].raw), limit: 1 << 20).attachments
        #expect(parts.map(\.fileName) == ["Notes.txt"] && parts[0].type.value == "text/plain" && parts[0].decoded == Data("first".utf8))
        await device.stop()
    }

    @Test func forwardingTakesFilesAlong() async throws {
        let server = makeServer(), device = try Device(server)
        try await device.start()
        let content = MessageContent(
            id: .init(rawValue: "m1"), from: [], to: [], cc: [], replyTo: [], subject: "S", sentAt: nil, text: "T", html: nil, isTruncated: false,
            attachments: [.init(id: .init(rawValue: "file1"), name: "a.pdf", type: "application/pdf", size: 10, contentID: nil)], protection: .none, raw: nil)
        let draft = await device.outbox.compose(.forward, ReadableMessage(content))
        for await status in await device.outbox.status(of: draft.id) where !status.isAddingFiles && !status.attachments.isEmpty { break }
        await device.outbox.apply(.to("ada@example.org"), to: draft.id)
        #expect(await device.outbox.send(draft.id))
        try await wait { server.sent.count == 1 }
        #expect(MIMEContents(MIMEPart(server.sent[0].raw), limit: 1 << 20).attachments.map(\.fileName) == ["a.pdf"])

        let secret = ReadableMessage(content, security: .init(encryption: .openPGP))
        let empty = await device.outbox.compose(.forward, secret)
        var status = await device.outbox.status(of: empty.id).makeAsyncIterator()
        #expect(await status.next()?.isAddingFiles == false)
        await device.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct UnsentMailOnDisk {
    private let file = FileManager.default.temporaryDirectory.appending(path: "bunkerli-test-\(UUID().uuidString).outbox")
    private let key = MailCache.makeKey()

    private func cleanUp() { try? EncryptedStore.delete(file) }
    private func bytes() -> Data {
        ["", "-wal"].reduce(into: Data()) { $0 += (try? Data(contentsOf: URL(filePath: file.path() + $1))) ?? Data() }
    }

    @Test func survivesARestartAndStaysUnreadable() async throws {
        defer { cleanUp() }
        let server = makeServer(), first = try Device(server, file: file, key: key)
        try await first.start()
        let folder = FileManager.default.temporaryDirectory.appending(path: "bunkerli-test-\(UUID().uuidString).txt")
        try Data("attached words".utf8).write(to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        server.setOffline(true)
        let id = await first.write(subject: "Secret subject", text: "Secret words")
        await first.outbox.attach([folder], to: id)
        #expect(await first.outbox.send(id))
        // This one is still open when the app quits.
        _ = await first.write(subject: "Half done", text: "Unfinished")
        await first.outbox.flush()
        await first.stop()
        let saved = bytes()
        #expect(!saved.isEmpty)
        for secret in ["Secret", "words", "Unfinished", "ada@example", "me@example.com", folder.lastPathComponent] {
            #expect(saved.range(of: Data(secret.utf8)) == nil)
        }

        server.setOffline(false)
        let second = try Device(server, file: file, key: key)
        #expect(await second.outbox.unsentCount() == 2)
        try await second.start()
        try await wait { server.sent.count == 1 && server.messages(in: "drafts").count == 1 }
        #expect(text(server.sent[0].raw).contains("Secret words") && text(server.sent[0].raw).contains(Data("attached words".utf8).base64EncodedString()))
        #expect(text(server.messages(in: "drafts")[0].raw).contains("Unfinished"))
        _ = try await second.waitForOutbox { $0.total == 0 }
        await second.stop()
    }

    /// The app stops right after the server accepted the message, before it heard about that.
    @Test func restartDoesNotSendItAgain() async throws {
        defer { cleanUp() }
        let server = makeServer(), first = try Device(server, file: file, key: key)
        try await first.start()
        server.hold("EmailSubmission/set")
        let id = await first.write()
        #expect(await first.outbox.send(id))
        try await wait { server.heldCount("EmailSubmission/set") == 1 }
        await first.stop()
        server.stopHolding("EmailSubmission/set")

        let second = try Device(server, file: file, key: key)
        #expect(await second.outbox.unsentCount() == 1)
        try await second.start()
        _ = try await second.waitForOutbox { $0.total == 0 }
        try await wait { await second.outbox.unsentCount() == 0 }
        #expect(server.sent.count == 1)
        server.release("EmailSubmission/set")
        await second.stop()
    }

    @Test func signingOutLeavesNothing() async throws {
        defer { cleanUp() }
        let server = makeServer(), device = try Device(server, file: file, key: key)
        try await device.start()
        let id = await device.write()
        await device.outbox.flush()
        #expect(FileManager.default.fileExists(atPath: file.path()))
        await device.outbox.erase()
        #expect(!FileManager.default.fileExists(atPath: file.path()))
        await device.outbox.apply(.subject("Late"), to: id)
        await device.outbox.flush()
        #expect(!FileManager.default.fileExists(atPath: file.path()))
        await device.stop()
    }

    @Test func unreadableFileIsOnlyReplacedWhenItsContentsAreLost() throws {
        defer { cleanUp() }
        _ = try EncryptedStore.open(file, key: key, limit: .max, isDurable: true)
        #expect(throws: Never.self) { try EncryptedStore.open(file, key: MailCache.makeKey(), limit: .max, isDurable: true) }
        cleanUp()
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(throws: EncryptedStore.Failure.self) { try EncryptedStore.open(file, key: key, limit: .max, isDurable: true) }
        #expect(FileManager.default.fileExists(atPath: file.path()))
        try FileManager.default.removeItem(at: file)
    }
}

@Suite struct ChoosingLabels {
    private func label(_ id: String, _ role: MailLabel.Role? = nil) -> MailLabel {
        MailLabel(id: .init(rawValue: id), parentID: nil, name: id.capitalized, role: role, unread: 0, total: 0, depth: 0)
    }
    private var all: LabelSnapshot {
        LabelSnapshot(labels: [label("inbox", .inbox), label("archive", .archive), label("trash", .trash), label("work"), label("travel")], version: 1)
    }
    private func id(_ raw: String) -> LabelID { .init(rawValue: raw) }

    @Test func messageAlwaysKeepsALabel() {
        let one = MessageFlags(keywords: [], labels: [id("work")]), two = MessageFlags(keywords: [], labels: [id("work"), id("inbox")])
        #expect(one.changes(toggling: id("travel"), labels: all, supportsLabels: true) == [.addLabel(id("travel"))])
        #expect(one.changes(toggling: id("travel"), labels: all, supportsLabels: false) == [.addLabel(id("travel")), .removeLabel(id("work"))])
        #expect(two.changes(toggling: id("work"), labels: all, supportsLabels: true) == [.removeLabel(id("work"))])
        #expect(one.changes(toggling: id("work"), labels: all, supportsLabels: true) == [.addLabel(id("archive")), .removeLabel(id("work"))])
        let archived = MessageFlags(keywords: [], labels: [id("archive")])
        #expect(archived.changes(toggling: id("archive"), labels: all, supportsLabels: true) == nil)
    }

    @Test func filtersAndOffersNewNames() async {
        let every = await LabelChoices.make(from: all, matching: "", version: 1)
        #expect(every.labels.labels.map(\.name) == ["Inbox", "Archive", "Work", "Travel"] && every.newName == nil)
        let some = await LabelChoices.make(from: all, matching: " tra ", version: 2)
        #expect(some.labels.labels.map(\.name) == ["Travel"] && some.newName == "tra" && some.labels.version == 2)
        #expect(await LabelChoices.make(from: all, matching: "TRASH", version: 1).newName == nil)
    }
}
