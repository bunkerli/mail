import CryptoKit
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

/// A mailbox holding sample mail, and someone who reads it.
private struct Reader {
    let server = FakeJMAPServer()
    let keys: KeyStore
    let account: MailAccount

    init(keys files: [String] = ["me.sec.asc", "noor.pub.asc", "me-no-password.p12"], cache: MailCache? = nil) async throws {
        keys = KeyStore(storage: nil)
        for file in files { try await keys.importFile(try sample(file)) }
        let client = try JMAPClient(
            sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        account = MailAccount(backend: JMAPBackend(client: client), cache: cache)
    }

    func open(
        _ name: String, from: String? = nil, trusting anchors: [Data]? = nil, changing change: (inout String) -> Void = { _ in }
    ) async throws -> ReadableMessage {
        var text = String(decoding: try sample(name), as: UTF8.self)
        change(&text)
        return try await openText(text, from: from ?? (name.hasPrefix("pgp") ? "noor@example.org" : "Lena@Example.com"), trusting: anchors)
    }

    func openText(_ message: String, from: String, trusting anchors: [Data]? = nil) async throws -> ReadableMessage {
        let parsed = MIMEPart(Data(message.utf8))
        let id = "m\(UUID().uuidString)"
        server.deliver(
            id, Data(message.utf8), from: from, type: parsed.type.value, text: parsed.type.value == "text/plain" ? parsed.text : "")
        let row = try #require(try await JMAPBackend.rows(of: server, id).first)
        return try await MessageOpener(account: account, keys: keys, anchors: anchors).open(row)
    }
}

extension JMAPBackend {
    fileprivate static func rows(of server: FakeJMAPServer, _ id: String) async throws -> [MessageRow] {
        let client = try JMAPClient(
            sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        return try await JMAPBackend(client: client).rows(for: [MessageID(rawValue: id)]).rows
    }
}

extension ReadableMessage { fileprivate var page: String { String(decoding: document.html, as: UTF8.self) } }

@Suite(.timeLimit(.minutes(1))) struct OpenPGPMail {
    @Test func opensAnEncryptedMessageWithItsHiddenSubjectAndFile() async throws {
        let message = try await Reader().open("pgp-encrypted-signed.eml")
        #expect(message.security == .init(
            encryption: .openPGP, encryptedBy: .sender, signature: .valid(by: "noor@example.org"), signedWith: .openPGP))
        #expect(message.subject == "Keys for the harbour hüt")
        #expect(message.page.contains("next to the café.") && message.document.hasRemoteContent)
        let file = try #require(message.attachments.first)
        #expect(message.attachments.count == 1 && file.name == "tides.txt" && file.size == 19)
        #expect(await message.localData(of: file) == Data("High water at noon\n".utf8))
    }

