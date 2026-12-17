import Foundation
import JMAP
@testable import MailPresentation
import Synchronization
import Testing
import TestSupport

@testable import MailEngine

/// One server for each user, told apart by how they sign in.
private struct Servers: HTTPTransport {
    let users: [String: (password: Mutex2, server: FakeJMAPServer)]

    final class Mutex2: Sendable {
        private let value: Mutex<String>
        init(_ value: String) { self.value = Mutex(value) }
        var current: String { get { value.withLock { $0 } } }
        func set(_ new: String) { value.withLock { $0 = new } }
    }

    private func server(_ request: URLRequest) throws -> FakeJMAPServer? {
        let header = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let parts = String(decoding: Data(base64Encoded: String(header.dropFirst(6))) ?? Data(), as: UTF8.self).split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let user = users[String(parts[0])], user.password.current == parts[1] else { return nil }
        return user.server
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let server = try server(request) else {
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        return try await server.data(for: request)
    }

    func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, any Error>, HTTPURLResponse) {
        guard let server = try server(request) else { throw URLError(.userAuthenticationRequired) }
        return try await server.lines(for: request)
    }
}

private final class Storage: AccountStorage {
    let saved: Mutex<[StoredAccount]>
    let isLocked: Bool
    init(_ accounts: [StoredAccount] = [], isLocked: Bool = false) { saved = Mutex(accounts); self.isLocked = isLocked }
    func load() async throws -> [StoredAccount] {
        if isLocked { throw KeychainError(status: -25308) }
        return saved.withLock { $0 }
    }
    func save(_ accounts: [StoredAccount]) async throws { saved.withLock { $0 = accounts } }
    var accounts: [StoredAccount] { saved.withLock { $0 } }
}

private final class NoKeys: KeyDirectory {
    func openPGPKey(for address: String) async throws -> Data? { nil }
}

private struct KeysInMemory: KeyStorage {
    func load() throws -> [StoredKey] { [] }
    func save(_ key: StoredKey) throws {}
    func delete(_ id: String) throws {}
}

@MainActor private struct Fixture {
    let home = FakeJMAPServer(messages: 3), studio = FakeJMAPServer(messages: 2)
    let password = Servers.Mutex2("one")
    let storage: Storage
    let gmail = FakeGmail()
    let folder = FileManager.default.temporaryDirectory.appending(path: "bunkerli-test-\(UUID())")
    let app: AppModel
    static let url = FakeJMAPServer.sessionURL.absoluteString

    init(_ storage: Storage = Storage()) {
        self.storage = storage
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var environment = AppModel.Environment()
        environment.storage = storage
        environment.keys = KeysInMemory()
        environment.directory = NoKeys()
        environment.transport = Servers(users: ["me@example.com": (password, home), "tess@studio.example": (.init("two"), studio)])
        environment.cacheFile = { [folder] in folder.appending(path: "cache-\($0.rawValue)") }
        environment.outboxFile = { [folder] in folder.appending(path: "outbox-\($0.rawValue)") }
        environment.streams = gmail
        environment.indexFile = { [folder] in folder.appending(path: "index-\($0.rawValue)") }
        for server in [home, studio] { server.addSendingLabels() }
        studio.setIdentities([["id": "i9", "name": "Tess", "email": "tess@studio.example"]])
        app = AppModel(environment: environment)
    }

    func addBoth() async throws -> (AccountID, AccountID) {
        await app.start()
        let first = try #require(await app.add(email: "me@example.com", password: "one", server: Self.url, name: "Home"))
        let second = try #require(await app.add(email: "tess@studio.example", password: "two", server: Self.url))
        return (first, second)
    }

