import Foundation
import JMAP
import Synchronization
import Testing

@testable import MailEngine

/// The throwaway server from `scripts/test_server.py`. Talks to it with plain HTTP and JSON, so a
/// mistake in Bunkerli Mail's own client can't hide itself here.
private struct LiveServer {
    struct Config: Decodable { let url: URL; let user: String; let password: String; let user2: String; let password2: String }

    static let config: Config? = {
        let file = URL(filePath: #filePath).appending(path: "../../../.test-server.json").standardized
        return (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Config.self, from: $0) }
    }()

    private static let labelPrefix = "Test "

    let config: Config
    let accountID: String

    init() async throws {
        config = try #require(Self.config)
        let session = try await Self.request(config, config.url)
        accountID = try #require((session["primaryAccounts"] as? [String: String])?["urn:ietf:params:jmap:mail"])

        // Clear away what earlier tests left, so it doesn't pile up.
        let labels = try await call("Mailbox/get", ["ids": NSNull()])["list"] as! [[String: Any]]
        let old = labels.filter { ($0["name"] as! String).hasPrefix(Self.labelPrefix) }.map { $0["id"] as! String }
        if !old.isEmpty { _ = try await call("Mailbox/set", ["destroy": old, "onDestroyRemoveEmails": true]) }
        // The server keeps at most 500 records of sent mail, and then refuses to send more.
        let sent = try await call("EmailSubmission/query", ["limit": 500])["ids"] as! [String]
        if sent.count > 300 { _ = try await call("EmailSubmission/set", ["destroy": sent]) }
    }

    private static func request(
        _ config: Config, _ url: URL, body: Data? = nil, type: String = "application/json"
    ) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        let login = Data("\(config.user):\(config.password)".utf8).base64EncodedString()
        request.setValue("Basic \(login)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as! HTTPURLResponse).statusCode
        try #require((200..<300).contains(status), "HTTP \(status): \(String(decoding: data, as: UTF8.self))")
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    func call(_ method: String, _ arguments: [String: Any]) async throws -> [String: Any] {
        let body: [String: Any] = [
            "using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail", "urn:ietf:params:jmap:submission"],
            "methodCalls": [[method, arguments.merging(["accountId": accountID]) { $1 }, "0"]],
        ]
        let url = URL(string: "/jmap/", relativeTo: config.url)!
        let result = try await Self.request(config, url, body: JSONSerialization.data(withJSONObject: body))
        let response = (result["methodResponses"] as! [[Any]])[0]
        let value = response[1] as! [String: Any]
        for failure in ["notCreated", "notUpdated", "notDestroyed"] {
            let failed = value[failure] as? [String: Any] ?? [:]
            try #require(failed.isEmpty, "\(method): \(failed)")
        }
        try #require(response[0] as? String == method, "\(value)")
        return value
    }

    /// A label of its own for each test, so tests don't see each other's mail.
    func makeLabel(_ name: String) async throws -> LabelID {
        let unique = "\(Self.labelPrefix)\(name) \(UUID().uuidString.prefix(8))"
        let result = try await call("Mailbox/set", ["create": ["new": ["name": unique]]])
        let created = (result["created"] as! [String: [String: Any]])["new"]!
        return LabelID(rawValue: created["id"] as! String)
    }

    /// Stores complete messages, the first one newest, and returns their ids.
    @discardableResult
    func store(_ messages: [String], in label: LabelID) async throws -> [MessageID] {
        var emails: [String: Any] = [:]
        for (index, message) in messages.enumerated() {
            let crlf = message.replacing("\n", with: "\r\n")
            let blob = try await Self.request(
                config, URL(string: "/jmap/upload/\(accountID)/", relativeTo: config.url)!,
                body: Data(crlf.utf8), type: "message/rfc822")
            emails["e\(index)"] = [
                "blobId": blob["blobId"]!, "mailboxIds": [label.rawValue: true],
                "receivedAt": Date(timeIntervalSince1970: 1_800_000_000 - Double(index) * 60).ISO8601Format(),
            ]
        }
        let created = try await call("Email/import", ["emails": emails])["created"] as! [String: [String: Any]]
        return messages.indices.map { MessageID(rawValue: created["e\($0)"]!["id"] as! String) }
    }

    func account(password: String? = nil) throws -> MailAccount {
        MailAccount(backend: try backend(password: password))
    }

    func client(password: String? = nil) throws -> JMAPClient {
        try JMAPClient(
            sessionURL: config.url,
            credentials: StaticCredential.basic(user: config.user, password: password ?? config.password))
    }

    func backend(password: String? = nil) throws -> JMAPBackend { JMAPBackend(client: try client(password: password)) }

    /// Someone else on the same server.
    func secondBackend() throws -> JMAPBackend {
        JMAPBackend(client: try JMAPClient(
            sessionURL: config.url, credentials: StaticCredential.basic(user: config.user2, password: config.password2)))
    }
}

private func simple(_ subject: String, headers: String = "") -> String {
    """
    From: Ada <ada@example.com>
    To: tester@bunkerli.test
    Subject: \(subject)
    Date: Mon, 14 Dec 2026 10:00:00 +0100
    Message-ID: <\(UUID().uuidString)@example.com>
    \(headers)MIME-Version: 1.0
    Content-Type: text/plain; charset=utf-8

    Body of \(subject)
    """
}

private func first<T: Sendable>(_ stream: AsyncStream<T>, where matches: (T) -> Bool) async throws -> T {
    for await value in stream where matches(value) { return value }
    throw CancellationError()
}