    @Test func opensOtherKinds() async throws {
        let reader = try await Reader()
        let unsigned = try await reader.open("pgp-encrypted.eml")
        #expect(unsigned.security.encryption == .openPGP && unsigned.security.signature == .none && unsigned.page.contains("Nobody signed this."))
        let inline = try await reader.open("pgp-inline.eml")
        #expect(inline.security == .init(
            encryption: .openPGP, encryptedBy: .sender, signature: .valid(by: "noor@example.org"), signedWith: .openPGP))
        #expect(inline.page.contains("Sent the old way."))
        // Text around the encrypted part could come from someone else, so nothing is decrypted.
        let mixed = try await reader.open("pgp-inline.eml") { $0 += "\r\nP.S. Hello" }
        #expect(mixed.security == .init() && !mixed.page.contains("Sent the old way."))
    }

    @Test func showsOnlyTheOuterHeaders() async throws {
        let reader = try await Reader()
        let message = try await reader.open("pgp-encrypted-signed.eml")
        let headers = try await reader.account.headers(of: message.id)
        #expect(headers.hasPrefix("From: Noor Haddad <noor@example.org>\nTo: me@example.com\nSubject: ...\n"))
        #expect(!headers.contains("harbour") && !headers.contains("PGP MESSAGE") && !headers.contains("\r"))
        let long = HeaderText.make(String(repeating: "X-Junk: 123456789\r\n", count: 10_000))
        #expect(long.utf8.count < HeaderText.maxBytes + 10 && long.hasSuffix("\n…") && !long.contains("\r"))
    }

    @Test func saysWhyAMessageStaysClosed() async throws {
        let other = try await Reader().open("pgp-other-key.eml")
        #expect(other.security == .init(encryption: .openPGP, problem: .noKey))
        #expect(try await Reader(keys: []).open("pgp-encrypted.eml").security.problem == .noKey)
        let damaged = try await Reader().open("pgp-encrypted.eml") { text in
            // Replace four characters in the middle of the encrypted data.
            let start = text.range(of: "BEGIN PGP MESSAGE-----\r\n\r\n")!.upperBound
            let target = text.index(start, offsetBy: 200)
            text.replaceSubrange(target..<text.index(target, offsetBy: 4), with: text[target] == "A" ? "BBBB" : "AAAA")
        }
        #expect(damaged.security == .init(encryption: .openPGP, problem: .damaged))
    }

    @Test func checksSignaturesOnReadableMail() async throws {
        let reader = try await Reader()
        let signed = try await reader.open("pgp-signed.eml")
        #expect(signed.security == .init(signature: .valid(by: "noor@example.org"), signedWith: .openPGP))
        #expect(signed.page.contains("The ferry leaves at 7:40, not at 8.") && signed.attachments.isEmpty)

        let changed = try await reader.open("pgp-signed.eml") { $0 = $0.replacing("7:40", with: "9:40") }
        #expect(changed.security.signature == .changed && changed.page.contains("9:40"))
        let posing = try await reader.open("pgp-signed.eml", from: "boss@example.org")
        #expect(posing.security.signature == .otherSigner("noor@example.org"))
        let unknown = try await Reader(keys: []).open("pgp-signed.eml")
        #expect(unknown.security.signature == .unknownSigner)
        // Some servers store mail with other line endings.
        let unix = try await reader.open("pgp-signed.eml") { $0 = $0.replacing("\r\n", with: "\n") }
        #expect(unix.security.signature == .valid(by: "noor@example.org"))
    }

    @Test func showsOnlyWhatWasSigned() async throws {
        let message = try await Reader().open("pgp-signed.eml") { text in
            text = text.replacing("--signed--", with: "--signed\r\nContent-Type: text/plain\r\n\r\nAlso send money.\r\n--signed--")
        }
        #expect(message.security.signature == .valid(by: "noor@example.org"))
        #expect(!message.page.contains("money") && message.attachments.isEmpty)
    }

    /// Someone who intercepted a message wraps it in HTML of their own, so that loading the picture
    /// would send them the text (the "EFAIL" attack).
    @Test func neverMixesDecryptedTextWithSomeoneElses() async throws {
        let original = String(decoding: try sample("pgp-encrypted.eml"), as: UTF8.self)
        let encrypted = original[original.range(of: "Content-Type: multipart/encrypted")!.lowerBound...]
        let wrapped = "From: noor@example.org\r\nContent-Type: multipart/mixed; boundary=evil\r\n\r\n--evil\r\nContent-Type: text/html\r\n\r\n"
            + "<img src=\"https://evil.example/\r\n--evil\r\n\(encrypted)\r\n--evil\r\nContent-Type: text/html\r\n\r\n\">\r\n--evil--\r\n"
        let message = try await Reader().openText(wrapped, from: "noor@example.org")
        #expect(message.security.encryption == .none && !message.page.contains("Nobody signed this."))
    }
}

/// Mail that Stalwart encrypted on arrival, with software unrelated to ours.
@Suite(.timeLimit(.minutes(1))) struct MailEncryptedByTheServer {
    @Test(arguments: ["pgp", "pgp-authenticated", "smime", "smime-authenticated"])
    func opens(_ kind: String) async throws {
        let message = try await Reader().open("stalwart-\(kind).eml", from: "mira@example.com") { _ in }
        #expect(message.security == .init(
            encryption: kind.hasPrefix("pgp") ? .openPGP : .smime, encryptedBy: kind.hasPrefix("pgp") ? .server : nil,
            allowsRemoteContent: kind != "smime"))
        #expect(message.page.contains("<p>The boat is free on <b>Saturday</b>. Café first?</p>"))
        #expect(message.document.hasRemoteContent == (kind != "smime"))
        let file = try #require(message.attachments.first)
        #expect(file.name == "list.txt")
        #expect(await message.localData(of: file) == Data("rope".utf8))
    }
}

