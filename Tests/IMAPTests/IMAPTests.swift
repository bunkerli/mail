import Foundation
import Testing

@testable import IMAP

private func parse(_ lines: String..., literals: String...) throws -> IMAPResponse {
    try IMAPParser.parse(lines: lines.map { Data($0.utf8) }, literals: literals.map { Data($0.utf8) })
}

@Suite struct Answers {
    @Test func readsData() throws {
        let fetch = try parse(
            #"* 12 FETCH (UID 7 X-GM-LABELS (\Inbox "Muy \"Importante\"" NIL) BODY[HEADER.FIELDS (FROM TO)] {5}"#, #" BODY[1.2]<0> "x" FLAGS ())"#, literals: "a)b{3")
        #expect(fetch.tag == "*" && fetch.name == "FETCH" && fetch.number == 12)
        let message = try #require(IMAPSession.Fetched(fetch))
        #expect(message.uid == 7)
        #expect(message["X-GM-LABELS"]?.list == [.atom("\\Inbox"), .string(Data(#"Muy "Importante""#.utf8)), .null])
        #expect(message.first(startingWith: "BODY[HEADER")?.data == Data("a)b{3".utf8))
        #expect(message["BODY[1.2]"]?.text == "x" && message["FLAGS"]?.list == [])
        #expect(try parse("* ESEARCH (TAG \"a\") UID ALL 1:3,9").values.last?.text == "1:3,9")
    }

    @Test func readsStatus() throws {
        let ok = try parse("j4 OK [COPYUID 7 1:2 5,9] Done")
        #expect(ok.name == "OK" && ok.code.map(\.text) == ["COPYUID", "7", "1:2", "5,9"] && ok.text == "Done")
        #expect(try parse("+ ").tag == "+" && parse("+").tag == "+")
        #expect(try parse("* NO [ALERT] a (b").text == "a (b")
    }

    @Test(arguments: ["* (a", "* a)", "* \"a", "x", ""]) func refusesNonsense(_ line: String) { #expect(throws: (any Error).self) { _ = try parse(line) } }

    @Test func refusesDeepNesting() {
        #expect(throws: (any Error).self) { try parse("* " + String(repeating: "(", count: 100_000)) }
        #expect(IMAPParser.literalSize(Data("x {12}".utf8)) == 12 && IMAPParser.literalSize(Data("x {-1}".utf8)) == nil)
        #expect(IMAPParser.literalSize(Data("x {99999999999999999999}".utf8)) == nil && IMAPParser.literalSize(Data("}".utf8)) == nil)
    }

    @Test(arguments: [("Entwürfe", "Entw&APw-rfe"), ("A&B", "A&-B"), ("日本語", "&ZeVnLIqe-"), ("😀/x", "&2D3eAA-/x"), ("Work", "Work")])
    func namesFolders(_ name: String, _ wire: String) { #expect(MailboxName.encode(name) == wire && MailboxName.decode(wire) == name) }
    @Test func survivesBrokenNames() { for name in ["&", "&-&", "&!!!-", "a&AB", "&A-"] { _ = MailboxName.decode(name) } }

    @Test func writesSets() {
        #expect(UIDSet([5, 1, 2, 3, 9, 2]).text == "1:3,5,9" && UIDSet([UInt32]()).isEmpty)
        #expect(UIDSet.parse("1:3,9,6:5") == [1, 2, 3, 9, 6, 5] && UIDSet.parse("1:4294967295") == nil && UIDSet.parse("a") == nil)
    }

    @Test func keepsLinesApart() {
        func sent(_ text: String) -> String { String(decoding: SMTP.escaped(Data(text.utf8)), as: UTF8.self) }
        #expect(sent(".a\r\n..\r\nb.\r\n") == "..a\r\n...\r\nb.\r\n")
        #expect(sent("a\n.\nb") == "a\r\n..\r\nb\r\n" && sent("a\r.\rb") == "a\r\n..\r\nb\r\n")
        #expect(sent("a\r") == "a\r\n" && sent("\n") == "\r\n" && sent("") == "\r\n")
    }
}

/// Answers each line that's sent with the next of the prepared ones.
private final class Script: ByteStream, ByteStreamOpener, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String], _sent = ""
    private let (data, feed) = AsyncStream.makeStream(of: Data.self)
    init(_ greeting: String, _ answers: [String]) { self.answers = answers; feed.yield(Data(greeting.utf8)) }
    var sent: String { lock.withLock { _sent } }
    func open(host: String, port: UInt16) async throws -> any ByteStream { self }
    func send(_ data: Data) async throws {
        lock.withLock {
            _sent += String(decoding: data, as: UTF8.self)
            if !answers.isEmpty { feed.yield(Data(answers.removeFirst().utf8)) }
        }
    }
    func receive() async throws -> Data? { for await next in data { return next }; return nil }
    func close() { feed.finish() }
}

@Suite(.timeLimit(.minutes(1))) struct Sessions {
    private static let signIn = ["j1 OK in\r\n", "* CAPABILITY IMAP4rev1 MOVE\r\nj2 OK\r\n"]
    private func open(_ answers: String...) async throws -> (IMAPSession, Script) {
        let script = Script("* OK hi\r\n", Self.signIn + answers)
        return (try await IMAPSession.open(script, host: "h", user: "u", password: "p"), script)
    }

    @Test func textCantBecomeACommand() async throws {
        let (session, script) = try await open("+ go\r\n", "j3 OK\r\n", "j4 OK\r\n")
        try await session.run([.raw("CREATE "), .string("a\r\nj9 DELETE x")])
        #expect(script.sent.contains("CREATE {14}\r\na\r\nj9 DELETE x\r\n"))
        try await session.run([.raw("CREATE "), .string(#"a" b\"#)])
        #expect(script.sent.hasSuffix(#"CREATE "a\" b\\""# + "\r\n"))
    }

    @Test func aRefusedLiteralIsNeverSent() async throws {
        let (session, script) = try await open("j3 NO [OVERQUOTA] full\r\n")
        await #expect(throws: IMAPError.refused(code: "OVERQUOTA", text: "full")) { try await session.append(Data("secret".utf8), to: "x", flags: "") }
        #expect(!script.sent.contains("secret"))
    }

    @Test func deletesOnlyWhatItNames() async throws {
        let (session, script) = try await open()
        // Without UIDPLUS, everything marked would go.
        await #expect(throws: IMAPError.self) { try await session.expunge(UIDSet([1])) }
        #expect(!script.sent.contains("Deleted"))
    }

    @Test func tellsRefusalsApart() async throws {
        func error(_ answer: String) async -> (any Error)? {
            do { _ = try await IMAPSession.open(Script("* OK hi\r\n", [answer + "\r\n"]), host: "h", user: "u", password: "p"); return nil } catch { return error }
        }
        #expect(await error("j1 NO [AUTHENTICATIONFAILED] Invalid credentials (Failure)") as? IMAPError == .signIn)
        #expect(await error("j1 NO [ALERT] Application-specific password required: https://example.com (Failure)") as? IMAPError == .signIn)
        #expect(await error("j1 NO [ALERT] Too many simultaneous connections. (Failure)") is URLError)
        #expect(await error("* BYE Temporary problem") is URLError)
    }

    @Test func aQuietServerDoesntHoldItUp() async throws {
        let (session, _) = try await open()
        await #expect(throws: (any Error).self) { try await session.run([.raw("NOOP")], timeout: .milliseconds(50)) }
    }
}