@Suite(
    "Live Stalwart", .serialized, .timeLimit(.minutes(1)),
    .enabled(if: LiveServer.config != nil, "Start it with scripts/test_server.py start"))
struct LiveStalwartTests {
    @Test func listsAndScrolls() async throws {
        let server = try await LiveServer()
        let label = try await server.makeLabel("Scroll")
        let ids = try await server.store((0..<320).map { simple("Message \($0)") }, in: label)
        let account = try server.account()
        let list = await account.openList(ListQuery(.label(label)))
        let top = try await first(list.snapshots) { $0.row(at: 99) != nil }
        #expect(top.count == 320)
        #expect((0..<100).allSatisfy { top.row(at: $0)?.id == ids[$0] })
        #expect(top.row(at: 0)?.subject == "Message 0")
        #expect(top.row(at: 0)?.from == [MailAddress(name: "Ada", email: "ada@example.com")])
        #expect(top.row(at: 0)?.preview.contains("Body of Message 0") == true)

        await account.setVisible(290..<320, in: list.id)
        let bottom = try await first(list.snapshots) { $0.row(at: 319) != nil }
        #expect(bottom.row(at: 319)?.id == ids[319])
        #expect(bottom.row(at: 320) == nil)
    }

    @Test func pushBringsNewMailFlagsAndDeletions() async throws {
        let server = try await LiveServer()
        let label = try await server.makeLabel("Push")
        let old = try await server.store([simple("Old")], in: label)[0]
        let account = try server.account()
        let list = await account.openList(ListQuery(.label(label)))
        await account.start()
        _ = try await first(account.status()) { $0 == .live }
        _ = try await first(list.snapshots) { $0.count == 1 }

        // These tests never call `sync`, so only push can deliver the changes.
        let new = try await server.store([simple("New")], in: label)[0]
        let arrived = try await first(list.snapshots) { $0.count == 2 }
        #expect(Set([arrived.row(at: 0)?.id, arrived.row(at: 1)?.id]) == [old, new])

        _ = try await server.call("Email/set", ["update": [old.rawValue: ["keywords/$seen": true]]])
        _ = try await first(list.snapshots) { s in (0..<2).contains { s.row(at: $0)?.id == old && s.row(at: $0)?.isUnread == false } }

        _ = try await server.call("Email/set", ["destroy": [old.rawValue]])
        #expect(try await first(list.snapshots) { $0.count == 1 }.row(at: 0)?.id == new)
        await account.stop()
    }

    @Test func changesFlagsAndLabels() async throws {
        let server = try await LiveServer()
        let (from, to) = (try await server.makeLabel("From"), try await server.makeLabel("To"))
        let id = try await server.store([simple("Move me")], in: from)[0]
        let account = try server.account()
        let list = await account.openList(ListQuery(.label(from)))
        _ = try await first(list.snapshots) { $0.count == 1 }

        try await account.apply([.markRead(true), .setKeyword("a/b~c", true), .addLabel(to)], to: [id])
        let stored = try await server.backend().flags(for: [id])[id]
        // Stalwart adds keywords of its own, such as `$hasnoattachment`.
        #expect(stored?.keywords.isSuperset(of: ["$seen", "a/b~c"]) == true)
        #expect(stored?.labels == [from, to])

        try await account.apply([.markRead(false), .removeLabel(from)], to: [id])
        #expect(try await first(list.snapshots) { $0.isLoaded && $0.count == 0 }.row(at: 0) == nil)
        let moved = try await server.backend().flags(for: [id])[id]
        #expect(moved?.keywords.contains("$seen") == false && moved?.keywords.contains("a/b~c") == true)
        #expect(moved?.labels == [to])

        // JMAP requires every message to be in at least one mailbox.
        await #expect(throws: PartialFailure.self) { try await account.apply([.removeLabel(to)], to: [id]) }
        #expect(try await server.backend().flags(for: [id])[id]?.labels == [to])
    }

    @Test func groupsConversations() async throws {
        let server = try await LiveServer()
        let label = try await server.makeLabel("Threads")
        let parent = "<\(UUID().uuidString)@example.com>"
        let original = simple("Plan").replacing(/Message-ID: .*/, with: "Message-ID: \(parent)")
        let reply = simple("Re: Plan", headers: "In-Reply-To: \(parent)\nReferences: \(parent)\n")
        try await server.store([original], in: label)
        try await server.store([reply], in: label)
        let backend = try server.backend()
        #expect(try await backend.window(of: ListQuery(.label(label)), offset: 0, limit: 50).total == 1)
        let separate = ListQuery(.label(label), groupsConversations: false)
        #expect(try await backend.window(of: separate, offset: 0, limit: 50).total == 2)
    }