/// Whether a message was encrypted before it was sent, or only when it arrived.
@Suite(.timeLimit(.minutes(1))) struct WhoEncryptedIt {
    private static let received = "Received: from a.example (a.example [192.0.2.1])\r\n\tby mx.me.example with ESMTPS; Mon, 14 Dec 2026 09:30:00 +0000\r\n"

    /// The header that a sender's mail server adds. The rest of the signature doesn't matter here.
    private func dkim(_ body: String, domain: String = "example.com", way: String = "relaxed", extra: String = "") -> String {
        let hash = Data(SHA256.hash(data: EncryptionSource.canonicalBody(MIMEPart.Bytes(body.utf8), isRelaxed: way == "relaxed")))
        return "DKIM-Signature: v=1; a=rsa-sha256; c=relaxed/\(way); d=\(domain); s=s1;\(extra)\r\n\th=from:to;\r\n\tbh=\(hash.base64EncodedString()); b=AAAA\r\n"
    }
    private func checked(_ result: String) -> String { "Authentication-Results: mx.me.example;\r\n\t\(result)\r\n" + Self.received }
    private func body(_ message: String) -> String { String(message[message.range(of: "\r\n\r\n")!.upperBound...]) }
    private func text(_ name: String) throws -> String { String(decoding: try sample(name), as: UTF8.self) }

    private func source(_ message: String, from: String = "lena@example.com") async throws -> MessageSecurity.Encrypter? {
        let opened = try await Reader().openText(message, from: from)
        #expect(opened.security.encryption != .none)
        return opened.security.encryptedBy
    }

    /// Examples from RFC 6376 itself: sections 3.4.3, 3.4.4, 3.4.5 and A.2.
    @Test func hashesLikeTheStandardSays() {
        func canonical(_ text: String, _ isRelaxed: Bool) -> Data { EncryptionSource.canonicalBody(MIMEPart.Bytes(text.utf8), isRelaxed: isRelaxed) }
        func hash(_ text: String, _ isRelaxed: Bool) -> String { Data(SHA256.hash(data: canonical(text, isRelaxed))).base64EncodedString() }
        let example = " C \r\nD \t E\r\n\r\n\r\n"
        #expect(canonical(example, true) == Data(" C\r\nD E\r\n".utf8))
        #expect(canonical(example, false) == Data(" C \r\nD \t E\r\n".utf8))
        #expect(hash("", false) == "frcCV1k9oG9oKj3dpUqdJg1PxRT2RSN/XKdLCPjaYaY=" && hash("\r\n\r\n", false) == hash("", false))
        #expect(hash("", true) == "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=" && hash(" \r\n\t\r\n", true) == hash("", true))
        let joe = "Hi.\r\n\r\nWe lost the game. Are you hungry yet?\r\n\r\nJoe.\r\n"
        #expect(hash(joe, false) == "2jUSOH9NhtVGCQWNr9BrIAPreKQjO6Sn7XIkfJVOzv8=")
        #expect(hash(joe.replacing("\r\n", with: "\n"), false) == hash(joe, false) && hash(String(joe.dropLast()), false) == hash(joe, false))
    }

    @Test(arguments: ["relaxed", "simple"])
    func aSignatureOverTheEncryptedTextMeansTheSender(_ way: String) async throws {
        let message = try text("smime-authenticated.eml")
        #expect(try await source(message) == nil, "nothing is said without evidence")
        #expect(try await source(dkim(body(message), way: way) + message) == .sender)
        // Companies also sign for names below or above their own.
        #expect(try await source(dkim(body(message), domain: "mail.example.com", way: way) + message) == .sender)
        #expect(try await source(dkim(body(message), way: way) + message, from: "lena@news.example.com") == .sender)
        // A service in between could have encrypted it.
        #expect(try await source(dkim(body(message), domain: "relay.example", way: way) + message) == nil)
        #expect(try await source(dkim(body(message), domain: "ample.com", way: way) + message) == nil)
        // It says itself that it doesn't cover everything, or it's of a kind that's too weak.
        #expect(try await source(dkim(body(message), way: way, extra: " l=10;") + message) == nil)
        #expect(try await source(dkim(body(message), way: way).replacing("rsa-sha256", with: "rsa-sha1") + message) == nil)
    }

    @Test func aSignatureThatOnceFitMeansTheServer() async throws {
        let message = try text("stalwart-smime.eml"), signature = dkim("What Lena wrote\r\n")
        #expect(try await source(signature + message) == nil, "it may never have fit")
        for signer in ["header.d=example.com", "header.i=@example.com", "header.i=\"lena doe@news.example.com\""] {
            #expect(try await source(checked("dkim=pass \(signer) header.s=s1 header.b=AAAA; spf=pass") + signature + message) == .server)
        }
        for result in [
            "dkim=fail header.d=example.com header.s=s1", "dkim=pass header.d=example.com header.s=s2", "dkim=pass header.d=other.example header.s=s1",
            "dkim=pass header.d=notexample.com header.s=s1", "spf=pass",
        ] { #expect(try await source(checked(result) + signature + message) == nil, "\(result)") }
        // Written by the sender, and not by the server that received it.
        let forged = checked("dkim=pass header.d=example.com header.s=s1").replacing("mx.me.example;", with: "mx.evil.example;")
        #expect(try await source(forged + signature + message) == nil)
        // Encrypted before it was sent, and the server had nothing to add.
        let encrypted = try text("smime-authenticated.eml")
        #expect(try await source(checked("dkim=pass header.d=example.com header.s=s1") + dkim(body(encrypted)) + encrypted) == .sender)
    }

    @Test func aSignatureInsideTheEncryptionMeansTheSender() async throws {
        #expect(try await Reader().open("pgp-encrypted-signed.eml").security.encryptedBy == .sender)
        let unknown = try await Reader(keys: ["me.sec.asc"]).open("pgp-encrypted-signed.eml").security
        #expect(unknown.signature == .unknownSigner && unknown.encryptedBy == .sender)
        // With S/MIME it may be signed mail that the server has encrypted.
        let smime = try await Reader().open("smime-encrypted-signed.eml", trusting: [try sample("authority.der")]).security
        #expect(smime.signature == .valid(by: "lena@example.com") && smime.encryptedBy == nil)
    }

    @Test func aHiddenSubjectMeansTheSender() async throws {
        let key = try sample("me.pub.asc")
        func message(shown: String, hidden: String, mark: String = "", type: String = "text/plain; protected-headers=v1") throws -> String {
            let inside = "Content-Type: \(type)\r\nSubject: \(hidden)\r\n\r\nHello\r\n"
            let keys = try OpenPGP.readKeys(key, password: "").map(\.data)
            let encrypted = String(decoding: try OpenPGP.encrypt(Data(inside.utf8), to: keys, hidden: [], signer: nil), as: UTF8.self)
            return "From: noor@example.org\r\nSubject: \(shown)\r\nContent-Type: multipart/encrypted; protocol=\"application/pgp-encrypted\"; boundary=b\r\n\r\n"
                + "\(mark)\r\n--b\r\nContent-Type: application/pgp-encrypted\r\n\r\nVersion: 1\r\n\r\n--b\r\nContent-Type: application/octet-stream\r\n\r\n\(encrypted)\r\n--b--\r\n"
        }
        #expect(try await source(message(shown: "...", hidden: "Boat"), from: "noor@example.org") == .sender)
        #expect(try await source(message(shown: "[...]", hidden: "Boat"), from: "noor@example.org") == .sender)
        // Mailing lists change subjects, so a difference alone proves nothing.
        #expect(try await source(message(shown: "[List] Boat", hidden: "Boat"), from: "noor@example.org") == nil)
        #expect(try await source(message(shown: "...", hidden: "..."), from: "noor@example.org") == nil)
        #expect(try await source(message(shown: "...", hidden: "Boat", type: "text/plain"), from: "noor@example.org") == nil)
        // Readable mail that only pretends to hide its subject. The server has encrypted it, and says so.
        let mark = "OpenPGP/MIME message (Automatically encrypted by Stalwart)\r\n"
        #expect(try await source(message(shown: "...", hidden: "Boat", mark: mark), from: "noor@example.org") == .server)
    }

    @Test func saysNothingAboutMailThatIsntEncrypted() async throws {
        let message = try text("pgp-signed.eml")
        #expect(try await Reader().openText(dkim(body(message), domain: "example.org") + message, from: "noor@example.org").security.encryptedBy == nil)
        // Even if it can't be opened, it's known who encrypted it.
        let closed = try text("pgp-other-key.eml")
        let security = try await Reader().openText(dkim(body(closed), domain: "example.org") + closed, from: "noor@example.org").security
        #expect(security.problem == .noKey && security.encryptedBy == .sender)
    }
}

@Suite(.timeLimit(.minutes(1))) struct SMIMEMail {
    @Test func opensEncryptedMailButNeverItsRemoteImages() async throws {
        let reader = try await Reader()
        let trusted = [try sample("authority.der")]
        let message = try await reader.open("smime-encrypted-signed.eml", trusting: trusted)
        #expect(message.security == .init(encryption: .smime, signature: .valid(by: "lena@example.com"), signedWith: .smime, allowsRemoteContent: false))
        #expect(message.page.contains("The contract is ready to sign.") && message.attachments.isEmpty)

        // The newer kind notices changes, so it doesn't need the restriction.
        let authenticated = try await reader.open("smime-authenticated.eml")
        #expect(authenticated.security == .init(encryption: .smime) && authenticated.page.contains("ready to sign"))
        #expect(try await Reader(keys: []).open("smime-authenticated.eml").security == .init(encryption: .smime, problem: .noKey))
        #expect(!MessageDocument(html: "<img src=https://x.example/a.png>", allowsRemoteContent: false).hasRemoteContent)
    }

    @Test(arguments: ["smime-signed.eml", "smime-signed-opaque.eml"])
    func checksSignaturesAndWhoVouchesForThem(_ name: String) async throws {
        let reader = try await Reader()
        let trusted = [try sample("authority.der")]
        let signed = try await reader.open(name, trusting: trusted)
        #expect(signed.security == .init(signature: .valid(by: "lena@example.com"), signedWith: .smime))
        #expect(signed.page.contains("The contract is ready to sign."))
        // Our own sample authority isn't one that the system trusts.
        #expect(try await reader.open(name).security.signature == .untrusted("lena@example.com"))
        #expect(try await reader.open(name, from: "boss@example.com", trusting: trusted).security.signature == .otherSigner("lena@example.com"))
    }

    @Test func noticesChangedContents() async throws {
        let changed = try await Reader().open("smime-signed.eml", trusting: [try sample("authority.der")]) {
            $0 = $0.replacing("ready to sign", with: "cancelled")
        }
        #expect(changed.security.signature == .changed && changed.page.contains("cancelled"))
    }
}

@Suite(.timeLimit(.minutes(1))) struct Keys {
    /// Stands in for the Keychain, so tests leave the real one alone.
    private final class Storage: KeyStorage {
        let keys = Mutex<[String: StoredKey]>([:])
        func load() throws -> [StoredKey] { keys.withLock { Array($0.values) } }
        func save(_ key: StoredKey) throws { keys.withLock { $0[key.id] = key } }
        func delete(_ id: String) throws { keys.withLock { $0[id] = nil } }
    }

    private func current(_ store: KeyStore) async -> [KeySummary] {
        for await keys in await store.summaries() { return keys }
        return []
    }

    @Test func importsRemembersAndRemoves() async throws {
        let storage = Storage()
        let store = KeyStore(storage: storage)
        #expect(await current(store).isEmpty)
        try await store.importFile(try sample("me.sec.asc"))
        try await store.importFile(try sample("noor.pub.asc"))
        await #expect(throws: KeyStore.ImportProblem.needsPassword) { try await store.importFile(try sample("me.p12")) }
        await #expect(throws: KeyStore.ImportProblem.needsPassword) { try await store.importFile(try sample("me.p12"), password: "wrong") }
        try await store.importFile(try sample("me.p12"), password: "sample")
        await #expect(throws: KeyStore.ImportProblem.unreadable) { try await store.importFile(Data("hello".utf8)) }
        await #expect(throws: KeyStore.ImportProblem.unreadable) { try await store.importFile(Data()) }

        let keys = await current(KeyStore(storage: storage))
        #expect(keys.map(\.name) == ["Me <me@example.com>", "Me <me@example.com>", "Noor Haddad <noor@example.org>"])
        #expect(keys.map(\.kind) == [.openPGPSecret, .smimeIdentity, .openPGPPublic])
        #expect(keys.map(\.emails) == [["me@example.com"], ["me@example.com"], ["noor@example.org"]])

        let reopened = KeyStore(storage: storage)
        try await reopened.remove(keys[0].id)
        #expect(await current(reopened).count == 2 && storage.keys.withLock(\.count) == 2)
    }

    /// Uses the real Keychain, under a name of its own, and removes everything again.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BUNKERLI_TEST_KEYCHAIN"] != nil))
    func realKeychainKeepsKeys() async throws {
        let storage = KeychainKeyStorage(service: "bunkerli-mail.test.\(UUID().uuidString)")
        #expect(try storage.load().isEmpty)
        defer { for key in (try? storage.load()) ?? [] { try? storage.delete(key.id) } }
        let store = KeyStore(storage: storage)
        for file in ["me.sec.asc", "noor.pub.asc", "me-no-password.p12"] { try await store.importFile(try sample(file)) }
        try await store.importFile(try sample("me.sec.asc"))  // Replaces the first one.
        let keys = try storage.load()
        #expect(keys.count == 3)
        #expect(await KeyStore(storage: storage).material().pgpSecrets.count == 1)
        for key in keys { try storage.delete(key.id) }
        #expect(try storage.load().isEmpty)
        try storage.delete("missing")
    }

    @Test func aPublicKeyNeverReplacesItsSecretHalf() async throws {
        let store = KeyStore(storage: nil)
        try await store.importFile(try sample("me.sec.asc"))
        let secret = try #require(await store.material().pgpSecrets.first)
        let file = try sample("me.sec.asc")
        #expect(try OpenPGP.readKeys(file, password: "").first?.data == secret.key)
        try await store.importFile(file)
        #expect(await store.material().pgpSecrets.count == 1)
    }

    @Test func findsTheAddressInAName() {
        #expect(KeyStore.email(in: "Ada <Ada@Example.com>") == "ada@example.com")
        #expect(KeyStore.email(in: "ada@example.com") == "ada@example.com")
        #expect(KeyStore.email(in: "boss@example.com <eve@example.com>") == "eve@example.com")
        #expect(KeyStore.email(in: "Ada") == nil)
    }
}

@Suite(.timeLimit(.minutes(1))) struct EncryptedMailOnDisk {
    @Test func keepsTheOriginalButNeverTheDecryptedText() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bunkerli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = MailCache(file: folder.appending(path: "mail.cache"), key: MailCache.makeKey())
        let reader = try await Reader(cache: cache)
        let message = try await reader.open("pgp-encrypted-signed.eml")
        #expect(message.security.encryption == .openPGP)

        let original = try #require(await cache.original(of: message.id))
        #expect(try original == sample("pgp-encrypted-signed.eml"))
        let saved = try #require(await cache.content(of: message.id))
        #expect(saved.subject == "Subject \(message.id.rawValue)" && saved.text.isEmpty && saved.html == nil)

        // Opening it again needs no download, so it works offline.
        let row = try #require(try await JMAPBackend.rows(of: reader.server, message.id.rawValue).first)
        reader.server.resetCounters()
        reader.server.setOffline(true)
        let again = try await MessageOpener(account: reader.account, keys: reader.keys).open(row)
        #expect(again.page.contains("third") && reader.server.calls.isEmpty)

        await cache.remove([message.id])
        #expect(await cache.original(of: message.id) == nil)
        // A download that was already under way must not bring it back.
        await cache.save(original: original, of: message.id)
        await cache.save(saved)
        #expect(await cache.original(of: message.id) == nil)
        #expect(await cache.content(of: message.id) == nil)
    }
}
