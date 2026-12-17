import Foundation

public enum SMTPError: Error, Sendable, Equatable {
    case signIn
    /// Refused for good. Nothing was sent to anyone.
    case refused(Int, String)
    /// The whole message went out and then the connection broke, so there's no telling whether it was accepted.
    case unknown
}

/// Hands one message over for sending (RFC 5321). Either all recipients are accepted or nothing is sent.
public enum SMTP {
    /// `willFinish` runs right before the last bytes, after which the server may have the message. If it
    /// throws, nothing is sent.
    public static func send(
        _ message: Data, from sender: String, to recipients: [String], _ opener: any ByteStreamOpener, host: String, port: UInt16 = 465,
        user: String, password: String, willFinish: () async throws -> Void = {}
    ) async throws {
        guard !recipients.isEmpty, ([sender] + recipients).allSatisfy(isPlain) else { throw SMTPError.refused(553, "address") }
        let stream = try await opener.open(host: host, port: port)
        defer { stream.close() }
        let reader = LineReader(stream)
        /// Answers can have several lines. All but the last have a "-" after the code.
        func reply(_ timeout: Duration = .seconds(60)) async throws -> (code: Int, text: String) {
            var text = ""
            for _ in 0..<200 {
                let line = String(decoding: try await reader.line(timeout: timeout), as: UTF8.self)
                guard let code = Int(line.prefix(3)) else { throw URLError(.cannotParseResponse) }
                text += line.dropFirst(4) + "\n"
                if line.dropFirst(3).first != "-" { return (code, text) }
            }
            throw URLError(.cannotParseResponse)
        }
        func expect(_ codes: ClosedRange<Int>, after command: String?) async throws {
            if let command { try await stream.send(Data((command + "\r\n").utf8)) }
            let (code, text) = try await reply()
            guard !codes.contains(code) else { return }
            // 4xx means that it may work later.
            guard code >= 500 else { throw URLError(.resourceUnavailable) }
            throw SMTPError.refused(code, String(text.prefix(300)))
        }
        try await expect(220...220, after: nil)
        // The real name of this computer is nobody's business.
        try await expect(250...250, after: "EHLO [127.0.0.1]")
        do {
            try await expect(235...235, after: "AUTH PLAIN " + Data("\0\(user)\0\(password)".utf8).base64EncodedString())
        } catch SMTPError.refused { throw SMTPError.signIn }
        try await expect(250...250, after: "MAIL FROM:<\(sender)>")
        for recipient in recipients { try await expect(250...251, after: "RCPT TO:<\(recipient)>") }
        try await expect(354...354, after: "DATA")
        // Without the final dot, the server throws all of this away if the connection ends.
        try await stream.send(escaped(message))
        try await willFinish()
        let code: Int, text: String
        do {
            try await stream.send(Data(".\r\n".utf8))
            (code, text) = try await reply(.seconds(180))
        } catch { throw SMTPError.unknown }
        guard code == 250 else {
            guard code >= 500 else { throw URLError(.resourceUnavailable) }
            throw SMTPError.refused(code, String(text.prefix(300)))
        }
        try? await stream.send(Data("QUIT\r\n".utf8))
    }

    /// Nothing that could end the command or start another.
    private static func isPlain(_ address: String) -> Bool {
        !address.isEmpty && address.utf8.count <= 254 && address.utf8.allSatisfy { (0x21...0x7e).contains($0) && $0 != 0x3c && $0 != 0x3e }
    }

    /// With proper line ends, and dots doubled at the start of lines, so that none ends the message early.
    static func escaped(_ message: Data) -> Data {
        var result = Data(capacity: message.count + message.count / 50 + 2)
        var isLineStart = true, last: UInt8 = 0
        for byte in message {
            if byte == 0x0a, last != 0x0d { result.append(0x0d) }
            if last == 0x0d, byte != 0x0a {
                result.append(0x0a)
                isLineStart = true
            }
            if isLineStart, byte == 0x2e { result.append(0x2e) }
            result.append(byte)
            isLineStart = byte == 0x0a
            last = byte
        }
        if last == 0x0d { result.append(0x0a) } else if last != 0x0a { result += Data("\r\n".utf8) }
        return result
    }
}
