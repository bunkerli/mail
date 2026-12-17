import Foundation
import JMAP
@testable import MailPresentation
import Testing
import TestSupport

@testable import MailEngine

private let inbox = ListQuery(.label(LabelID(rawValue: "inbox")))
private func id(_ raw: String) -> MessageID { MessageID(rawValue: raw) }

private func account(_ server: FakeJMAPServer, _ limits: MailAccount.Limits = .init()) throws -> MailAccount {
    let client = try JMAPClient(
        sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
    return MailAccount(backend: JMAPBackend(client: client), limits: limits)
}

/// Returns the first snapshot that matches. The suite's time limit catches one that never comes.
private func first<T: Sendable>(_ stream: AsyncStream<T>, where matches: (T) -> Bool) async throws -> T {
    for await value in stream where matches(value) { return value }
    throw CancellationError()
}

nonisolated(nonsending) private func wait(until condition: () async -> Bool) async throws {
    while await !condition() { try await Task.sleep(for: .milliseconds(2)) }
}

@Suite(.timeLimit(.minutes(1))) struct Lists {
    @Test func opensWithOneRoundTripForTheFirstPage() async throws {
        let server = FakeJMAPServer(messages: 30)
        let list = try await account(server).openList(inbox)
        let snapshot = try await first(list.snapshots) { $0.isLoaded }
        #expect(snapshot.count == 30)
        #expect(snapshot.row(at: 0)?.id == id("m29"))
        #expect(snapshot.row(at: 29)?.subject == "Subject m0")
        #expect(snapshot.row(at: 30) == nil && snapshot.row(at: -1) == nil)
        #expect(server.calls == ["Email/query", "Email/get", "Thread/get"])
    }

    @Test func scrollingAHugeMailboxLoadsOnlyAFixedAmount() async throws {
        let server = FakeJMAPServer(messages: 200_000)
        let account = try account(server)
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.isLoaded }
        for start in stride(from: 0, to: 200_000, by: 500) {
            await account.setVisible(start..<start + 40, in: list.id)
        }
        let end = try await first(list.snapshots) { $0.row(at: 199_539) != nil }
        #expect(end.count == 200_000)
        #expect(end.row(at: 199_539)?.id == id("m460"))
        #expect(end.loadedRowCount <= 20 * MessageListSnapshot.pageSize)
        #expect(server.fetchedRows < 5_000, "pages scrolled past should be skipped")
    }

    @Test func emptyMailboxIsLoadedNotLoading() async throws {
        let server = FakeJMAPServer()
        let account = try account(server)
        let list = await account.openList(inbox)
        #expect(try await first(list.snapshots) { $0.isLoaded }.count == 0)
        server.resetCounters()
        try await account.sync()
        #expect(server.calls.filter { $0 == "Email/get" }.isEmpty)
    }

    @Test func reportsAFailedLoadAndRecoversOnSync() async throws {
        let server = FakeJMAPServer(messages: 5)
        server.setOffline(true)
        let account = try account(server)
        let list = await account.openList(inbox)
        #expect(try await first(list.snapshots) { $0.problem != nil }.problem == .offline)
        server.setOffline(false)
        try await account.sync()
        let snapshot = try await first(list.snapshots) { $0.isLoaded }
        #expect(snapshot.count == 5 && snapshot.problem == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct Syncing {
    @Test func pushDeliversNewMailAndFetchesOnlyTheNewRow() async throws {
        let server = FakeJMAPServer(messages: 120)
        let account = try account(server)
        let list = await account.openList(inbox)
        await account.start()
        _ = try await first(account.status()) { $0 == .live }
        _ = try await first(list.snapshots) { $0.row(at: 60) != nil }
        try await wait { server.pushConnections == 1 }
        server.resetCounters()
        server.deliver("new")
        let snapshot = try await first(list.snapshots) { $0.row(at: 0)?.id == id("new") }
        #expect(snapshot.count == 121)
        #expect(snapshot.row(at: 1)?.id == id("m119"))
        #expect(server.fetchedRows == 1)
        await account.stop()
    }

    @Test func goesLiveWithoutWaitingForPushToConnect() async throws {
        let server = FakeJMAPServer(messages: 1)
        let account = try account(server)
        await account.start()
        _ = try await first(account.labels()) { !$0.labels.isEmpty }
        _ = try await first(account.status()) { $0 == .live }
        await account.stop()
    }

    @Test func deletedMailDisappears() async throws {
        let server = FakeJMAPServer(messages: 3)
        let account = try account(server)
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.isLoaded }
        server.destroy("m1")
        try await account.sync()
        let snapshot = try await first(list.snapshots) { $0.count == 2 }
        #expect(snapshot.row(at: 1)?.id == id("m0"))
    }

    @Test(arguments: ["cannotCalculateChanges", "invalidArguments"])
    func reloadsFlagsWhenTheServerForgotItsHistory(_ error: String) async throws {
        let server = FakeJMAPServer(messages: 3)
        let account = try account(server)
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.isLoaded }
        server.setSeen("m2", true)
        server.forgetHistory(error: error)
        try await account.sync()
        #expect(try await first(list.snapshots) { $0.row(at: 0)?.isUnread == false }.count == 3)
    }

    @Test func unchangedRowsKeepTheirVersion() async throws {
        let server = FakeJMAPServer(messages: 100)
        let account = try account(server)
        let list = await account.openList(inbox)
        let before = try await first(list.snapshots) { $0.row(at: 0) != nil && $0.row(at: 99) != nil }
        server.setSeen("m99", true)
        try await account.sync()
        let after = try await first(list.snapshots) { $0.row(at: 0)?.isUnread == false }
        #expect(after.version(at: 0) != before.version(at: 0))
        #expect(after.version(at: 99) == before.version(at: 99))
    }

    /// A page is read, then delayed while a newer change syncs. Its old flags must not stick.
    @Test func slowPageLoadCannotOverwriteNewerFlags() async throws {
        let server = FakeJMAPServer(messages: 300)
        let account = try account(server)
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.row(at: 0) != nil && $0.row(at: 99) != nil }

        server.hold("Email/get")
        await account.setVisible(200..<240, in: list.id)
        try await wait { server.heldCount("Email/get") > 0 }
        server.stopHolding("Email/get")
        server.setSeen("m89", true)  // Row 210, which the held response still has as unread.
        try await account.sync()
        server.release("Email/get")
        try await Task.sleep(for: .milliseconds(50))  // Time for the old response to be stored.
        try await account.sync()

        let latest = try await first(list.snapshots) { _ in true }
        #expect(latest.row(at: 210)?.id == id("m89"))
        #expect(latest.row(at: 210)?.isUnread == false)
    }

    @Test func reconnectsAndCatchesUpAfterTheConnectionDrops() async throws {
        let server = FakeJMAPServer(messages: 1)
        let account = try account(server)
        let list = await account.openList(inbox)
        await account.start()
        _ = try await first(account.status()) { $0 == .live }
        try await wait { server.pushConnections == 1 }
        server.dropPushConnections()
        server.deliver("missed")
        #expect(try await first(list.snapshots) { $0.count == 2 }.row(at: 0)?.id == id("missed"))
        await account.stop()
    }

    @Test func asksForSignInInsteadOfRetrying() async throws {
        let server = FakeJMAPServer(messages: 1)
        server.setUnauthorized(true)
        let account = try account(server)
        await account.start()
        _ = try await first(account.status()) { $0 == .needsSignIn }
    }
}