    @Test func readsBodiesAndAttachments() async throws {
        let server = try await LiveServer()
        let label = try await server.makeLabel("Content")
        let mixed = """
            From: =?UTF-8?Q?Zo=C3=AB?= <zoe@example.com>
            To: tester@bunkerli.test
            Subject: =?UTF-8?B?R3LDvMOfZSDwn5GL?=
            Date: Mon, 14 Dec 2026 10:00:00 +0100
            MIME-Version: 1.0
            Content-Type: multipart/mixed; boundary=outer

            --outer
            Content-Type: multipart/alternative; boundary=inner

            --inner
            Content-Type: text/plain; charset=iso-8859-1
            Content-Transfer-Encoding: quoted-printable

            caf=E9
            --inner
            Content-Type: text/html; charset=utf-8

            <p>café</p>
            --inner--
            --outer
            Content-Type: application/pdf; name="r.pdf"
            Content-Disposition: attachment; filename="r.pdf"
            Content-Transfer-Encoding: base64

            aGVsbG8=
            --outer--
            """
        let id = try await server.store([mixed], in: label)[0]
        let account = try server.account()
        let content = try await account.content(of: id)
        #expect(content.subject == "Grüße 👋")
        #expect(content.from == [MailAddress(name: "Zoë", email: "zoe@example.com")])
        #expect(content.text.trimmingCharacters(in: .whitespacesAndNewlines) == "café")
        #expect(content.html?.contains("<p>café</p>") == true)
        #expect(content.protection == .none && !content.isTruncated)
        #expect(content.sentAt == Date(timeIntervalSince1970: 1_797_238_800))
        let attachment = try #require(content.attachments.first)
        #expect(attachment.name == "r.pdf" && attachment.type == "application/pdf")
        #expect(try await account.download(attachment.id) == Data("hello".utf8))
        // Checking a signature needs the exact original bytes.
        let raw = try await account.download(try #require(content.raw))
        #expect(raw == Data(mixed.replacing("\n", with: "\r\n").utf8))
    }

    @Test(arguments: [
        ("multipart/encrypted; protocol=\"application/pgp-encrypted\"; boundary=b", MessageContent.Protection.openPGPEncrypted),
        ("multipart/signed; protocol=\"application/pgp-signature\"; micalg=pgp-sha256; boundary=b", .signed),
        ("application/pkcs7-mime; smime-type=enveloped-data; name=smime.p7m", .smime),
    ])
    func recognisesProtection(_ type: String, _ expected: MessageContent.Protection) async throws {
        let server = try await LiveServer()
        let label = try await server.makeLabel("Protected")
        let body = type.hasPrefix("multipart")
            ? "--b\nContent-Type: text/plain\n\none\n--b\nContent-Type: application/octet-stream\n\ntwo\n--b--" : "MIIB"
        let message = simple("Protected").replacing("text/plain; charset=utf-8", with: type)
            .replacing("Body of Protected", with: body)
        let id = try await server.store([message], in: label)[0]
        #expect(try await server.account().content(of: id).protection == expected)
    }

    @Test func searches() async throws {
        let server = try await LiveServer()
        let label = try await server.makeLabel("Search")
        let word = "zyx" + UUID().uuidString.prefix(6).lowercased()
        let ids = try await server.store([simple("Has \(word)"), simple("Other")], in: label)
        let backend = try server.backend()
        func find(_ filter: ListQuery.Filter) async throws -> [MessageID] {
            try await backend.window(of: ListQuery(.all([.label(label), filter])), offset: 0, limit: 50).ids
        }
        // The server indexes text shortly after storing it.
        while try await find(.text(word)).isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(try await find(.text(word)) == [ids[0]])
        #expect(try await find(.subject(word)) == [ids[0]])
        #expect(try await find(.body("Other")) == [ids[1]])
        #expect(try await find(.from("ada")).count == 2)
        #expect(try await find(.none([.subject(word)])) == [ids[1]])
        #expect(try await find(.any([.subject(word), .subject("Other")])).count == 2)
        #expect(try await find(.unread).count == 2)
        #expect(try await find(.flagged).isEmpty)
        #expect(try await find(.hasAttachment).isEmpty)
    }

    @Test func searchesWhatPeopleType() async throws {
        let server = try await LiveServer()
        let (label, hidden) = (try await server.makeLabel("Typed"), try await server.makeLabel("Hidden"))
        let word = "qwx" + UUID().uuidString.prefix(6).lowercased()
        let ids = try await server.store([simple("\(word) night train"), simple("\(word) train at night")], in: label)
        let hiddenIDs = try await server.store([simple("\(word) hidden")], in: hidden)
        let backend = try server.backend()
        func find(_ text: String, in place: LabelID? = nil, hiding: [LabelID] = []) async throws -> [MessageID] {
            let query = try #require(ListQuery.search(text, in: place, hiding: hiding))
            return try await backend.window(of: query, offset: 0, limit: 50).ids
        }
        while try await find(word).count < 3 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(try await Set(find(word, hiding: [hidden])) == Set(ids))
        #expect(try await find("subject:\(word)", in: hidden) == hiddenIDs)
        #expect(try await find("\(word) -hidden").count == 2)
        #expect(try await find("\(word) \"night train\"") == [ids[0]])
        #expect(try await find("\(word) train night").count == 2)
        print("Finds part of a word: \(try await !find(String(word.prefix(6))).isEmpty)")
    }

    @Test func startsFromDiskAndCatchesUp() async throws {
        let server = try await LiveServer()
        let label = try await server.makeLabel("Disk")
        let ids = try await server.store([simple("One"), simple("Two"), simple("Three")], in: label)
        let file = FileManager.default.temporaryDirectory.appending(path: "bunkerli-\(UUID().uuidString)")
        defer { try? EncryptedStore.delete(file) }
        let (key, query) = (MailCache.makeKey(), ListQuery(.label(label)))
        do {
            let cache = MailCache(file: file, key: key)
            let account = MailAccount(backend: try server.backend(), cache: cache)
            let list = await account.openList(query)
            _ = try await first(list.snapshots) { $0.count == 3 }
            _ = try await account.content(of: ids[1])
            try await account.sync()
            #expect(await cache.list(query) != nil)
        }
        _ = try await server.call("Email/set", ["destroy": [ids[1].rawValue], "update": [ids[0].rawValue: ["keywords/$seen": true]]])

        let cache = MailCache(file: file, key: key)
        let account = MailAccount(backend: try server.backend(), cache: cache)
        let clock = ContinuousClock(), start = clock.now
        let list = await account.openList(query)
        let saved = try await first(list.snapshots) { $0.isLoaded }
        print("First rows after \(clock.now - start)")
        #expect(saved.count == 3, "shown before the server is asked")
        let current = try await first(list.snapshots) { $0.count == 2 }
        #expect(current.row(at: 0)?.isUnread == false && current.row(at: 1)?.id == ids[2])
        #expect(await cache.content(of: ids[1]) == nil)
    }

    @Test func recoversFromAnUnusableSyncToken() async throws {
        let server = try await LiveServer()
        await #expect(throws: BackendError.cannotCalculateChanges) {
            try await server.backend().changes(since: SyncToken(rawValue: "xyz"))
        }
    }

