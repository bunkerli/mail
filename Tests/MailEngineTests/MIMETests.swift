import Foundation
import Testing

@testable import MailEngine

private func part(_ text: String) -> MIMEPart { MIMEPart(Data(text.replacing("\r\n", with: "\n").replacing("\n", with: "\r\n").utf8)) }

@Suite(.timeLimit(.minutes(1))) struct MIMEParsing {
    @Test func readsHeadersOverSeveralLines() {
        let message = part("Subject: one\n two\nX-Empty:\nContent-Type: TEXT/Plain;\n charset=\"utf-8\"; x=\"a;b\\\"c\"\n\nBody\n")
        #expect(message.header("subject") == "one two" && message.header("x-empty") == "")
        #expect(message.type.value == "text/plain")
        #expect(message.type.parameters == ["charset": "utf-8", "x": "a;b\"c"])
        #expect(message.text == "Body\r\n")
    }

    @Test func splitsNestedPartsAndKeepsTheirExactBytes() {
        let message = part("""
            Content-Type: multipart/mixed; boundary="b"

            preamble
            --b
            Content-Type: multipart/alternative; boundary=b2

            --b2

            one
            --b2
            Content-Type: text/html

            <p>two</p>
            --b2--
            --b
            Content-Type: text/plain

            three

            --b--
            epilogue
            """)
        #expect(message.parts.count == 2 && message.parts[0].parts.count == 2)
        #expect(String(decoding: message.parts[1].raw, as: UTF8.self) == "Content-Type: text/plain\r\n\r\nthree\r\n")
        let contents = MIMEContents(message, limit: 1000)
        #expect(contents.html?.contains("<p>two</p>") == true && contents.html?.contains("three") == true)
        #expect(contents.html?.contains("one") == false && contents.attachments.isEmpty)
    }

    @Test func decodesTextAndNames() {
        #expect(part("Content-Transfer-Encoding: quoted-printable\n\ncaf=C3=A9 =\nau lait=3D").text == "café au lait=")
        #expect(part("Content-Type: text/plain; charset=iso-8859-1\nContent-Transfer-Encoding: BASE64\n\nY2Fm\n6Q==").text == "café")
        #expect(part("Content-Type: text/plain; charset=shift_jis\nContent-Transfer-Encoding: base64\n\nk/qWew==").text == "日本")
        #expect(part("Content-Type: text/plain; charset=made-up\n\nplain").text == "plain")
        #expect(EncodedWords.decode("=?utf-8?Q?Gr=C3=BC=C3?= =?utf-8?Q?=9Fe?= and =?ISO-8859-1?b?6Q==?= a=?x") == "Grüße and é a=?x")
        func name(_ disposition: String) -> String? { part("Content-Disposition: attachment; \(disposition)\n\n").fileName }
        #expect(name("filename*=utf-8''%e2%82%ac%20rates.txt") == "€ rates.txt")
        #expect(name("filename*0*=utf-8''%e2%82; filename*1*=%ac; filename*2=\".txt\"") == "€.txt")
        #expect(name("filename=\"=?utf-8?B?4oKs?=.txt\"") == "€.txt")
        #expect(name("filename=\"a;b.txt\"") == "a;b.txt")
    }

    @Test func survivesHostileStructure() {
        var deep = "Content-Type: text/plain\n\nend"
        for level in 0..<200 { deep = "Content-Type: multipart/mixed; boundary=\"b\(level)\"\n\n--b\(level)\n\(deep)\n--b\(level)--" }
        _ = MIMEContents(part(deep), limit: 1000)

        let many = "Content-Type: multipart/mixed; boundary=b\n\n" + String(repeating: "--b\n\nx\n", count: 20_000)
        #expect(part(many).parts.count <= 500)
        let headers = String(repeating: "X: y\n", count: 100_000) + "\nbody"
        #expect(part(headers).text == "body")
        let long = MIMEContents(part("Content-Type: text/plain\n\n" + String(repeating: "é", count: 10_000)), limit: 1001)
        #expect(long.isTruncated && long.text.utf8.count < 1010)
        for text in ["", "\n", ":", "Content-Type: multipart/mixed; boundary=b", "Content-Type: multipart/mixed; boundary=b\n\n--b", "Content-Type: multipart/mixed\n\n--\n"] {
            _ = MIMEContents(part(text), limit: 10)
        }
    }

    @Test func randomDamageNeverCrashes() throws {
        let folder = URL(filePath: #filePath).appending(path: "../../Samples").standardized
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "eml" }
        #expect(files.count >= 9)
        var random = SystemRandomNumberGenerator()
        for file in files {
            let original = try Data(contentsOf: file)
            for _ in 0..<200 {
                var damaged = original
                for _ in 0..<5 { damaged[Int.random(in: 0..<damaged.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
                _ = MIMEContents(MIMEPart(damaged.prefix(Int.random(in: 0...damaged.count, using: &random))), limit: 10_000)
            }
        }
    }

    @Test func largeMessagesParseQuickly() {
        let line = String(repeating: "QUJD", count: 19) + "\r\n"
        let body = String(repeating: line, count: 250_000)  // About 20 MB
        let message = Data(("Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: application/pdf\r\n"
            + "Content-Transfer-Encoding: base64\r\n\r\n\(body)\r\n--b--\r\n").utf8)
        let time = ContinuousClock().measure { #expect(MIMEPart(message).parts.count == 1) }
        #expect(time < .seconds(10))
        print("Parsed \(message.count >> 20) MB in \(time)")
    }
}
