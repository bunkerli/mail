import Foundation
import JMAP
import MailCrypto
import Synchronization
import Testing
import TestSupport

@testable import MailEngine

private func sample(_ name: String) throws -> Data {
    try Data(contentsOf: URL(filePath: #filePath).appending(path: "../../Samples/\(name)").standardized)
}
private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

/// Publishes keys, and notes who was asked for.
private final class Directory: KeyDirectory {
    private let state = Mutex((keys: [String: Data](), asked: [String](), isDown: false, delay: Duration.zero))
    var asked: [String] { state.withLock { $0.asked } }
    func publish(_ key: Data?, for address: String) { state.withLock { $0.keys[address] = key } }
    func setDown(_ isDown: Bool) { state.withLock { $0.isDown = isDown } }
    func setDelay(_ delay: Duration) { state.withLock { $0.delay = delay } }

    func openPGPKey(for address: String) async throws -> Data? {
        let (key, isDown, delay) = state.withLock { s in
            s.asked.append(address)
            return (s.keys[address], s.isDown, s.delay)
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        if isDown { throw URLError(.timedOut) }
        return key
    }
}

/// Someone with a key of their own.
private struct Person {
    let email: String
    let secret: Data
    init(_ name: String) throws {
        email = "\(name.lowercased())@example.org"
        secret = try OpenPGP.makeKey(for: "\(name) <\(email)>")
    }
    var key: Data { get throws { try OpenPGP.exportPublic(secret) } }

    /// Reads a message as this person, checking signatures with `certificates`.
    func open(_ raw: Data, certificates: [Data] = [], from sender: String = "me@example.com") -> (part: MIMEPart?, security: MessageSecurity) {
        let keys = KeyStore.Material(pgpSecrets: [.init(key: secret, password: "")], pgpCertificates: certificates)
        var opening = Opening(keys: keys, senders: [sender], date: .now, anchors: nil)
        return (opening.run(MIMEPart(raw)), opening.security)
    }
}

/// The user's device, with a key of their own unless told otherwise.
private final class Device: Sendable {
    let server = FakeJMAPServer(messages: 3)
    let directory = Directory()
    let store = KeyStore(storage: nil)
    let finder: KeyFinder
    let account: MailAccount
    let outbox: Outbox

    init(keys files: [String] = ["me.sec.asc"]) async throws {
        server.addSendingLabels()
        for file in files { try await store.importFile(try sample(file)) }
        let client = try JMAPClient(
            sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let backend = JMAPBackend(client: client)
        account = MailAccount(backend: backend)
        finder = KeyFinder(store: store, cache: nil, directory: directory)
        outbox = Outbox(backend: backend, account: account, keys: finder, file: nil, key: nil, deliveryChecks: [.milliseconds(5)])
        await outbox.start()
        await account.start()
        for await list in await outbox.identities() where !list.isEmpty { break }
    }
    func stop() async {
        await outbox.stop()
        await account.stop()
    }
    func removeKey(of email: String) async throws {
        var keys = await store.summaries().makeAsyncIterator()
        for key in await keys.next() ?? [] where key.emails == [email] { try await store.remove(key.id) }
    }
    func write(to: String, cc: String = "", bcc: String = "", subject: String = "Secret plans", text: String = "Meet at noon") async -> UUID {
        let draft = await outbox.compose()
        for change in [Outbox.Change.to(to), .cc(cc), .bcc(bcc), .subject(subject), .text(at: 0, length: 0, with: text)] {
            await outbox.apply(change, to: draft.id)
        }
        return draft.id
    }
    func status(_ id: UUID, _ matches: (DraftStatus) -> Bool) async throws -> DraftStatus {
        for await status in await outbox.status(of: id) where matches(status) { return status }
        throw CancellationError()
    }
    func encryption(_ id: UUID) async throws -> EncryptionStatus { try await status(id) { $0.encryption != .undecided }.encryption }
    func sent(_ count: Int = 1) async throws -> Data {
        while server.sent.count < count { try await Task.sleep(for: .milliseconds(2)) }
        return server.sent[count - 1].raw
    }
    func drafts(_ count: Int = 1) async throws -> [(id: String, raw: Data)] {
        while server.messages(in: "drafts").count < count { try await Task.sleep(for: .milliseconds(2)) }
        return server.messages(in: "drafts")
    }
    func readable(_ raw: Data, from: String = "me@example.com") async throws -> ReadableMessage {
        let id = "x\(UUID().uuidString)"
        server.deliver(id, raw, from: from, type: MIMEPart(raw).type.value)
        let rows = try await JMAPBackend(client: JMAPClient(
            sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)).rows(for: [.init(rawValue: id)]).rows
        return try await MessageOpener(account: account, keys: store, finder: finder).open(try #require(rows.first))
    }
}

private func draft(to: String, cc: String = "", bcc: String = "", from: String = "me@example.com") -> Draft {
    var draft = Draft(from: MailIdentity(id: "i1", name: "Tess", email: from, signature: ""))
    (draft.to, draft.cc, draft.bcc) = (to, cc, bcc)
    return draft
}

@Suite(.timeLimit(.minutes(1))) struct FindingKeys {
    @Test func asksTheRecipientsOwnDomain() {
        // The example from the standard.
        let urls = WebKeyDirectory.urls(for: "Joe.Doe@Example.ORG").map(\.absoluteString)
        #expect(urls == [
            "https://openpgpkey.example.org/.well-known/openpgpkey/example.org/hu/iy9q119eutrkn8s1mk4r39qejnbu3n5q?l=Joe.Doe",
            "https://example.org/.well-known/openpgpkey/hu/iy9q119eutrkn8s1mk4r39qejnbu3n5q?l=Joe.Doe",
        ])
        #expect(WebKeyDirectory.urls(for: "a&b=c+d@example.org")[0].query(percentEncoded: true) == "l=a%26b%3Dc%2Bd")
        for address in ["me@localhost", "me@printer.local", "me@10.0.0.1", "me@router.lan", "me", "me@intranet"] {
            #expect(WebKeyDirectory.urls(for: address).isEmpty, "\(address)")
        }
    }

    @Test func onlyAMissingFirstServerLeadsToTheSecond() async throws {
        func ask(_ first: Result<Int, URLError>, _ second: Result<Int, URLError>) async throws -> (Data?, [String]) {
            let hosts = Mutex<[String]>([])
            let directory = WebKeyDirectory { request in
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil && request.url?.scheme == "https")
                let host = request.url!.host()!
                hosts.withLock { $0.append(host) }
                let status = try (host.hasPrefix("openpgpkey.") ? first : second).get()
                return (Data(host.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            let key = try await directory.openPGPKey(for: "ada@example.org")
            return (key, hosts.withLock { $0 })
        }
        let missing = Result<Int, URLError>.failure(URLError(.cannotFindHost))
        #expect(try await ask(.success(200), .success(200)) == (Data("openpgpkey.example.org".utf8), ["openpgpkey.example.org"]))
        #expect(try await ask(missing, .success(200)) == (Data("example.org".utf8), ["openpgpkey.example.org", "example.org"]))
        #expect(try await ask(.success(404), .success(200)).0 == nil)
        #expect(try await ask(.success(302), .success(200)).0 == nil, "redirects aren't followed")
        #expect(try await ask(missing, missing).0 == nil)
        await #expect(throws: URLError.self) { try await ask(.failure(URLError(.timedOut)), .success(200)) }
        await #expect(throws: URLError.self) { try await ask(.success(503), .success(200)) }
    }

    @Test func remembersAnswersAndSurvivesAnOutage() async throws {
        let ada = try Person("Ada"), directory = Directory(), clock = Mutex(Date.now)
        let store = KeyStore(storage: nil)
        try await store.importFile(try sample("me.sec.asc"))
        let finder = KeyFinder(store: store, cache: nil, directory: directory, now: { clock.withLock { $0 } })
        func plan() async -> Bool { await finder.plan(for: draft(to: "Ada <ADA@example.org>"), waitingUpTo: .seconds(5)).isEncrypted }
        func later(_ seconds: TimeInterval) { clock.withLock { $0 += seconds } }

        #expect(await !plan())
        directory.publish(try ada.key, for: ada.email)
        #expect(await !plan(), "asked just now")
        #expect(directory.asked == [ada.email])
        later(2 * 86_400)
        #expect(await plan())
        later(3 * 86_400)
        #expect(await plan())
        #expect(directory.asked.count == 2)
        // Someone who cuts the connection can't turn encryption off.
        later(5 * 86_400)
        directory.setDown(true)
        #expect(await plan())
        #expect(await plan())
        #expect(directory.asked.count == 3, "no need to ask again right away")
        // The owner can withdraw a key, though.
        later(3600)
        directory.setDown(false)
        directory.publish(nil, for: ada.email)
        #expect(await !plan())
    }

    @Test func stayOnDiskUntilSigningOut() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "bunkerli-test-\(UUID().uuidString).cache")
        defer { try? EncryptedStore.delete(file) }
        let key = MailCache.makeKey(), ada = try Person("Ada"), bob = try Person("Bob"), store = KeyStore(storage: nil)
        try await store.importFile(try sample("me.sec.asc"))
        func finder(_ cache: MailCache, _ directory: Directory?) -> KeyFinder { KeyFinder(store: store, cache: cache, directory: directory) }
        func isReady(_ cache: MailCache) async -> Bool {
            await finder(cache, nil).plan(for: draft(to: "\(ada.email), \(bob.email)"), waitingUpTo: nil).isEncrypted
        }
        let directory = Directory(), first = MailCache(file: file, key: key)
        for person in [ada, bob] { directory.publish(try person.key, for: person.email) }
        #expect(await finder(first, directory).plan(for: draft(to: "\(ada.email), \(bob.email)"), waitingUpTo: .seconds(5)).isEncrypted)
        #expect(await isReady(MailCache(file: file, key: key)), "after a restart")
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("ada@example"))
        await first.removeAll()
        #expect(await isReady(MailCache(file: file, key: key)), "after loading all mail again")
        await first.erase()
        #expect(await !isReady(MailCache(file: file, key: key)))
    }

    @Test func slowServersDontHoldAnyoneUp() async throws {
        let device = try await Device(), ada = try Person("Ada")
        device.directory.publish(try ada.key, for: ada.email)
        device.directory.setDelay(.milliseconds(300))
        let start = ContinuousClock.now
        #expect(await !device.finder.plan(for: draft(to: ada.email), waitingUpTo: .milliseconds(20)).isEncrypted)
        #expect(ContinuousClock.now - start < .milliseconds(250))
        // The answer still counts when it arrives.
        while await !device.finder.plan(for: draft(to: ada.email), waitingUpTo: nil).isEncrypted { try await Task.sleep(for: .milliseconds(5)) }
        #expect(device.directory.asked.count == 1)
        await device.stop()
    }

    @Test func ignoresKeysForSomeoneElse() async throws {
        let device = try await Device(), eve = try Person("Eve")
        device.directory.publish(try eve.key, for: "ada@example.org")
        device.directory.publish(Data("<html>Not found</html>".utf8), for: "bob@example.org")
        for address in ["ada@example.org", "bob@example.org"] {
            let plan = await device.finder.plan(for: draft(to: address), waitingUpTo: .seconds(5))
            #expect(plan.status(of: draft(to: address)) == .notEncrypted(.noKey(for: [address])))
        }
        await device.stop()
    }

    @Test func showsWhoHasAKeyAlsoWithoutOneOfOnesOwn() async throws {
        let device = try await Device(keys: ["noor.pub.asc"]), ada = try Person("Ada")
        device.directory.publish(try ada.key, for: ada.email)
        let id = await device.write(to: "Ada <ada@example.org>, bob@example.org, ADA@example.org", cc: "noor@example.org")
        let status = try await device.status(id) { $0.recipientKeys != nil }
        let keys = try #require(status.recipientKeys)
        #expect(keys.to.names == ["Ada"] && keys.to.missing == ["bob@example.org"] && keys.to.found == 1 && keys.to.total == 2)
        #expect(keys.cc.found == 1 && keys.cc.total == 1 && keys.bcc.total == 0)
        #expect(status.encryption == .notEncrypted(.noOwnKey))
        #expect(device.directory.asked.sorted() == ["ada@example.org", "bob@example.org"], "each once, and nobody whose key was added")

        // As soon as the user has a key too, it can be encrypted.
        await device.outbox.apply(.to("ada@example.org"), to: id)
        #expect(try await device.status(id) { $0.recipientKeys == nil }.encryption == .undecided, "nothing is claimed about new recipients")
        _ = try await device.status(id) { $0.recipientKeys?.to.total == 1 }
        try await device.store.importFile(try sample("me.sec.asc"))
        _ = try await device.status(id) { if case .encrypted = $0.encryption { true } else { false } }
        #expect(device.directory.asked.count == 2)
        await device.stop()
    }

    /// The window shouldn't show a key and at the same time say that there's none.
    @Test func aSlowAnswerStillCounts() async throws {
        let device = try await Device(), ada = try Person("Ada")
        device.directory.publish(try ada.key, for: ada.email)
        device.directory.setDelay(.seconds(7))
        let id = await device.write(to: ada.email)
        _ = try await device.status(id) { $0.encryption == .notEncrypted(.noKey(for: ["ada@example.org"])) }
        _ = try await device.status(id) { $0.recipientKeys?.to.found == 1 }
        _ = try await device.status(id) { $0.encryption == .encrypted(hidesSubject: true) }
        await device.stop()
    }

    @Test func sendingDoesNotWaitForKeysThatCannotBeUsed() async throws {
        let device = try await Device(keys: ["noor.pub.asc"])
        let plan = await device.finder.plan(for: draft(to: "noor@example.org, ada@example.org"), waitingUpTo: .seconds(5))
        #expect(plan.status(of: draft(to: "")) == .notEncrypted(.noOwnKey) && device.directory.asked.isEmpty)
        await device.stop()
    }

    @Test func addedKeysComeFirst() async throws {
        let device = try await Device(), old = try Person("Ada"), new = try Person("Ada")
        device.directory.publish(try old.key, for: old.email)
        try await device.store.importFile(try new.key)
        guard case .openPGP(let recipients, let hidden, _) = await device.finder.plan(for: draft(to: old.email), waitingUpTo: .seconds(5))
        else { Issue.record(); return }
        let first = try OpenPGP.readKeys(recipients[0], password: "")[0].fingerprint
        #expect(first == (try OpenPGP.readKeys(new.key, password: ""))[0].fingerprint)
        #expect(recipients.count == 2 && hidden.isEmpty && device.directory.asked.isEmpty)
        await device.stop()
    }

    @Test func needsOneKindThatEveryoneCanRead() async throws {
        let device = try await Device(keys: ["me.sec.asc", "me-no-password.p12", "noor.pub.asc"])
        let lena = try #require(try SMIME.verify(MIMEPart(try sample("smime-signed-opaque.eml")).decoded).certificates.first)
        try await device.store.importFile(lena)
        func status(_ draft: Draft) async -> EncryptionStatus { await device.finder.plan(for: draft, waitingUpTo: .seconds(5)).status(of: draft) }
        #expect(await status(draft(to: "noor@example.org")) == .encrypted(hidesSubject: true))
        #expect(await status(draft(to: "lena@example.com")) == .encrypted(hidesSubject: false))
        #expect(await status(draft(to: "lena@example.com", cc: "noor@example.org")) == .notEncrypted(.noCommonKind))
        #expect(await status(draft(to: "lena@example.com", bcc: "me@example.com")) == .notEncrypted(.hiddenRecipients))
        #expect(await status(draft(to: "lena@example.com", cc: "noor@example.org, x@example.org")) == .notEncrypted(.noKey(for: ["x@example.org"])))
        #expect(await status(draft(to: "")) == .undecided)
        #expect(await status(draft(to: "noor@example.org, nonsense")) == .undecided)
        await device.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct KeysInMail {
    private let received = ["from sender.test (unknown [172.17.0.1])\r\n\tby mail.bunkerli.test (Stalwart SMTP) with ESMTP id 4CD3;\r\n\tMon, 14 Dec 2026 14:42:17 +0000", "from x by y"].map { " " + $0 }
    private func results(_ dmarc: String, server: String = "mail.bunkerli.test", helo: String = "sender.test") -> String {
        " \(server);\r\n\tspf=none (\(server): no SPF records found for postmaster@\(helo)) smtp.helo=\(helo);\r\n\t\(dmarc)"
    }
    private func find(_ results: [String], from: String = "ada@example.org", addr: String = "ada@example.org", extra: String = "", copies: Int = 1) -> Data? {
        SenderKey.find(
            from: [.init(name: nil, email: from)],
            autocrypt: Array(repeating: " addr=\(addr); \(extra)keydata=\r\n S0VZ\r\n S0VZ", count: copies), results: results, received: received)
    }

    @Test func countsOnlyIfTheServerConfirmedTheSender() {
        let pass = "dmarc=pass header.from=example.org policy.dmarc=none"
        #expect(find([results(pass)]) == Data("KEYKEY".utf8))
        #expect(find([results("dkim=pass header.d=example.org;\r\n\tdmarc=pass (p=NONE dis=NONE) header.from=Example.org")], from: "Ada@Example.org") != nil)
        #expect(find([]) == nil)
        #expect(find([results("dmarc=none header.from=example.org policy.dmarc=none")]) == nil)
        #expect(find([results("dmarc=fail header.from=example.org")]) == nil)
        #expect(find([results("dmarc=pass header.from=evil.example")]) == nil, "confirms someone else")
        #expect(find([results("dmarc=pass header.from=example.org.evil.example")]) == nil)
        #expect(find([results(pass, server: "mail.evil.example")]) == nil, "checked by a stranger")
        #expect(find([results("dmarc=none header.from=example.org"), results(pass)]) == nil, "the second one came with the message")
        #expect(find([results("dmarc=fail header.from=example.org", helo: "x;dmarc=pass header.from=example.org")]) == nil, "slipped in by the sender")
        #expect(find([results("spf=pass (x; dmarc=pass header.from=example.org)")], from: "ada@example.net") == nil)
    }

    @Test func hasToBeTheSendersOnlyKey() {
        let good = [results("dmarc=pass header.from=example.org")]
        #expect(find(good, addr: "bob@example.org") == nil)
        #expect(find(good, copies: 2) == nil)
        #expect(find(good, extra: "prefer-encrypt=mutual; _note=x; ") != nil)
        #expect(find(good, extra: "critical=x; ") == nil)
        #expect(SenderKey.find(from: [], autocrypt: [], results: good, received: received) == nil)
        #expect(SenderKey.find(
            from: [.init(name: nil, email: "ada@example.org"), .init(name: nil, email: "bob@example.org")],
            autocrypt: [" addr=ada@example.org; keydata=S0VZ"], results: good, received: received) == nil)
    }

    @Test func laterMessagesReplaceItAndEarlierOnesDont() async throws {
        let device = try await Device(), old = try Person("Ada"), new = try Person("Ada")
        func message(_ key: Data?, _ date: Date) -> MessageContent {
            MessageContent(
                id: .init(rawValue: "m"), from: [.init(name: nil, email: "Ada@example.org")], to: [], cc: [], replyTo: [], subject: "", sentAt: date,
                text: "", html: nil, isTruncated: false, attachments: [], protection: .none, raw: nil, senderKey: key)
        }
        func current() async throws -> String? {
            guard case .openPGP(let recipients, _, _) = await device.finder.plan(for: draft(to: old.email), waitingUpTo: nil) else { return nil }
            return try OpenPGP.readKeys(recipients[0], password: "")[0].fingerprint
        }
        func fingerprint(_ person: Person) throws -> String { try OpenPGP.readKeys(person.key, password: "")[0].fingerprint }
        await device.finder.learn(from: message(nil, .now), certificate: nil)
        #expect(try await current() == nil)
        await device.finder.learn(from: message(try old.key, .now - 500), certificate: nil)
        #expect(try await current() == fingerprint(old))
        await device.finder.learn(from: message(try new.key, .now - 1000), certificate: nil)
        #expect(try await current() == fingerprint(old))
        await device.finder.learn(from: message(try new.key, .now - 100), certificate: nil)
        #expect(try await current() == fingerprint(new))
        // A wrong date in the future doesn't keep out the next key.
        await device.finder.learn(from: message(try old.key, .now + 9_999_999), certificate: nil)
        await device.finder.learn(from: message(try new.key, .now + 1), certificate: nil)
        #expect(try await current() == fingerprint(new))
        let eve = try Person("Eve")
        await device.finder.learn(from: message(try eve.key, .now), certificate: nil)
        #expect(try await current() == fingerprint(new), "a key with another address in it")
        await device.stop()
    }

    @Test func certificatesComeFromTrustedSignatures() async throws {
        let authority = try sample("authority.der")
        for (anchors, sender, isLearned) in [([authority], "lena@example.com", true), ([], "lena@example.com", false), ([authority], "boss@example.com", false)] {
            let device = try await Device(keys: ["me-no-password.p12"])
            device.server.deliver("smime", try sample("smime-signed.eml"), from: sender, type: "multipart/signed")
            let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: device.server)
            let row = try #require(try await JMAPBackend(client: client).rows(for: [.init(rawValue: "smime")]).rows.first)
            _ = try await MessageOpener(account: device.account, keys: device.store, finder: device.finder, anchors: anchors).open(row)
            #expect(await device.finder.plan(for: draft(to: "lena@example.com"), waitingUpTo: nil).isEncrypted == isLearned)
            #expect(await !device.finder.plan(for: draft(to: "boss@example.com"), waitingUpTo: nil).isEncrypted)
            await device.stop()
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct SendingEncrypted {
    @Test func onlyTheRecipientsAndTheUserCanReadIt() async throws {
        let device = try await Device(), ada = try Person("Ada"), bob = try Person("Bob"), eve = try Person("Eve")
        device.directory.publish(try ada.key, for: ada.email)
        device.directory.publish(try bob.key, for: bob.email)
        let id = await device.write(to: ada.email, bcc: bob.email)
        #expect(try await device.encryption(id) == .encrypted(hidesSubject: true))
        #expect(await device.outbox.send(id))
        let raw = try await device.sent()
        #expect(!text(raw).contains("noon") && !text(raw).contains("Secret") && text(raw).contains("\r\nSubject: ...\r\n"))
        #expect(!text(raw).replacing("\r\n", with: "").contains("\n"), "mail has CRLF line endings")

        let mine = try sample("me.pub.asc")
        for person in [ada, bob] {
            let (part, security) = person.open(raw, certificates: [mine])
            #expect(part?.text.contains("Meet at noon") == true && part?.header("subject") == "Secret plans")
            #expect(security == .init(encryption: .openPGP, encryptedBy: .sender, signature: .valid(by: "me@example.com"), signedWith: .openPGP))
        }
        #expect(eve.open(raw).security.problem == .noKey)
        // The message says whose key opens it, except for Bob's.
        guard case .openPGP(let named, let hidden, _) = await device.finder.plan(
            for: draft(to: ada.email, bcc: "\(bob.email), \(ada.email)"), waitingUpTo: nil) else { Issue.record(); return }
        func owners(_ keys: [Data]) throws -> [String] { try keys.flatMap { try OpenPGP.readKeys($0, password: "").flatMap(\.names) } }
        #expect(try owners(named) == ["Ada <ada@example.org>", "Me <me@example.com>"] && owners(hidden) == ["Bob <bob@example.org>"])
        let own = try await device.readable(raw)
        #expect(own.subject == "Secret plans" && own.security.signature == .valid(by: "me@example.com"))
        await device.stop()
    }

    @Test func filesAreInside() async throws {
        let ada = try Person("Ada")
        var draft = draft(to: ada.email)
        (draft.subject, draft.text) = ("Überraschung", "Grüße")
        let file = OutgoingMessage.File(name: "tides.txt", type: "text/plain", data: Data("High water".utf8))
        let raw = try await OutgoingMessage.make(
            draft, files: [file], messageID: "a@b", date: .now, protection: .openPGP(recipients: [ada.key], hidden: [], signer: nil))
        #expect(!text(raw).contains("tides"))
        let (part, security) = ada.open(raw)
        let contents = MIMEContents(try #require(part), limit: 1 << 20)
        #expect(contents.attachments.map(\.fileName) == ["tides.txt"] && contents.attachments[0].decoded == file.data && contents.text.contains("Grüße"))
        #expect(part?.type.parameters["protected-headers"] == "v1" && part?.header("subject").map(EncodedWords.decode) == "Überraschung")
        #expect(security.signature == .none)
    }

    @Test func oneMissingKeyMeansNotEncrypted() async throws {
        let device = try await Device(), ada = try Person("Ada")
        device.directory.publish(try ada.key, for: ada.email)
        let id = await device.write(to: ada.email, cc: "bob@example.org")
        #expect(try await device.encryption(id) == .notEncrypted(.noKey(for: ["bob@example.org"])))
        #expect(await device.outbox.send(id), "never a reason to hold it back")
        let raw = text(try await device.sent())
        #expect(raw.contains("Meet at noon") && raw.contains("Subject: Secret plans"))
        // Everyone gets the user's key, so that they can encrypt their answer.
        let header = try #require(raw.firstRange(of: "Autocrypt: "))
        let value = String(raw[header.upperBound...]).components(separatedBy: "\r\nMIME-Version")[0]
        let key = try #require(SenderKey.find(
            from: [.init(name: nil, email: "me@example.com")], autocrypt: [value], results: [" mx.x; dmarc=pass header.from=example.com"],
            received: [" from a by mx.x; now"]))
        let read = try OpenPGP.readKeys(key, password: "")
        #expect(OpenPGP.canEncrypt(to: key) && !read[0].isSecret)
        #expect(raw.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 998 })
        await device.stop()
    }

    @Test func statusFollowsTheRecipients() async throws {
        let device = try await Device(), ada = try Person("Ada")
        let id = await device.write(to: ada.email)
        #expect(try await device.encryption(id) == .notEncrypted(.noKey(for: [ada.email])))
        // Adding a key while writing is enough.
        try await device.store.importFile(try ada.key)
        _ = try await device.status(id) { $0.encryption == .encrypted(hidesSubject: true) }
        await device.outbox.apply(.cc("bob@example.org"), to: id)
        #expect(try await device.status(id) { _ in true }.encryption == .undecided, "nothing is claimed until it's known")
        #expect(try await device.encryption(id) == .notEncrypted(.noKey(for: ["bob@example.org"])))
        await device.stop()
    }

    @Test func neverDoesLessThanTheWindowSaid() async throws {
        let device = try await Device(), ada = try Person("Ada")
        try await device.store.importFile(try ada.key)
        let id = await device.write(to: ada.email)
        #expect(try await device.encryption(id) == .encrypted(hidesSubject: true))
        // The key goes away after the window said "Encrypted", but before the status could change.
        await device.outbox.stop()
        try await device.removeKey(of: ada.email)
        #expect(await !device.outbox.send(id))
        #expect(try await device.status(id) { _ in true }.problem == .cantEncrypt(.noKey(for: [ada.email])))
        #expect(device.server.sent.isEmpty)
        // Now the window says so, and sending it is the user's choice.
        await device.outbox.start()
        #expect(try await device.encryption(id) == .notEncrypted(.noKey(for: [ada.email])))
        #expect(await device.outbox.send(id))
        #expect(text(try await device.sent()).contains("Meet at noon"))
        await device.stop()
    }

    @Test func aPromiseHoldsInTheOutbox() async throws {
        let device = try await Device(), ada = try Person("Ada")
        try await device.store.importFile(try ada.key)
        let id = await device.write(to: ada.email)
        await device.outbox.stop()  // Nothing is delivered for now.
        #expect(await device.outbox.send(id))
        try await device.removeKey(of: ada.email)
        await device.outbox.start()
        await device.outbox.retry(id)
        for await snapshot in await device.outbox.snapshots() {
            if snapshot.items.first?.state == .failed("cantEncrypt", wasSending: true) { break }
            if snapshot.items.isEmpty { Issue.record("it went out"); break }
        }
        #expect(device.server.sent.isEmpty && device.server.messages(in: "drafts").isEmpty)
        await device.stop()
    }

    @Test func draftsAreReadableOnlyByTheUser() async throws {
        let device = try await Device(), ada = try Person("Ada")
        device.directory.publish(try ada.key, for: ada.email)
        let id = await device.write(to: ada.email)
        _ = try await device.encryption(id)
        await device.outbox.close(id)
        let saved = try await device.drafts()[0]
        #expect(!text(saved.raw).contains("noon") && !text(saved.raw).contains("Secret") && !text(saved.raw).contains("Autocrypt"))
        #expect(ada.open(saved.raw).security.problem == .noKey, "it isn't sent yet")

        let opened = try await device.readable(saved.raw)
        let again = try #require(await device.outbox.edit(opened))
        #expect(again.subject == "Secret plans" && again.text.contains("Meet at noon") && again.needsEncryption)
        await device.outbox.apply(.to(ada.email), to: again.id)
        #expect(await device.outbox.send(again.id))
        #expect(ada.open(try await device.sent()).part?.text.contains("Meet at noon") == true)

        let plain = await device.write(to: "bob@example.org")
        _ = try await device.encryption(plain)
        await device.outbox.close(plain)
        while !device.server.messages(in: "drafts").contains(where: { text($0.raw).contains("Meet at noon") }) { try await Task.sleep(for: .milliseconds(2)) }
        await device.stop()
    }

    @Test func worksWithSMIME() async throws {
        let device = try await Device(keys: ["me-no-password.p12"])
        // The user writes to themselves, as it takes the private key to check the result.
        let id = await device.write(to: "me@example.com")
        #expect(try await device.encryption(id) == .encrypted(hidesSubject: false))
        #expect(await device.outbox.send(id))
        let raw = try await device.sent()
        #expect(!text(raw).contains("noon") && text(raw).contains("Subject: Secret plans") && !text(raw).contains("Autocrypt"))
        let opened = try await device.readable(raw)
        #expect(opened.security.encryption == .smime && opened.security.signature == .untrusted("me@example.com"), "signed, by an authority unknown here")
        #expect(text(opened.document.html).contains("Meet at noon"))
        await device.stop()
    }

    #if os(macOS)
    /// Other people's programs have to be able to read it, so ask one that isn't ours.
    @Test func opensslReadsOurSMIME() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bunkerli-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func openssl(_ arguments: String...) throws -> Data {
            let process = Process(), output = Pipe()
            process.executableURL = URL(filePath: "/usr/bin/openssl")
            process.arguments = arguments
            process.currentDirectoryURL = folder
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0, "openssl \(arguments[0]) \(arguments[1])")
            return data
        }
        // A made-up key from the samples.
        let file = try sample("me-no-password.p12"), identity = try SMIME.readIdentity(file, password: "")
        try file.write(to: folder.appending(path: "me.p12"))
        try openssl("pkcs12", "-in", "me.p12", "-nodes", "-passin", "pass:").write(to: folder.appending(path: "me.pem"))
        try openssl("x509", "-inform", "der", "-in", URL(filePath: #filePath).appending(path: "../../Samples/authority.der").standardized.path)
            .write(to: folder.appending(path: "ca.pem"))

        var draft = draft(to: "me@example.com")
        (draft.subject, draft.text) = ("Plans", "Meet at noon, Grüße")
        let raw = try await OutgoingMessage.make(
            draft, files: [.init(name: "a.txt", type: "text/plain", data: Data("tides".utf8))], messageID: "a@b", date: .now,
            protection: .smime(recipients: [identity.certificate], signer: identity))
        try raw.write(to: folder.appending(path: "message.eml"))
        try openssl("cms", "-decrypt", "-in", "message.eml", "-recip", "me.pem").write(to: folder.appending(path: "signed.eml"))
        let inner = try openssl("cms", "-verify", "-in", "signed.eml", "-CAfile", "ca.pem", "-purpose", "any")
        let contents = MIMEContents(MIMEPart(inner), limit: 1 << 20)
        #expect(contents.text.contains("Meet at noon, Grüße") && contents.attachments.map(\.fileName) == ["a.txt"])
    }
    #endif

    @Test func encryptedFilesNeedMoreRoom() async throws {
        let device = try await Device(), ada = try Person("Ada")
        try await device.store.importFile(try ada.key)
        // Let it learn the server's limit of 50 MB first.
        let file = FileManager.default.temporaryDirectory.appending(path: "bunkerli-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let limit = try await device.account.features().maxMessageBytes
        FileManager.default.createFile(atPath: file.path, contents: nil)
        try FileHandle(forWritingTo: file).truncate(atOffset: UInt64(limit / 100 * 65))
        let id = await device.write(to: ada.email)
        await device.outbox.attach([file], to: id)
        #expect(try await device.status(id) { !$0.isAddingFiles }.problem == nil)
        #expect(await !device.outbox.send(id))
        #expect(try await device.status(id) { _ in true }.problem == .tooLarge)
        await device.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct AnsweringEncrypted {
    private func message(
        _ signature: MessageSecurity.Signature = .valid(by: "ada@example.org"), replyTo: [String] = [], _ change: (inout MessageSecurity) -> Void = { _ in }
    ) -> ReadableMessage {
        var security = MessageSecurity(encryption: .openPGP, signature: signature)
        change(&security)
        return ReadableMessage(MessageContent(
            id: .init(rawValue: "m1"), from: [.init(name: nil, email: "ada@example.org")], to: [.init(name: nil, email: "me@example.com")], cc: [],
            replyTo: replyTo.map { .init(name: nil, email: $0) }, subject: "Hidden plans", sentAt: nil, text: "Hidden text", html: nil, isTruncated: false,
            attachments: [], protection: .openPGPEncrypted, raw: nil), security: security, outerSubject: "...")
    }

    @Test func quotesOnlyInAnEncryptedAnswer() async throws {
        let device = try await Device(), ada = try Person("Ada")
        let without = await device.outbox.compose(.reply, message())
        #expect(without.leavesOutOriginal && !without.text.contains("Hidden") && without.subject == "Re: ...")

        try await device.store.importFile(try ada.key)
        let with = await device.outbox.compose(.reply, message())
        #expect(with.needsEncryption && with.text.contains("> Hidden text") && with.subject == "Re: Hidden plans" && !with.leavesOutOriginal)
        // With someone who has no key, it can't go out at all.
        await device.outbox.apply(.cc("bob@example.org"), to: with.id)
        #expect(await !device.outbox.send(with.id))
        #expect(try await device.status(with.id) { _ in true }.problem == .cantEncrypt(.noKey(for: ["bob@example.org"])))
        #expect(await !device.outbox.send(with.id), "not the second time either")
        // Nor does the draft leave here readable.
        await device.outbox.close(with.id)
        #expect(!text(try await device.drafts()[0].raw).contains("Hidden"))
        #expect(device.server.sent.isEmpty)
        await device.stop()
    }

    @Test func doesntDecryptMailForStrangers() async throws {
        let device = try await Device(), ada = try Person("Ada"), eve = try Person("Eve")
        for person in [ada, eve] { try await device.store.importFile(try person.key) }
        func quotes(_ message: ReadableMessage) async -> Bool { await device.outbox.compose(.reply, message).text.contains("Hidden") }
        #expect(await quotes(message()))
        #expect(await quotes(message(.none)))
        #expect(await quotes(message(replyTo: ["ADA@example.org"])))
        #expect(await !quotes(message(.otherSigner("bob@example.org"))), "perhaps stolen, and sent on to be decrypted")
        #expect(await !quotes(message(.changed)))
        #expect(await !quotes(message(replyTo: ["eve@example.org"])), "the answer would go to someone else")
        #expect(await !quotes(message(.none) { $0.allowsRemoteContent = false }), "someone may have added to it")
        #expect(await !quotes(message { $0.problem = .noKey }))
        await device.stop()
    }

    @Test func passesOnOnlyEncrypted() async throws {
        let device = try await Device(), ada = try Person("Ada"), raw = try sample("pgp-encrypted-signed.eml")
        let original = try await device.readable(raw, from: "noor@example.org")
        let draft = await device.outbox.compose(.forward, original)
        #expect(draft.needsEncryption && draft.text.contains("third stone") && draft.subject == "Fwd: Keys for the harbour hüt")
        _ = try await device.status(draft.id) { !$0.isAddingFiles && $0.attachments.map(\.name) == ["tides.txt"] }
        await device.outbox.apply(.to(ada.email), to: draft.id)
        #expect(await !device.outbox.send(draft.id))
        try await device.store.importFile(try ada.key)
        #expect(await device.outbox.send(draft.id))
        let sent = try await device.sent()
        #expect(!text(sent).contains("stone") && !text(sent).contains("harbour"))
        let part = try #require(ada.open(sent).part)
        #expect(MIMEContents(part, limit: 1 << 20).attachments.map(\.fileName) == ["tides.txt"])
        await device.stop()
    }
}

@Suite struct MakingAndKeepingKeys {
    @Test func aNewKeyWorksRightAway() async throws {
        let store = KeyStore(storage: nil)
        try await store.makeKey(name: "Tess <script> \"T\"\n", email: "Me@Example.com")
        var keys = await store.summaries().makeAsyncIterator()
        let key = try #require(await keys.next()?.first)
        #expect(key.kind == .openPGPSecret && key.emails == ["me@example.com"] && key.name == "Tess script T <Me@example.com>" || key.name.hasPrefix("Tess script T"))
        let own = await store.own(for: "me@example.com")
        #expect(own.openPGP != nil && own.openPGPSigner != nil && own.smime == nil)
        let other = await store.own(for: "sales@example.com")
        #expect(other.openPGP != nil && other.openPGPSigner == nil, "reads a copy, but doesn't sign as someone else")
        await #expect(throws: KeyStore.ImportProblem.unreadable) { try await store.makeKey(name: "x", email: "nonsense") }

        let backup = try await store.exportSecret(key.id, password: "long password")
        let elsewhere = KeyStore(storage: nil)
        await #expect(throws: KeyStore.ImportProblem.needsPassword) { try await elsewhere.importFile(backup) }
        try await elsewhere.importFile(backup, password: "long password")
        #expect(await elsewhere.own(for: "me@example.com").openPGPSigner != nil)
        // The public half doesn't replace the secret one.
        let publicHalf = try await store.exportPublic(key.id)
        #expect(!text(publicHalf).contains("PRIVATE"))
        try await elsewhere.importFile(publicHalf)
        #expect(await elsewhere.own(for: "me@example.com").openPGPSigner != nil)
    }

    @Test func readsCertificatesOfOthers() async throws {
        let store = KeyStore(storage: nil)
        try await store.importFile(try sample("me.pem"))
        #expect(await store.certificates(for: "ME@example.com").smime != nil)
        #expect(await store.own(for: "me@example.com").smime == nil)
        try await store.importFile(try sample("me-no-password.p12"))
        #expect(await store.own(for: "me@example.com").smime != nil)
        try await store.importFile(try sample("me.pem"))
        #expect(await store.own(for: "me@example.com").smime != nil, "the private key stays")
    }

    @Test func keysAndDraftsFromOlderVersionsStillOpen() throws {
        var old = draft(to: "ada@example.org")
        old.text = "Unsent"
        let encoded = try PropertyListEncoder().encode(old)
        var values = try #require(try PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        #expect(values.removeValue(forKey: "needsEncryption") != nil && values.removeValue(forKey: "hidesSubject") != nil)
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        #expect(try PropertyListDecoder().decode(Draft.self, from: data) == old)
    }
}