    /// Checks that the server keeps messages exactly as they were, and describes them as we expect.
    @Test(arguments: [
        ("pgp-encrypted-signed.eml", MessageSecurity.Encryption.openPGP, MessageSecurity.Signature.valid(by: "noor@example.org")),
        ("pgp-inline.eml", .openPGP, .valid(by: "noor@example.org")), ("pgp-signed.eml", .none, .valid(by: "noor@example.org")),
        ("smime-signed.eml", .none, .untrusted("lena@example.com")), ("smime-signed-opaque.eml", .none, .untrusted("lena@example.com")),
        ("smime-encrypted-signed.eml", .smime, .untrusted("lena@example.com")), ("stalwart-smime-authenticated.eml", .smime, .none),
    ])
    func opensProtectedMail(_ name: String, _ encryption: MessageSecurity.Encryption, _ signature: MessageSecurity.Signature) async throws {
        func sample(_ name: String) throws -> Data {
            try Data(contentsOf: URL(filePath: #filePath).appending(path: "../../Samples/\(name)").standardized)
        }
        let server = try await LiveServer()
        let label = try await server.makeLabel("protected")
        let id = try await server.store([String(decoding: try sample(name), as: UTF8.self)], in: label)[0]
        let keys = KeyStore(storage: nil)
        for file in ["me.sec.asc", "noor.pub.asc", "me-no-password.p12"] { try await keys.importFile(try sample(file)) }
        let row = try #require(try await server.backend().rows(for: [id]).rows.first)
        let message = try await MessageOpener(account: try server.account(), keys: keys).open(row)
        #expect(message.security.encryption == encryption && message.security.signature == signature && message.security.problem == nil)
        #expect(String(decoding: message.document.html, as: UTF8.self).contains(/stone|old way|ferry|contract|boat/))
    }

    @Test func reportsAWrongPassword() async throws {
        let account = try await LiveServer().account(password: "wrong")
        await account.start()
        _ = try await first(account.status()) { $0 == .needsSignIn }

        let config = try await LiveServer().config
        let client = try JMAPClient(sessionURL: config.url, credentials: StaticCredential.bearer("expired"))
        await #expect(throws: JMAPError.unauthorized) { try await client.session() }
    }

    /// Uses both inboxes, so it says more after `scripts/test_server.py seed 20000`.
    @Test func showsTwoAccountsAsOneList() async throws {
        let server = try await LiveServer()
        let backends = [try server.backend(), try server.secondBackend()]
        let accounts = backends.enumerated().map { MailAccount(id: AccountID(rawValue: "\($0)"), backend: $1) }
        var inboxes: [ListQuery] = []
        for backend in backends {
            inboxes.append(ListQuery(.label(try #require(try await backend.labels().first { $0.role == .inbox }).id), groupsConversations: false))
        }
        for account in accounts { await account.start() }
        let list = CombinedList(zip(accounts, inboxes).map { .init(account: $0, query: $1) })
        var snapshots = await list.open().makeAsyncIterator()
        func next(where matches: (MessageListSnapshot) -> Bool) async throws -> MessageListSnapshot {
            while let snapshot = await snapshots.next() { if matches(snapshot) { return snapshot } }
            throw CancellationError()
        }
        var total = 0
        for (backend, inbox) in zip(backends, inboxes) { total += try await backend.window(of: inbox, offset: 0, limit: 1).total }
        _ = try await next { $0.count == total && $0.row(at: 0) != nil }
        for start in [0, 30, total / 3, total - 40, total / 2, 5] {
            let range = max(0, start)..<min(total, max(0, start) + 40)
            guard !range.isEmpty else { continue }
            await list.setVisible(range)
            let snapshot = try await next { snapshot in range.allSatisfy { snapshot.row(at: $0) != nil } }
            let dates = range.map { snapshot.row(at: $0)!.receivedAt }
            #expect(dates == dates.sorted(by: >))
            var newer = 0
            for (account, inbox) in zip(accounts, inboxes) { newer += try await account.count(of: inbox, since: dates[0].addingTimeInterval(1)) }
            let same = range.prefix { snapshot.row(at: $0)!.receivedAt == dates[0] }.count
            #expect(newer <= range.lowerBound && newer + 50 > range.lowerBound - same, "\(newer) messages are newer than the one at \(range.lowerBound)")
        }
        await list.close()
        for account in accounts { await account.stop() }
    }

    /// Delivers mail inside the test server to the alias, openly and as a hidden copy.
    @Test func junkAndEmptyingWork() async throws {
        let server = try await LiveServer(), backend = try server.backend(), account = MailAccount(backend: backend)
        let labels = LabelSnapshot(labels: try await backend.labels(), version: 1)
        let junk = try #require(labels.id(of: .junk)), trash = try #require(labels.id(of: .trash)), archive = try #require(labels.id(of: .archive))
        var ids: [MessageID] = []
        for n in 0..<3 { ids.append(try await backend.saveDraft(Data("From: a@bunkerli.test\r\nTo: b@bunkerli.test\r\nSubject: junk \(n)\r\n\r\nHi".utf8))) }
        for id in ids { try await backend.apply([.setKeyword(Keyword.draft, false)], to: [id]) }
        let inbox = try #require(labels.id(of: .inbox))
        func flags(_ id: MessageID) async throws -> MessageFlags {
            let all = try await backend.flags(for: [id])
            return try #require(all[id])
        }
        func perform(_ action: MessageAction, turnsOn: Bool, on id: MessageID) async throws {
            let now = try await flags(id)
            let changes = try #require(ListEdit(.action(action), turnsOn: turnsOn).changes(for: now, labels: labels))
            try await backend.apply(changes, to: [id])
        }
        try await perform(.junk, turnsOn: true, on: ids[0])
        var there = try await flags(ids[0])
        #expect(there.labels == [junk] && there.keywords.contains("$junk"))
        try await perform(.junk, turnsOn: false, on: ids[0])
        there = try await flags(ids[0])
        #expect(there.labels == [inbox] && there.keywords.contains("$notjunk") && !there.keywords.contains("$junk"))

        for id in ids { try await perform(.trash, turnsOn: true, on: id) }
        try await backend.apply([.addLabel(archive)], to: [ids[2]])
        try await account.empty(trash)
        #expect(try await backend.flags(for: ids).mapValues(\.labels) == [ids[2]: [archive]], "the others are gone for good")
        try await backend.delete([ids[2], ids[0]])  // One of them is gone already, which is fine.
    }

    @Test(.timeLimit(.minutes(2))) func readsTheAddressesOfAllMail() async throws {
        let server = try await LiveServer(), backend = try server.backend(), account = MailAccount(backend: backend)
        await account.setAliases(.init(), main: server.config.user, identities: try await backend.identities())
        let book = AddressBook(account: account, outbox: Outbox(backend: backend, account: account)), start = ContinuousClock.now
        await book.ready()
        let early = ContinuousClock.now - start
        await book.refresh()
        let count = await book.messageCount
        let hidden = try await backend.labels().filter { [.trash, .junk, .drafts].contains($0.role) }.map { ListQuery.Filter.label($0.id) }
        let all = try await backend.window(of: ListQuery(.none(hidden), groupsConversations: false), offset: 0, limit: 1).total
        #expect(abs(count - all) < 20, "other tests add and remove mail")
        print("All \(count) addresses after \(ContinuousClock.now - start), the first after \(early)")
        #expect(await !AddressBook.suggestions(for: "a", in: [book]).isEmpty)
    }

    /// From arriving at the server to the notification, also after the connection was replaced.
    @Test func newMailIsNoticedAtOnce() async throws {
        let server = try await LiveServer(), account = MailAccount(backend: try server.backend()), arrivals = Arrivals(account: account)
        let (found, report) = AsyncStream.makeStream(of: String.self)
        await account.start()
        let following = Task { await arrivals.follow { rows in rows.forEach { report.yield($0.subject) } } }
        let inbox = try #require(try await server.backend().labels().first { $0.role == .inbox }).id.rawValue
        _ = await account.openList(ListQuery(.label(LabelID(rawValue: inbox))))  // As in the app, where one is always open.
        try await Task.sleep(for: .seconds(2))
        var times: [Double] = [], ids: [String] = []
        for number in 0..<6 {
            if number == 4 {
                await account.wake()
                try await Task.sleep(for: .milliseconds(500))
            }
            let subject = "Now \(UUID())", start = ContinuousClock.now
            let result = try await server.call("Email/set", ["create": ["new": [
                "mailboxIds": [inbox: true], "subject": subject, "from": [["email": "ada@example.org"]],
                "bodyValues": ["1": ["value": "Hello"]], "textBody": [["partId": "1", "type": "text/plain"]],
            ]]])
            ids.append((result["created"] as! [String: [String: Any]])["new"]!["id"] as! String)
            for await name in found where name == subject { break }
            times.append((ContinuousClock.now - start) / .milliseconds(1))
            if number < 3 { try await Task.sleep(for: .seconds(1)) }
        }
        print("Noticed after \(times.map { Int($0) }) ms")
        #expect(times.max()! < 5_000)
        following.cancel()
        await account.stop()
        _ = try await server.call("Email/set", ["destroy": ids])
    }

    @Test func mailThroughAnAliasIsMarked() async throws {
        let server = try await LiveServer(), backend = try server.backend(), sending = try server.secondBackend()
        let sender = MailAccount(backend: sending), outbox = Outbox(backend: sending, account: sender, undoPeriod: 0)
        await sender.start()
        await outbox.start()
        for await list in await outbox.identities() where !list.isEmpty { break }
        let rules = AliasRules(main: server.config.user, identities: try await backend.identities(), settings: .init())
        let inbox = try #require(try await backend.labels().first { $0.role == .inbox }).id

        func deliver(_ change: Outbox.Change) async throws -> MessageRow {
            let subject = "Alias \(UUID())"
            let draft = await outbox.compose()
            for change in [change, .subject(subject), .text(at: 0, length: 0, with: "Hello")] { await outbox.apply(change, to: draft.id) }
            #expect(await outbox.send(draft.id))
            while true {
                let rows = try await backend.page(of: ListQuery(.label(inbox), groupsConversations: false), offset: 0, limit: 10).1.rows
                if let row = rows.first(where: { $0.subject == subject }) { return row }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        let open = try await deliver(.to("sales@bunkerli.test")), hidden = try await deliver(.bcc("sales@bunkerli.test")), direct = try await deliver(.to(server.config.user))
        #expect(rules.origin(of: open)?.alias == "sales@bunkerli.test")
        #expect(rules.origin(of: hidden)?.alias == "sales@bunkerli.test", "\(hidden.deliveredTo)")
        #expect(rules.origin(of: direct) == nil)
        // Both sides now know each other. That it also went to the main address makes it no secret.
        await sender.setAliases(.init(), main: server.config.user2, identities: try await sending.identities())
        let theirs = AddressBook(account: sender, outbox: outbox)
        await theirs.refresh()
        let found = await AddressBook.suggestions(for: "sales", in: [theirs]).first
        #expect(found?.person.address.email == "sales@bunkerli.test" && found?.person.sender?.email == server.config.user2)
        let (myOutbox, me, _, _) = try self.outbox(server)
        await me.setAliases(.init(), main: server.config.user, identities: try await backend.identities())
        let mine = AddressBook(account: me, outbox: myOutbox)
        await mine.refresh()
        let known = await AddressBook.decidesSender(among: [server.config.user2], in: [mine])
        let person = await AddressBook.suggestions(for: server.config.user2, in: [mine]).first?.person
        #expect(person?.knows == server.config.user && person?.isAlias == false && known == nil, "its outbox hasn't connected, so there's no address to write from")
        for row in [open, hidden, direct] { _ = try await server.call("Email/set", ["destroy": [row.id.rawValue]]) }
        await outbox.stop()
        await sender.stop()
    }

    @Test func showsWhoWroteForwardedAndEncryptedMail() async throws {
        let server = try await LiveServer(), label = try await server.makeLabel("Forwarded")
        func forwarded(_ domain: String) -> String {
            """
            Received: from relay.example by mail.bunkerli.test; Mon, 14 Dec 2026 10:00:00 +0100
            Authentication-Results: mail.bunkerli.test;
             dmarc=pass header.from=\(domain)
            From: "Ada Byron <ada@example.org> [via Relay]" <x1@mozmail.com>
            To: q7@mozmail.com
            Subject: Plans
            Content-Type: multipart/encrypted;
             protocol="application/pgp-encrypted"; boundary=b

            --b
            Content-Type: application/pgp-encrypted

            Version: 1
            --b--

            """
        }
        let ids = try await server.store([forwarded("mozmail.com"), forwarded("evil.example"), simple("Plain")], in: label)
        let rows = Dictionary(uniqueKeysWithValues: try await server.backend().rows(for: ids).rows.map { ($0.id, $0) })
        let origin = AliasRules(main: server.config.user).origin(of: rows[ids[0]]!)
        #expect(origin?.sender == MailAddress(name: "Ada Byron", email: "ada@example.org") && origin?.service == .firefox)
        #expect(rows[ids[1]]!.relay == nil && rows[ids[2]]!.relay == nil)
        #expect(ids.map { rows[$0]!.encryption } == [.openPGP, .openPGP, .none])
    }

    @Test func aliasesAreIdentities() async throws {
        let client = try await LiveServer().client()
        var request = JMAPRequest()
        let get = request.add(Get<Identity>(try await client.mailAccount()))
        let addresses = try await client.send(request).value(get).list.map(\.email)
        #expect(Set(addresses) == ["tester@bunkerli.test", "sales@bunkerli.test"])
    }

    @Test func listsStandardMailboxesAndSupportsLabels() async throws {
        let backend = try await LiveServer().backend()
        #expect(try await backend.features().supportsLabels)
        let labels = try await backend.labels()
        #expect(labels.compactMap(\.role).prefix(3) == [.inbox, .drafts, .sent])
        #expect(Set(labels.compactMap(\.role)).isSuperset(of: [.inbox, .drafts, .sent, .trash, .junk]))
    }

    // MARK: - Sending. Only to the server's own two addresses, so nothing leaves this Mac.

    /// Loses the answer to one request after the server has handled it.
    private final class LossyTransport: HTTPTransport {
        private let real = URLSessionTransport()
        private let method: Mutex<String?>
        init(losing method: String?) { self.method = Mutex(method) }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let answer = try await real.data(for: request)
            let isLost = method.withLock { method in
                guard let wanted = method, request.httpBody?.range(of: Data("\"\(wanted)\"".replacing("/", with: "\\/").utf8)) != nil else { return false }
                method = nil
                return true
            }
            if isLost { throw URLError(.networkConnectionLost) }
            return answer
        }
        func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, any Error>, HTTPURLResponse) {
            try await real.lines(for: request)
        }
        var hasLost: Bool { method.withLock { $0 == nil } }
    }

    private struct Found { let id: String, mailboxes: Set<String>, keywords: Set<String>, headers: [String: String], blob: String }

    private func find(_ subject: String, on server: LiveServer) async throws -> [Found] {
        let ids = try await server.call("Email/query", ["filter": ["subject": subject]])["ids"] as! [String]
        let list = try await server.call("Email/get", ["ids": ids, "properties": ["mailboxIds", "keywords", "headers", "blobId"]])["list"] as! [[String: Any]]
        return list.map { email in
            let headers = (email["headers"] as! [[String: String]]).map { ($0["name"]!, $0["value"]!.trimmingCharacters(in: .whitespaces)) }
            return Found(
                id: email["id"] as! String, mailboxes: Set((email["mailboxIds"] as! [String: Any]).keys),
                keywords: Set((email["keywords"] as! [String: Any]).keys), headers: Dictionary(headers) { $1 }, blob: email["blobId"] as! String)
        }
    }

    private func outbox(_ server: LiveServer, losing method: String? = nil, keys: KeyFinder? = nil) throws -> (Outbox, MailAccount, JMAPBackend, LossyTransport) {
        let transport = LossyTransport(losing: method)
        let backend = JMAPBackend(client: try JMAPClient(
            sessionURL: server.config.url, credentials: StaticCredential.basic(user: server.config.user, password: server.config.password),
            transport: transport))
        let account = MailAccount(backend: backend)
        return (Outbox(backend: backend, account: account, keys: keys, file: nil, key: nil, deliveryChecks: [.seconds(1), .seconds(2)]), account, backend, transport)
    }

    private func wait(until condition: () async throws -> Bool) async throws {
        while try await !condition() { try await Task.sleep(for: .milliseconds(50)) }
    }

    @Test(arguments: [nil, "Email/import", "EmailSubmission/set"])
    func sendsOnceWithFilesAndKeepsBccPrivate(losing method: String?) async throws {
        let server = try await LiveServer()
        let (outbox, account, backend, transport) = try outbox(server, losing: method)
        await outbox.start()
        await account.start()
        let identities = try await first(outbox.identities()) { $0.count == 2 }
        let roles = Dictionary(uniqueKeysWithValues: try await backend.labels().compactMap { label in label.role.map { ($0, label.id.rawValue) } })
        let word = "sending\(UUID().uuidString.prefix(8).lowercased())"
        let file = FileManager.default.temporaryDirectory.appending(path: "\(word) ünï.txt")
        let contents = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try contents.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let draft = await outbox.compose()
        await outbox.apply(.from(identities.first { $0.email.hasPrefix("tester") }!), to: draft.id)
        await outbox.apply(.to("Sälés <sales@bunkerli.test>"), to: draft.id)
        await outbox.apply(.bcc("tester@bunkerli.test"), to: draft.id)
        await outbox.apply(.subject("\(word) grüße"), to: draft.id)
        await outbox.apply(.text(at: 0, length: 0, with: "Grüße\n.\nFrom me 🎉"), to: draft.id)
        await outbox.attach([file], to: draft.id)
        #expect(await outbox.send(draft.id))

        // Both addresses belong to the same mailbox, and the server delivers only one copy there.
        try await wait { try await find(word, on: server).contains { $0.mailboxes == [roles[.inbox]!] } }
        try await wait { await outbox.unsentCount() == 0 }
        try await Task.sleep(for: .milliseconds(1500))
        #expect(method == nil || transport.hasLost)
        let all = try await find(word, on: server)
        let sent = all.filter { $0.mailboxes == [roles[.sent]!] }, received = all.filter { $0.mailboxes == [roles[.inbox]!] }
        #expect(all.count == 2 && sent.count == 1 && received.count == 1)
        #expect(sent.first?.keywords.contains("$draft") == false && sent.first?.headers["Bcc"] != nil)
        let copy = try #require(received.first)
        #expect(copy.headers["Bcc"] == nil && copy.headers["Message-ID"] == sent.first?.headers["Message-ID"])
        let content = try await backend.content(of: MessageID(rawValue: copy.id))
        #expect(content.subject == "\(word) grüße" && content.to == [.init(name: "Sälés", email: "sales@bunkerli.test")])
        #expect(content.text.replacing("\r\n", with: "\n").hasPrefix("Grüße\n.\nFrom me 🎉"))
        #expect(content.attachments.map(\.name) == [file.lastPathComponent.precomposedStringWithCanonicalMapping] || content.attachments.map(\.name) == [file.lastPathComponent])
        #expect(try await backend.download(content.attachments[0].id) == contents)

        // Answer it. Both addresses are the user's own, so it counts as a message they sent, and the
        // answer goes to the same recipient.
        let reply = await outbox.compose(.reply, ReadableMessage(content))
        #expect(reply.from?.email == "tester@bunkerli.test" && reply.to == "Sälés <sales@bunkerli.test>")
        #expect(await outbox.send(reply.id))
        try await wait { try await backend.flags(for: [MessageID(rawValue: copy.id)]).first?.value.keywords.contains("$answered") == true }
        let answer = try #require(try await find(word, on: server).first { $0.headers["In-Reply-To"] != nil })
        #expect(answer.headers["In-Reply-To"] == copy.headers["Message-ID"])

        await outbox.stop()
        await account.stop()
        try await wait { try await find(word, on: server).count == 4 }
        _ = try await server.call("Email/set", ["destroy": try await find(word, on: server).map(\.id)])
    }

    /// The server moves encrypted mail around without changing it, and never sees what it says.
    @Test func sendsEncryptedMailAndDrafts() async throws {
        let server = try await LiveServer(), store = KeyStore(storage: nil)
        for name in ["tester", "sales"] { try await store.makeKey(name: name, email: "\(name)@bunkerli.test") }
        let (outbox, account, backend, _) = try outbox(server, keys: KeyFinder(store: store, cache: nil, directory: nil))
        await outbox.start()
        await account.start()
        let identities = try await first(outbox.identities()) { $0.count == 2 }
        let roles = Dictionary(uniqueKeysWithValues: try await backend.labels().compactMap { label in label.role.map { ($0, label.id) } })
        let word = "hidden\(UUID().uuidString.prefix(8).lowercased())"
        func find(_ role: MailLabel.Role) async throws -> [ReadableMessage] {
            let ids = try await backend.window(of: ListQuery(.label(try #require(roles[role])), groupsConversations: false), offset: 0, limit: 10).ids
            var found: [ReadableMessage] = []
            for row in try await backend.rows(for: ids).rows where row.subject == "..." {
                let message = try await MessageOpener(account: account, keys: store).open(row)
                if message.subject == word { found.append(message) }
            }
            return found
        }

        let draft = await outbox.compose()
        await outbox.apply(.from(identities.first { $0.email.hasPrefix("tester") }!), to: draft.id)
        await outbox.apply(.to("sales@bunkerli.test"), to: draft.id)
        await outbox.apply(.subject(word), to: draft.id)
        await outbox.apply(.text(at: 0, length: 0, with: "Grüße\n.\nFrom me 🎉"), to: draft.id)
        _ = try await first(outbox.status(of: draft.id)) { $0.encryption == .encrypted(hidesSubject: true) }
        await outbox.close(draft.id)
        try await wait { try await find(.drafts).count == 1 }
        try await wait { await outbox.unsentCount() == 0 }
        let again = try #require(await outbox.edit(try await find(.drafts)[0]))
        #expect(again.to == "sales@bunkerli.test" && again.subject == word)
        #expect(await outbox.send(again.id))

        try await wait { try await find(.inbox).count == 1 }
        try await wait { await outbox.unsentCount() == 0 }
        let received = try await find(.inbox)[0], sent = try await find(.sent)
        #expect(sent.count == 1)
        #expect(try await find(.drafts).isEmpty)
        for message in [received] + sent {
            #expect(message.security == .init(encryption: .openPGP, encryptedBy: .sender, signature: .valid(by: "tester@bunkerli.test"), signedWith: .openPGP))
            #expect(message.content.text.replacing("\r\n", with: "\n").contains("Grüße\n.\nFrom me 🎉"))
        }
        let found = try await server.call("Email/query", ["filter": ["text": word]])["ids"] as! [String]
        #expect(found.isEmpty, "the server can't find it, because it can't read it")
        await outbox.stop()
        await account.stop()
        _ = try await server.call("Email/set", ["destroy": ([received] + sent).map(\.id.rawValue)])
    }

    @Test func reportsAnAddressThatDoesNotExist() async throws {
        let server = try await LiveServer()
        let (outbox, account, _, _) = try outbox(server)
        await outbox.start()
        await account.start()
        _ = try await first(outbox.identities()) { $0.count == 2 }
        let word = "refused\(UUID().uuidString.prefix(8).lowercased())"
        let draft = await outbox.compose()
        await outbox.apply(.to("nobody@bunkerli.test"), to: draft.id)
        await outbox.apply(.subject(word), to: draft.id)
        #expect(await outbox.send(draft.id))
        _ = try await first(outbox.snapshots()) { $0.items.first?.state == .undelivered(["nobody@bunkerli.test"]) }
        await outbox.stop()
        await account.stop()
        _ = try await server.call("Email/set", ["destroy": try await find(word, on: server).map(\.id)])
    }

    @Test func draftsAreReplacedAndThrownAway() async throws {
        let server = try await LiveServer()
        let (outbox, account, backend, _) = try outbox(server)
        await outbox.start()
        await account.start()
        _ = try await first(outbox.identities()) { $0.count == 2 }
        let word = "draft\(UUID().uuidString.prefix(8).lowercased())"
        let draft = await outbox.compose()
        await outbox.apply(.subject(word), to: draft.id)
        await outbox.apply(.bcc("sales@bunkerli.test"), to: draft.id)
        await outbox.close(draft.id)
        try await wait { await outbox.unsentCount() == 0 }
        try await wait { try await !find(word, on: server).isEmpty }  // It's indexed a moment later.
        let saved = try #require(try await find(word, on: server).first)
        #expect(saved.keywords.isSuperset(of: ["$draft", "$seen"]))

        let content = try await backend.content(of: MessageID(rawValue: saved.id))
        let again = try #require(await outbox.edit(ReadableMessage(content)))
        #expect(again.bcc == "sales@bunkerli.test" && again.subject == word)
        await outbox.apply(.text(at: 0, length: 0, with: "More "), to: again.id)
        await outbox.close(again.id)
        try await wait { await outbox.unsentCount() == 0 }
        try await wait { try await find(word, on: server).contains { $0.id != saved.id } }
        let replaced = try await find(word, on: server)
        #expect(replaced.count == 1)

        let last = try #require(await outbox.edit(ReadableMessage(try await backend.content(of: MessageID(rawValue: replaced[0].id)))))
        await outbox.discard(last.id)
        let trash = try #require(try await backend.labels().first { $0.role == .trash }?.id.rawValue)
        #expect(try await find(word, on: server).first?.mailboxes == [trash])
        await outbox.stop()
        await account.stop()
        _ = try await server.call("Email/set", ["destroy": [replaced[0].id]])
    }

    @Test func makesLabels() async throws {
        let server = try await LiveServer()
        let account = try server.account()
        let name = "Test made by Bunkerli Mail \(UUID().uuidString.prefix(8))"
        let id = try await account.createLabel(name)
        #expect(try await first(account.labels()) { $0.label(id) != nil }.label(id)?.name == name)
        await #expect(throws: BackendError.self) { try await account.createLabel(name) }
    }
}
