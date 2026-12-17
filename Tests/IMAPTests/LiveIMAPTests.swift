import Foundation
import Network
import Testing

@testable import IMAP

/// Stalwart's own IMAP and SMTP, from `scripts/test_server.py`. It isn't Gmail, but it wasn't written by us.
private struct Config: Decodable {
    let user: String, password: String, imapPort: UInt16, smtpPort: UInt16
    static let shared: Config? = {
        let file = URL(filePath: #filePath).appending(path: "../../../.test-server.json").standardized
        return (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Config.self, from: $0) }
    }()
}

/// Accepts the test server's made-up certificate, so it connects to nothing but this computer.
private struct LocalOpener: ByteStreamOpener {
    func open(host: String, port: UInt16) async throws -> any ByteStream {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, done in done(true) }, .global())
        let stream = TLSStream(NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .init(tls: tls)))
        try await stream.start()
        return stream
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)), .enabled(if: Config.shared != nil, "Start it with scripts/test_server.py start"))
struct LiveIMAP {
    private let config = Config.shared!
    private func open() async throws -> IMAPSession {
        try await IMAPSession.open(LocalOpener(), host: "127.0.0.1", port: config.imapPort, user: config.user, password: config.password)
    }

    @Test func worksWithARealServer() async throws {
        let session = try await open(), name = "Test Ü & \"x\" \(UUID().uuidString.prefix(6))", folder = MailboxName.encode(name)
        #expect(await session.capabilities.isSuperset(of: ["IDLE", "MOVE", "UIDPLUS", "CONDSTORE"]))
        try await session.run([.raw("CREATE "), .string(folder)])
        #expect(try await session.folders().contains { MailboxName.decode($0.name) == name })
        let trash = try #require(try await session.folders().first { $0.attributes.contains("\\trash") }).name

        let text = "From: Ann <ann@bunkerli.test>\r\nSubject: Grüße {5}\r\nContent-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nGrüße)\r\n--b\r\nContent-Type: application/pdf; name=\"a \\\"b\\\".pdf\"\r\nContent-Disposition: attachment; filename=a.pdf\r\n\r\nPDF\r\n--b--\r\n"
        var uids: [UInt32] = []
        for _ in 0..<3 { uids.append(try #require(try await session.append(Data(text.utf8), to: folder, flags: "\\Seen"))) }
        let opened = try await session.select(folder, readOnly: false)
        #expect(opened.count == 3 && opened.uidValidity > 0 && opened.uidNext > uids[2] && opened.changeNumber != nil)
        #expect(try await session.search([.raw("ALL")]) == uids)
        // Stalwart needs a moment before it finds new mail.
        while try await session.search([.raw("CHARSET UTF-8 SUBJECT "), .string("Grüße")]) != uids { try await Task.sleep(for: .milliseconds(100)) }

        let found = try await session.fetch(UIDSet(uids).text, "FLAGS INTERNALDATE BODYSTRUCTURE BODY.PEEK[HEADER.FIELDS (SUBJECT FROM)] BODY.PEEK[1]<0.4> BODY.PEEK[2.MIME] BODY.PEEK[]")
        #expect(found.map(\.uid) == uids)
        let first = found[0]
        #expect(first["FLAGS"]?.list?.contains(.atom("\\Seen")) == true && first["INTERNALDATE"]?.text?.count == 26)
        #expect(first["BODY[]"]?.data == Data(text.utf8))
        #expect(first["BODY[1]"]?.data == Data("Grüße".utf8).prefix(4))
        #expect(first.first(startingWith: "BODY[HEADER")?.text?.contains("Subject: Grüße {5}") == true)
        #expect(first["BODY[2.MIME]"]?.text?.contains("application/pdf") == true)
        let structure = try #require(first["BODYSTRUCTURE"]?.list)
        #expect(structure[0].list?[0].text?.lowercased() == "text" && structure[1].list?[1].text?.lowercased() == "pdf" && structure[2].text?.lowercased() == "mixed")

        // Only what changed since then.
        let before = try #require(try await session.status(folder).changeNumber)
        try await session.store(UIDSet([uids[1]]), [.raw("+FLAGS.SILENT (\\Flagged)")])
        #expect(try await session.fetch("1:*", "FLAGS", options: "CHANGEDSINCE \(before)").map(\.uid) == [uids[1]])
        // Marked by someone else, and not to be deleted with ours.
        try await session.store(UIDSet([uids[0]]), [.raw("+FLAGS.SILENT (\\Deleted)")])
        try await session.expunge(UIDSet([uids[1]]))
        #expect(try await session.search([.raw("ALL")]) == [uids[0], uids[2]])
        let moved = try await session.move(UIDSet([uids[2]]), to: trash)
        let there = try #require(moved[uids[2]])
        try await session.select(trash, readOnly: false)
        #expect(try await session.fetch("\(there)", "FLAGS").count == 1)
        try await session.expunge(UIDSet([there]))
        await #expect(throws: IMAPError.self) { try await session.select("Nothing like this") }

        // Still fine after a refusal, and new mail ends the wait.
        try await session.select(folder)
        let other = try await open(), start = ContinuousClock.now
        let waiting = Task { try await session.idle(for: .seconds(40)) }
        try await Task.sleep(for: .milliseconds(500))
        _ = try await other.append(Data(text.utf8), to: folder, flags: "")
        try await waiting.value
        #expect(ContinuousClock.now - start < .seconds(20))
        // It also ends by itself.
        try await session.idle(for: .milliseconds(300))
        try await session.run([.raw("NOOP")])
        try await other.select("INBOX")
        try await other.run([.raw("DELETE "), .string(folder)])
        session.close(); other.close()
    }

    @Test func sendsThroughARealServer() async throws {
        let id = UUID().uuidString, message = "From: \(config.user)\r\nTo: \(config.user)\r\nSubject: \(id)\r\nMessage-ID: <\(id)@bunkerli.test>\r\n\r\n.\r\n..two\r\nend"
        try await SMTP.send(
            Data(message.utf8), from: config.user, to: [config.user], LocalOpener(), host: "127.0.0.1", port: config.smtpPort, user: config.user, password: config.password)
        let session = try await open()
        var found: [IMAPSession.Fetched] = []
        while found.isEmpty {
            try await Task.sleep(for: .milliseconds(200))
            let count = try await session.select("INBOX", readOnly: false).count
            guard count > 0 else { continue }
            found = try await session.run([.raw("FETCH \(max(1, count - 9)):* (UID BODY.PEEK[])")]).data.compactMap(IMAPSession.Fetched.init).filter { $0["BODY[]"]?.text?.contains(id) == true }
        }
        #expect(found.count == 1 && found[0]["BODY[]"]?.text?.hasSuffix("\r\n\r\n.\r\n..two\r\nend\r\n") == true)
        try await session.expunge(UIDSet(found.map(\.uid)))
        session.close()
    }

    @Test func turnsDownAWrongPassword() async throws {
        await #expect(throws: SMTPError.signIn) {
            try await SMTP.send(Data("x".utf8), from: config.user, to: [config.user], LocalOpener(), host: "127.0.0.1", port: config.smtpPort, user: config.user, password: "wrong")
        }
        await #expect(throws: IMAPError.signIn) {
            try await IMAPSession.open(LocalOpener(), host: "127.0.0.1", port: config.imapPort, user: config.user, password: "wrong")
        }
    }

    /// Bunkerli Mail itself never accepts such a certificate.
    @Test func refusesAMadeUpCertificate() async throws {
        await #expect(throws: (any Error).self) { try await TLSOpener().open(host: "127.0.0.1", port: config.imapPort) }
    }
}