@Suite(.timeLimit(.minutes(1))) struct Changing {
    @Test func showsTheChangeBeforeTheServerAnswers() async throws {
        let server = FakeJMAPServer(messages: 3)
        let account = try account(server)
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.isLoaded }
        server.hold("Email/set")
        async let change: Void = account.apply([.markRead(true)], to: [id("m2")])
        #expect(try await first(list.snapshots) { $0.row(at: 0)?.isUnread == false }.count == 3)
        server.release("Email/set")
        try await change
        #expect(server.isSeen("m2"))
        #expect(try await first(list.snapshots) { _ in true }.row(at: 0)?.isUnread == false)
    }

    @Test func rollsBackOnlyWhatTheServerRefused() async throws {
        let server = FakeJMAPServer(messages: 3)
        server.reject(["m2"])
        let account = try account(server)
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.isLoaded }
        await #expect(throws: PartialFailure(failed: [id("m2"): "forbidden"])) {
            try await account.apply([.flag(true)], to: [id("m2"), id("m1")])
        }
        try await account.sync()
        let snapshot = try await first(list.snapshots) { $0.row(at: 1)?.isFlagged == true }
        #expect(snapshot.row(at: 0)?.isFlagged == false)
    }

    @Test func rollsBackWhenOffline() async throws {
        let server = FakeJMAPServer(messages: 1)
        let account = try account(server)
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.isLoaded }
        server.setOffline(true)
        await #expect(throws: URLError.self) { try await account.apply([.markRead(true)], to: [id("m0")]) }
        #expect(try await first(list.snapshots) { _ in true }.row(at: 0)?.isUnread == true)
    }

    @Test func archivingRemovesTheRowAndKeepsOtherLabels() async throws {
        let server = FakeJMAPServer(messages: 2)
        let account = try account(server)
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.isLoaded }
        try await account.apply([.addLabel(LabelID(rawValue: "work"))], to: [id("m1")])
        try await account.apply([.removeLabel(LabelID(rawValue: "inbox"))], to: [id("m1")])
        #expect(try await first(list.snapshots) { $0.count == 1 }.row(at: 0)?.id == id("m0"))
        #expect(server.mailboxes(of: "m1") == ["work"])
    }
}