    var files: [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

    func clean() {
        app.session?.stop()
        try? FileManager.default.removeItem(at: folder)
    }
}

@MainActor private func wait(until condition: () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(2)) }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct Accounts {
    @Test func arrangesTheSidebarAsTheUserWants() throws {
        func label(_ id: String, _ parent: String? = nil, depth: Int = 0) -> MailLabel {
            MailLabel(id: LabelID(rawValue: id), parentID: parent.map(LabelID.init(rawValue:)), name: id, role: nil, unread: 0, total: 0, depth: depth)
        }
        let labels = [label("inbox"), label("work"), label("a", "work", depth: 1), label("b", "work", depth: 1), label("trips"), label("x", "y"), label("y", "x")]
        func names(_ settings: SidebarSettings, hidden: Bool = false) -> [String] { settings.arranged(labels, includingHidden: hidden).map(\.id.rawValue) }
        #expect(names(.init()) == ["inbox", "work", "a", "b", "trips", "x", "y"], "the server's order, and parents that point at each other aren't lost")
        let ids = { (names: [String]) in names.map(LabelID.init(rawValue:)) }
        // Children stay below their parent, and new labels come after those the user ordered.
        #expect(names(.init(order: ids(["trips", "b", "work", "inbox", "a"]))) == ["trips", "work", "b", "a", "inbox", "x", "y"])
        #expect(names(.init(order: ids(["a", "trips"]))) == ["trips", "inbox", "work", "a", "b", "x", "y"])
        #expect(names(.init(hidden: Set(ids(["work", "x"])))) == ["inbox", "trips", "y"], "with what's inside")
        #expect(names(.init(hidden: Set(ids(["work"]))), hidden: true).count == labels.count)
        // Folding leaves out what's inside, only in the sidebar, and says which can fold.
        let folded = SidebarSettings(folded: Set(ids(["work"])))
        #expect(folded.sidebar(labels).map(\.label.id.rawValue) == ["inbox", "work", "trips", "x", "y"])
        #expect(folded.sidebar(labels).map(\.folding) == [nil, true, nil, nil, nil] && SidebarSettings().sidebar(labels)[1].folding == false)
        #expect(names(folded).count == labels.count, "Settings still lists them")
        #expect(String(decoding: try JSONEncoder().encode(SidebarSettings(order: ids(["a"]))), as: UTF8.self).contains(#""order":["a"]"#))
        // What the previous version saved, without folding.
        let saved = Data(#"{"order":["a"],"hidden":[],"isCollapsed":true}"#.utf8)
        #expect(try JSONDecoder().decode(SidebarSettings.self, from: saved) == SidebarSettings(order: ids(["a"]), isCollapsed: true))
        #expect(try JSONDecoder().decode(SidebarSettings.self, from: Data("{}".utf8)) == SidebarSettings())

        // Accounts saved by earlier versions have none of this.
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(StoredAccount(sessionURL: URL(string: "https://x.example")!, user: "a", password: "b"))) as! [String: Any]
        old["sidebar"] = nil
        #expect(try JSONDecoder().decode(StoredAccount.self, from: JSONSerialization.data(withJSONObject: old)).sidebar == SidebarSettings())
    }

    @Test func addsGmailNextToJMAP() async throws {
        let fixture = Fixture(), app = fixture.app, gmail = fixture.gmail
        defer { fixture.clean() }
        gmail.fill(4)
        await app.start()
        _ = try #require(await app.add(email: "me@example.com", password: "one", server: Fixture.url))
        #expect(await app.add(.gmail, email: "me@gmail.com", password: "my normal password") == nil && app.problem == .needsAppPassword)
        gmail.setOffline(true)
        #expect(await app.add(.gmail, email: "me@gmail.com", password: "abcdefghijklmnop") == nil && app.problem == .unreachable)
        gmail.setOffline(false)
        let id = try #require(await app.add(.gmail, email: "me@gmail.com", password: "abcd efgh ijkl mnop"))
        #expect(await app.add(.gmail, email: "Me@gmail.com", password: "abcdefghijklmnop") == nil && app.problem == .alreadyAdded)
        app.finishSetup()
        let session = try #require(app.session)
        // Both in one list.
        try await wait { session.list?.snapshot.count == 7 && session.account(id)?.sidebar.status == .live }
        #expect(session.account(id)?.sidebar.labels.labels.first?.unread == 4)
        // What's saved can be opened again.
        let saved = try #require(fixture.storage.accounts.last)
        #expect(saved.kind == .gmail && fixture.storage.accounts.first?.kind == .jmap)
        #expect(try JSONDecoder().decode(StoredAccount.self, from: JSONEncoder().encode(saved)) == saved)

        gmail.setPassword("ponmlkjihgfedcba")
        try await wait { session.account(id)?.sidebar.status == .needsSignIn }
        #expect(await !app.changePassword(of: id, to: "wrong") && app.problem == .needsAppPassword)
        #expect(await app.changePassword(of: id, to: "ponm lkji hgfe dcba"))
        try await wait { session.account(id)?.sidebar.status == .live }

        #expect(fixture.files.contains { $0.hasPrefix("index-\(id.rawValue)") })
        await app.remove(id)
        #expect(!fixture.files.contains { $0.contains(id.rawValue) } && fixture.storage.accounts.count == 1)
        #expect(gmail.messages.count == 4)
    }

    /// Someone who only knows the other account gets mail from there.
    @Test func writesFromTheAccountSomeoneKnows() async throws {
        let fixture = Fixture(), app = fixture.app
        defer { fixture.clean() }
        let (first, second) = try await fixture.addBoth()
        app.finishSetup()
        let session = try #require(app.session)
        let raw = "From: Mina <mina@example.org>\r\nTo: tess@studio.example\r\nSubject: Hi\r\n\r\nHello"
        fixture.studio.deliver("alias1", Data(raw.utf8), from: "mina@example.org", type: "text/plain", text: "Hello")
        for id in [first, second] {
            try await wait { session.account(id)?.identities.isEmpty == false }
            await session.account(id)!.addressBook.refresh()
        }
        let id = try #require(await session.compose(in: first)), model = try #require(session.composers[id])
        try await wait { model.from != nil }
        model.suggest(for: "min", in: .to)
        try await wait { !model.suggestions.isEmpty }
        model.choose(model.suggestions[0])
        try await wait { model.account.id == second && !model.isMoving }
        #expect(model.from?.email == "tess@studio.example" && model.senderChosenFor?.isAlias == false)
        // Taking her out brings it back.
        model.to = ""
        model.endSuggestions()
        try await wait { model.account.id == first && !model.isMoving }
        #expect(model.from?.email == "me@example.com")
        model.to = "mina@example.org"
        model.subject = "Hello"
        await model.send()
        try await wait { fixture.studio.sent.count == 1 || fixture.home.sent.count == 1 || app.session?.accounts.contains { $0.outgoing.total > 0 } == true }
        #expect(model.account.id == second && fixture.home.sent.isEmpty)
    }

    @Test func severalAccountsShareOneInbox() async throws {
        let fixture = Fixture(), app = fixture.app
        let (first, second) = try await fixture.addBoth()
        #expect(app.state == .settingUp, "the first screen stays until the user is done")
        app.finishSetup()
        #expect(app.state == .ready && app.accounts.map(\.color) == [.blue, .orange] && app.accounts.map(\.name) == ["Home", "studio.example"])

        let session = try #require(app.session)
        try await wait { session.list?.snapshot.count == 5 && session.list?.snapshot.row(at: 4) != nil }
        #expect(session.place == .allInboxes)
        #expect((0..<5).map { session.list!.snapshot.row(at: $0)!.account } == [first, first, first, second, second])

        // The two servers use the same ids, so acting on one may not touch the other.
        let row = try #require(session.list?.snapshot.row(at: 3))
        #expect(row.id.rawValue == "m1")
        session.select(message: row)
        try await wait { fixture.studio.isSeen("m1") && session.canPerform(.archive) }
        session.perform(.archive)
        try await wait { fixture.studio.mailboxes(of: "m1") == ["archive"] && session.list?.snapshot.count == 4 }
        #expect(!fixture.home.isSeen("m1") && fixture.home.mailboxes(of: "m1") == ["inbox"])

        try await wait { session.sidebar.index(of: .label(second, LabelID(rawValue: "inbox"))) != nil }
        session.select(.label(second, LabelID(rawValue: "inbox")))
        try await wait { session.list?.snapshot.count == 1 }
        session.searchText = "m0"
        try await wait { session.showsResults && session.list?.snapshot.count == 2 }
        // The sidebar shows that it looks everywhere, and choosing another place looks there.
        #expect(session.sidebarPlace == .allMail && session.sidebar.index(of: .allMail) == 1 && session.place == .label(second, LabelID(rawValue: "inbox")))
        session.select(.label(second, LabelID(rawValue: "inbox")))
        try await wait { session.list?.snapshot.count == 1 }
        #expect(session.list?.snapshot.row(at: 0)?.account == second && session.showsResults && session.searchText == "m0")
        session.select(.allMail)
        try await wait { session.list?.snapshot.count == 2 }
        #expect(session.showsResults)
        session.searchText = ""
        // That's also where the user is afterwards, with everything from both.
        try await wait { !session.showsResults && session.listPlace == .allMail && session.list?.snapshot.count == 5 }
        #expect(session.sidebarPlace == .allMail && session.searchPlace == nil)
        fixture.clean()
    }

    @Test func wrongOrRepeatedSignInsAreExplained() async throws {
        let fixture = Fixture(), app = fixture.app
        _ = try await fixture.addBoth()
        #expect(await app.add(email: "ME@example.com", password: "one", server: Fixture.url) == nil)
        #expect(app.problem == .alreadyAdded)
        #expect(await app.add(email: "bob@example.com", password: "x", server: Fixture.url) == nil)
        #expect(app.problem == .wrongPassword)
        #expect(await app.add(email: "bob@example.com", password: "x", server: "http://mail.example.com/jmap") == nil)
        #expect(app.problem == .insecure)
        #expect(app.accounts.count == 2 && fixture.storage.accounts.count == 2)
        fixture.clean()
    }

    @Test func aNewPasswordIsUsedRightAway() async throws {
        let fixture = Fixture(), app = fixture.app
        let (first, _) = try await fixture.addBoth()
        let account = try #require(app.session?.account(first))
        try await wait { account.sidebar.status == .live }
        fixture.password.set("new")
        fixture.home.deliver("m9")
        try await wait { account.sidebar.status == .needsSignIn }
        #expect(await !app.changePassword(of: first, to: "wrong"))
        #expect(app.problem == .wrongPassword)
        #expect(await app.changePassword(of: first, to: "new"))
        #expect(app.problem == nil)
        try await wait { account.sidebar.status == .live && app.session?.list?.snapshot.count == 6 }
        await app.prepareToQuit()
        #expect(fixture.storage.accounts[0].password == "new")
        fixture.clean()
    }

    @Test func changesAreKeptAndRemovingDeletesEverything() async throws {
        let fixture = Fixture(), app = fixture.app
        let (first, second) = try await fixture.addBoth()
        app.finishSetup()
        app.update(second) { $0.name = "Studio"; $0.color = .pink; $0.aliases.added = ["b@example.com"] }
        let session = try #require(app.session)
        #expect(session.styles[1] == AccountStyle(id: second, name: "Studio", color: .pink))
        // The fake server sends everything to this address.
        try await wait { session.list?.snapshot.row(at: 3)?.origin?.alias == "b@example.com" }
        #expect(session.list?.snapshot.row(at: 0)?.origin == nil, "only in the account it was added to")
        await app.prepareToQuit()
        #expect(fixture.storage.accounts == app.accounts && app.accounts[1].aliases.added == ["b@example.com"])

        let draft = try #require(await session.compose(in: second))
        #expect(session.composers[draft]?.account.id == second)
        #expect(await app.unsentCount(in: second) == 1)
        #expect(await app.unsentCount(in: first) == 0)
        try await wait { fixture.files.contains { $0.hasPrefix("cache-\(second.rawValue)") } }
        await app.remove(second)
        #expect(session.composers.isEmpty && fixture.storage.accounts.map(\.id) == [first])
        #expect(!fixture.files.contains { $0.contains(second.rawValue) } && fixture.files.contains { $0.contains(first.rawValue) })
        try await wait { session.place == .label(first, LabelID(rawValue: "inbox")) && session.list?.snapshot.count == 3 }
        await app.remove(first)
        #expect(app.state == .settingUp && fixture.storage.accounts.isEmpty && session.list == nil && fixture.files.isEmpty)
        fixture.clean()
    }

    @Test func savedAccountsOpenAgain() async throws {
        let fixture = Fixture()
        _ = try await fixture.addBoth()
        fixture.app.session?.stop()
        let again = Fixture(fixture.storage)
        await again.app.start()
        #expect(again.app.state == .ready && again.app.accounts == fixture.storage.accounts)
        try await wait { again.app.session?.list?.snapshot.count == 5 }
        again.clean()
        fixture.clean()
    }

    /// Saving the one new account would otherwise replace those that are still there.
    @Test func accountsThatCannotBeReadAreNotOverwritten() async throws {
        let old = StoredAccount(sessionURL: FakeJMAPServer.sessionURL, user: "old@example.com", password: "x")
        let fixture = Fixture(Storage([old], isLocked: true))
        await fixture.app.start()
        #expect(fixture.app.state == .settingUp)
        _ = await fixture.app.add(email: "me@example.com", password: "one", server: Fixture.url)
        await fixture.app.prepareToQuit()
        #expect(fixture.storage.accounts == [old])
        fixture.clean()
    }

    @Test func accountsFromEarlierVersionsStillWork() throws {
        let old = Data(#"{"sessionURL":"https://mail.example.com/jmap/session","user":"me@example.com","password":"x"}"#.utf8)
        let account = try JSONDecoder().decode(StoredAccount.self, from: old)
        #expect(account.id == .first && account.email == "me@example.com" && account.name == "example.com" && account.color == .blue)
        #expect(try JSONDecoder().decode(StoredAccount.self, from: JSONEncoder().encode(account)) == account)
    }

    @Test func aNewMessageCanMoveToAnotherAccount() async throws {
        let fixture = Fixture(), app = fixture.app
        let (first, second) = try await fixture.addBoth()
        let session = try #require(app.session)
        try await wait { session.accounts.allSatisfy { !$0.identities.isEmpty && $0.sidebar.status == .live } }
        let id = try #require(await session.compose())
        let model = try #require(session.composers[id])
        #expect(model.account.id == first && model.senders.map(\.identity.email) == ["me@example.com", "sales@example.com", "tess@studio.example"])
        model.to = "ada@example.org"
        model.textChanged(at: 0, length: 0, to: "Hello")
        model.send(from: try #require(model.senders.last))
        model.subject = "Written while it moved"
        try await wait { model.account.id == second && !model.isMoving }
        model.textChanged(at: 5, length: 0, to: " Ada")
        await model.send()
        try await wait { fixture.studio.sent.count == 1 }
        let sent = String(decoding: fixture.studio.sent[0].raw, as: UTF8.self)
        #expect(sent.contains("From: Tess <tess@studio.example>") && sent.contains("Hello Ada") && sent.contains("Subject: Written while it moved"))
        #expect(fixture.studio.sent[0].identity == "i9" && fixture.home.sent.isEmpty)
        #expect(await app.unsentCount(in: first) == 0)
        fixture.clean()
    }

    /// Their original is in the old account, and may have been encrypted for it.
    @Test func theOutboxRefusesToMoveAnswers() async throws {
        let fixture = Fixture()
        _ = try await fixture.addBoth()
        let session = try #require(fixture.app.session), home = session.accounts[0].outbox, studio = session.accounts[1].outbox
        try await wait { session.accounts.allSatisfy { !$0.identities.isEmpty } && session.list?.snapshot.count == 5 && session.list?.snapshot.row(at: 4) != nil }
        session.select(message: session.list!.snapshot.row(at: 0))
        #expect(session.selectedAccount === session.accounts[0])
        try await wait { session.canReply }
        let answer = try #require(await session.compose(.reply)), new = try #require(await session.compose())
        await home.apply(.to("ada@example.org"), to: new)
        #expect(await !home.move(answer, to: studio))
        #expect(await home.move(new, to: studio))
        let left = await home.unsentCount(), arrived = await studio.unsentCount()
        #expect(left == 1 && arrived == 1)
        fixture.clean()
    }

    @Test func answersStayInTheirAccount() async throws {
        let fixture = Fixture()
        _ = try await fixture.addBoth()
        let session = try #require(fixture.app.session)
        try await wait { session.accounts.allSatisfy { !$0.identities.isEmpty } && session.list?.snapshot.count == 5 && session.list?.snapshot.row(at: 4) != nil }
        session.select(message: session.list!.snapshot.row(at: 4))
        try await wait { session.canReply }
        let id = try #require(await session.compose(.reply))
        let model = try #require(session.composers[id])
        #expect(Set(model.senders.map(\.account.name)) == ["studio.example"])
        fixture.clean()
    }
}

@Suite struct KeychainAccounts {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BUNKERLI_TEST_KEYCHAIN"] != nil)) func realKeychainKeepsAccounts() async throws {
        let store = CredentialStore(service: "bunkerli-mail.test.\(UUID())")
        #expect(try await store.load().isEmpty)
        var accounts = [
            StoredAccount(sessionURL: FakeJMAPServer.sessionURL, user: "a", password: "1"),
            StoredAccount(id: .new(), sessionURL: FakeJMAPServer.sessionURL, user: "b", password: "2", color: .pink),
        ]
        try await store.save(accounts)
        #expect(try await store.load() == accounts)
        accounts[1].name = "Studio"
        try await store.save(accounts)
        #expect(try await store.load() == accounts)
        try await store.save([])
        #expect(try await store.load().isEmpty)
    }
}