@Suite(.timeLimit(.minutes(1))) struct Leaving {
    private let archive = [MessageChange.addLabel(LabelID(rawValue: "archive")), .removeLabel(LabelID(rawValue: "inbox"))]

    @Test func archivedRowLeavesAtOnceAndLaterRowsMoveUp() async throws {
        let server = FakeJMAPServer(messages: 120)
        let account = try account(server)
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.row(at: 0) != nil && $0.row(at: 99) != nil }
        server.hold("Email/set")
        async let change: Void = account.apply(archive, to: [id("m100")])  // Row 19.
        let during = try await first(list.snapshots) { $0.count == 119 }
        #expect(during.row(at: 18)?.id == id("m101") && during.row(at: 19)?.id == id("m99"))
        #expect(during.row(at: 49)?.id == id("m69"), "the next page fills the gap")
        #expect(during.index(of: id("m100")) == nil && during.index(of: id("m69")) == 49)
        server.release("Email/set")
        try await change
        try await account.sync()
        let after = try await first(list.snapshots) { $0.row(at: 49) != nil }
        #expect(after.count == 119 && after.row(at: 19)?.id == id("m99") && after.row(at: 49)?.id == id("m69"))
    }

    @Test func refusedArchiveComesBackWhereItWas() async throws {
        let server = FakeJMAPServer(messages: 10)
        server.reject(["m5"])
        let account = try account(server)
        let list = await account.openList(inbox)
        _ = try await first(list.snapshots) { $0.isLoaded }
        await #expect(throws: PartialFailure.self) { try await account.apply(archive, to: [id("m5")]) }
        let snapshot = try await first(list.snapshots) { _ in true }
        #expect(snapshot.count == 10 && snapshot.row(at: 4)?.id == id("m5"))
    }

    @Test func actionsDependOnTheMessagesLabels() {
        func label(_ name: String, _ role: MailLabel.Role?) -> MailLabel {
            MailLabel(id: LabelID(rawValue: name), parentID: nil, name: name, role: role, unread: 0, total: 0, depth: 0)
        }
        func flags(_ labels: String...) -> MessageFlags {
            MessageFlags(keywords: [], labels: Set(labels.map(LabelID.init(rawValue:))))
        }
        let (inbox, archive, trash, work) = (LabelID(rawValue: "i"), LabelID(rawValue: "a"), LabelID(rawValue: "t"), LabelID(rawValue: "w"))
        let all = LabelSnapshot(labels: [label("i", .inbox), label("a", .archive), label("t", .trash), label("w", nil)], version: 1)
        let noArchive = LabelSnapshot(labels: [label("i", .inbox)], version: 1)
        #expect(MessageAction.archive.changes(for: flags("i"), labels: all) == [.addLabel(archive), .removeLabel(inbox)])
        #expect(MessageAction.archive.changes(for: flags("i", "w"), labels: all) == [.removeLabel(inbox)])
        #expect(MessageAction.archive.changes(for: flags("w"), labels: all) == nil)
        #expect(MessageAction.archive.changes(for: flags("i"), labels: noArchive) == nil)
        #expect(Set(MessageAction.trash.changes(for: flags("i", "w"), labels: all)!) == [.addLabel(trash), .removeLabel(inbox), .removeLabel(work)])
        #expect(MessageAction.trash.changes(for: flags("t"), labels: all) == nil)
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct Window {
    @Test func opensTheInboxReadsAMessageAndArchivesIt() async throws {
        let server = FakeJMAPServer(messages: 5)
        let session = try makeSession(server, try account(server))
        try await wait { session.list?.snapshot.isLoaded == true }
        #expect(session.place == .label(.first, LabelID(rawValue: "inbox")))

        session.select(message: session.list!.snapshot.row(at: 1))
        try await wait { if case .loaded(let message) = session.reader.state { message.id == id("m3") } else { false } }
        try await wait { server.isSeen("m3") }
        #expect(!session.canPerform(.archive), "this server has no archive")

        try await session.accounts[0].account.apply([.addLabel(LabelID(rawValue: "work"))], to: [id("m3")])
        try await wait { session.canPerform(.archive) }
        session.perform(.archive)
        #expect(session.selectedMessage?.id == id("m2"), "the next message is selected")
        try await wait { session.list!.snapshot.count == 4 }
        try await wait { server.mailboxes(of: "m3") == ["work"] }
        session.stop()
    }
}

@Suite struct Documents {
    @Test func noticesRemoteImagesButNotLinks() {
        #expect(MessageDocument(html: "<IMG SRC = 'https://x/y.png'>").hasRemoteContent)
        #expect(MessageDocument(html: "<td background=https://x/y>").hasRemoteContent)
        #expect(MessageDocument(html: "<p style=\"background:url( 'https://x' )\">").hasRemoteContent)
        #expect(!MessageDocument(html: "<a href='https://x/y'>x</a><img src='cid:a'>").hasRemoteContent)
        #expect(!MessageDocument(html: "<iframe src='https://x'></iframe><script src='https://x'></script>").hasRemoteContent)
    }

    @Test func endlessTagsDoNotStallTheScan() {
        let body = String(repeating: "<img ", count: 100_000)
        #expect(ContinuousClock().measure { _ = MessageDocument(html: body) } < .seconds(1))
    }

    @Test func headersStayShortHoweverLongTheOriginal() {
        let many = (0..<5_000).map { MailAddress(name: "Name", email: "p\($0)@example.com") }
        let message = ReadableMessage(MessageContent(
            id: id("m"), from: [MailAddress(name: "Your Bank", email: "x@evil.example")], to: many, cc: [], replyTo: [],
            subject: String(repeating: "x", count: 1_000_000), sentAt: nil, text: "", html: nil, isTruncated: false,
            attachments: [], protection: .none, raw: nil))
        #expect(message.subject.count == 1000)
        #expect(message.to.hasSuffix("and 4990 more"))
        #expect(message.from == "Your Bank <x@evil.example>", "the real address is always shown")
    }
}

@Suite(.timeLimit(.minutes(1))) struct Content {
    @Test func opensOnceAndThenComesFromTheCache() async throws {
        let server = FakeJMAPServer(messages: 1)
        let account = try account(server)
        async let a = account.content(of: id("m0"))
        async let b = account.content(of: id("m0"))
        #expect(try await [a.text, b.text] == ["Body m0", "Body m0"])
        _ = try await account.content(of: id("m0"))
        #expect(server.calls == ["Email/get"])
    }

    @Test func recognisesEncryptedMail() async throws {
        let server = FakeJMAPServer()
        server.deliver("pgp1")
        let content = try await account(server).content(of: id("pgp1"))
        #expect(content.protection == .openPGPEncrypted)
        #expect(content.raw == AttachmentID(rawValue: "bpgp1"))
    }

    @Test func labelsComeInTreeOrderWithTheInboxFirst() async throws {
        let server = FakeJMAPServer()
        let account = try account(server)
        try await account.sync()
        let labels = try await first(account.labels()) { !$0.labels.isEmpty }.labels
        #expect(labels.map(\.name) == ["Inbox", "Work", "Client", "Orphan"])
        #expect(labels.map(\.depth) == [0, 0, 1, 0])
    }

    @Test func foldersOnlyServerIsDetected() async throws {
        let server = FakeJMAPServer()
        server.setMaxMailboxes(1)
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        #expect(try await JMAPBackend(client: client).features() == BackendFeatures(supportsLabels: false, maxMessageBytes: 50_000_000))
    }
}

@Suite(.timeLimit(.minutes(1))) struct Presentation {
    @MainActor @Test func modelFollowsTheEngine() async throws {
        let server = FakeJMAPServer(messages: 500)
        let account = try account(server)
        let model = MessageListModel([.init(account: account, query: inbox)])
        try await wait { model.snapshot.isLoaded }
        model.visibleRowsChanged(to: 400..<440)
        try await wait { model.snapshot.row(at: 420) != nil }
        #expect(model.snapshot.row(at: 420)?.id == id("m79"))
    }

    /// Enforces rule 1 in CLAUDE.md: only presentation code may run on the main thread.
    /// `a[b]?.c = await d` keeps `a` open for writing while it waits. If anything else changes `a`
    /// in that time, memory gets corrupted, and neither the compiler nor Thread Sanitizer notices.
    @Test func nothingWaitsInsideAnAssignmentToPartOfSomething() throws {
        let pattern = try Regex(#"^\s*[\w.]+(\[|\?|!)[^=]*\s[-+*/]?=\s.*\bawait\b"#)
        #expect("            items[id]?.stage = .submitting(try await upload(item))".contains(pattern) && !"let a = try await b[c]?.d".contains(pattern))
        let sources = URL(filePath: #filePath).appending(path: "../../../Sources").standardized
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var checked = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            checked += 1
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") {
                #expect(!line.contains(pattern), "\(file.lastPathComponent): \(line)")
            }
        }
        #expect(checked > 30)
    }

    @Test func coreModulesNeverUseTheMainActor() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources").standardized
        for module in ["JMAP", "MailEngine"] {
            let files = try FileManager.default.contentsOfDirectory(
                at: sources.appending(path: module), includingPropertiesForKeys: nil)
            #expect(!files.isEmpty)
            for file in files where file.pathExtension == "swift" {
                let code = try String(contentsOf: file, encoding: .utf8)
                for banned in ["@MainActor", "MainActor.run", "DispatchQueue.main", "import SwiftUI", "import AppKit", "import UIKit"] {
                    #expect(!code.contains(banned), "\(file.lastPathComponent) uses \(banned)")
                }
            }
        }
    }

    /// These compare or copy whole collections on the main thread. A view that loops over something
    /// with a small fixed limit can use `ForEach`.
    @Test func viewsDoNotUseWholeCollectionLists() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources/MailUI").standardized
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let code = try String(contentsOf: file, encoding: .utf8)
            for banned in [" List(", " List {", "DiffableDataSource", "ForEach(snapshot", "ForEach(labels", ".labels) {"] {
                #expect(!code.contains(banned), "\(file.lastPathComponent) uses \(banned)")
            }
        }
    }
}

@Suite struct Cache {
    @Test func evictsTheLeastRecentlyUsedByCost() {
        var cache = LRUCache<Int, String>(costLimit: 10)
        for key in 1...3 { cache.insert("\(key)", for: key, cost: 3) }
        _ = cache.value(for: 1)
        cache.insert("4", for: 4, cost: 4)
        #expect(cache.peek(2) == nil && cache.peek(1) == "1" && cache.peek(3) == "3" && cache.peek(4) == "4")
        #expect(cache.totalCost == 10)
        cache.insert("big", for: 5, cost: 11)
        #expect(cache.peek(5) == nil && cache.count == 3)
    }

    @Test func matchesASimpleModelUnderRandomUse() {
        var random = SystemRandomNumberGenerator()
        var cache = LRUCache<Int, Int>(costLimit: 8)
        var model: [(key: Int, value: Int)] = []
        for step in 0..<20_000 {
            let key = Int.random(in: 0..<16, using: &random)
            switch Int.random(in: 0..<3, using: &random) {
            case 0:
                cache.insert(step, for: key)
                model.removeAll { $0.key == key }
                model.append((key, step))
                if model.count > 8 { model.removeFirst() }
            case 1:
                let expected = model.firstIndex { $0.key == key }.map { model.remove(at: $0) }
                if let expected { model.append(expected) }
                #expect(cache.value(for: key) == expected?.value)
            default:
                cache.remove(key)
                model.removeAll { $0.key == key }
            }
            #expect(cache.count == model.count)
        }
    }
}
