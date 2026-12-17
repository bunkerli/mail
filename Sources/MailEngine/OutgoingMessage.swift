import Foundation
import MailCrypto

/// Writes a message in the format that mail servers exchange (RFC 5322).
///
/// Nothing typed by the user or taken from another message can add a header or a recipient: line
/// breaks and control characters are replaced, and only valid addresses get through.
enum OutgoingMessage {
    struct File { let name: String, type: String, data: Data }

    enum Protection {
        case none
        case openPGP(recipients: [Data], hidden: [Data], signer: OpenPGP.Secret?)
        case smime(recipients: [Data], signer: SMIME.Identity?)
    }

    /// With protection, this either encrypts for every recipient or fails. `senderKey` goes along in
    /// a header, so that people can encrypt their answers (Autocrypt).
    @concurrent
    static func make(
        _ draft: Draft, files: [File], messageID: String, date: Date, protection: Protection = .none, senderKey: Data? = nil
    ) async throws(CryptoFailure) -> Data {
        let hidesSubject = switch protection { case .none: false; case .openPGP: true; case .smime: draft.hidesSubject }
        var head = ""
        func header(_ name: String, _ value: String) { if !value.isEmpty { head += "\(name): \(value)\r\n" } }
        // The time zone would tell everyone roughly where the user is.
        header("Date", Self.date(date))
        if let from = draft.from { header("From", addresses([MailAddress(name: from.name, email: from.email)])) }
        header("To", addresses(AddressList.parse(draft.to).addresses))
        header("Cc", addresses(AddressList.parse(draft.cc).addresses))
        // The server takes these out when it sends the message.
        header("Bcc", addresses(AddressList.parse(draft.bcc).addresses))
        let subject = text(draft.subject, startingAt: 9)
        header("Subject", hidesSubject ? "..." : subject)
        header("Message-ID", "<\(messageID)>")
        let references = draft.references.filter(isMessageID).map { "<\($0)>" }
        if let last = references.last { header("In-Reply-To", last) }
        header("References", references.joined(separator: "\r\n "))
        if let senderKey, let from = draft.from.flatMap({ AddressList.normalized($0.email) }) {
            let lines = senderKey.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
            header("Autocrypt", "addr=\(from); prefer-encrypt=mutual; keydata=\r\n " + lines.replacing("\r\n", with: "\r\n "))
        }
        header("MIME-Version", "1.0")

        // The real subject goes inside, where other mail programs look for it too.
        let inner = hidesSubject ? "Subject: \(subject)\r\n" : ""
        let contents = contents(draft.text, files, parameter: hidesSubject ? ";\r\n protected-headers=\"v1\"" : "", inner)
        switch protection {
        case .none: return Data(head.utf8) + contents
        case .openPGP(let recipients, let hidden, let signer):
            return Data((head + encrypted(try OpenPGP.encrypt(contents, to: recipients, hidden: hidden, signer: signer))).utf8)
        case .smime(let recipients, let signer):
            let signed = if let signer { signed(contents, try SMIME.sign(contents, with: signer)) } else { contents }
            return Data((head + enveloped(try SMIME.encrypt(signed, to: recipients))).utf8)
        }
    }

    private static func encrypted(_ message: Data) -> String {
        let boundary = "bunkerli-\(UUID().uuidString)"
        let text = String(decoding: message, as: UTF8.self).replacing("\r\n", with: "\n").replacing("\n", with: "\r\n")
        return "Content-Type: multipart/encrypted;\r\n protocol=\"application/pgp-encrypted\";\r\n boundary=\"\(boundary)\"\r\n\r\n"
            + "--\(boundary)\r\nContent-Type: application/pgp-encrypted\r\n\r\nVersion: 1\r\n\r\n"
            + "--\(boundary)\r\nContent-Type: application/octet-stream; name=\"encrypted.asc\"\r\n"
            + "Content-Disposition: inline; filename=\"encrypted.asc\"\r\n\r\n\(text)\r\n--\(boundary)--\r\n"
    }

    private static func signed(_ contents: Data, _ signature: Data) -> Data {
        let boundary = "bunkerli-\(UUID().uuidString)"
        let start = "Content-Type: multipart/signed;\r\n protocol=\"application/pkcs7-signature\"; micalg=sha-256;\r\n boundary=\"\(boundary)\"\r\n\r\n--\(boundary)\r\n"
        let end = "\r\n--\(boundary)\r\nContent-Type: application/pkcs7-signature; name=\"smime.p7s\"\r\n"
            + "Content-Disposition: attachment; filename=\"smime.p7s\"\r\nContent-Transfer-Encoding: base64\r\n\r\n"
            + "\(base64(signature))\r\n--\(boundary)--\r\n"
        return Data(start.utf8) + contents + Data(end.utf8)
    }

    private static func enveloped(_ message: Data) -> String {
        "Content-Type: application/pkcs7-mime; smime-type=enveloped-data;\r\n name=\"smime.p7m\"\r\n"
            + "Content-Disposition: attachment; filename=\"smime.p7m\"\r\nContent-Transfer-Encoding: base64\r\n\r\n\(base64(message))\r\n"
    }

    private static func base64(_ data: Data) -> String {
        data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
    }

    /// The text and files, with the headers that describe them. `parameter` is added to the first one.
    private static func contents(_ text: String, _ files: [File], parameter: String, _ headers: String) -> Data {
        guard !files.isEmpty else { return Data(body(text, parameter: parameter, headers).utf8) }
        let boundary = "bunkerli-\(UUID().uuidString)"
        let start = "Content-Type: multipart/mixed;\r\n boundary=\"\(boundary)\"\(parameter)\r\n\(headers)\r\n--\(boundary)\r\n"
        var message = Data((start + body(text)).utf8)
        for file in files {
            let name = fileName(file.name)
            message += Data("\r\n--\(boundary)\r\nContent-Type: \(type(file.type))\r\nContent-Disposition: attachment;\(name)\r\nContent-Transfer-Encoding: base64\r\n\r\n".utf8)
            message += file.data.base64EncodedData(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        }
        return message + Data("\r\n--\(boundary)--\r\n".utf8)
    }

    static func messageID(for id: UUID, from: MailIdentity?) -> String {
        let domain = from.flatMap { AddressList.normalized($0.email) }?.split(separator: "@").last ?? "localhost"
        return "\(id.uuidString.lowercased())@\(domain)"
    }

    private static func date(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, d MMM yyyy HH:mm:ss '+0000'"
        return format.string(from: date)
    }

    private static func isMessageID(_ id: String) -> Bool {
        id.utf8.count < 900 && id.contains("@") && id.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7f && $0 != UInt8(ascii: "<") && $0 != UInt8(ascii: ">") }
    }

    private static func addresses(_ list: [MailAddress]) -> String {
        list.compactMap { address in
            // Checked again, because not all of these were typed here.
            guard let email = AddressList.normalized(address.email) else { return nil }
            let name = clean(address.name ?? "").trimmingCharacters(in: .whitespaces).prefix(200)
            guard !name.isEmpty, name != email else { return email }
            if !name.allSatisfy(\.isASCII) || name.contains("=?") { return "\(encoded(String(name), startingAt: 10))\r\n <\(email)>" }
            let isPlain = name.allSatisfy { $0.isLetter || $0.isNumber || " !#$%&'*+-/=?^_`{|}~".contains($0) }
            return "\(isPlain ? String(name) : AddressList.quoted(String(name))) <\(email)>"
        }.joined(separator: ",\r\n ")
    }

    /// Free text such as a subject.
    private static func text(_ value: String, startingAt start: Int) -> String {
        let value = String(clean(value).trimmingCharacters(in: .whitespaces).prefix(2000))
        let words = value.split(separator: " ", omittingEmptySubsequences: false)
        // Runs of spaces and long words don't survive folding, and "=?" would be taken for encoded text.
        guard value.allSatisfy(\.isASCII), !value.contains("=?"), words.allSatisfy({ !$0.isEmpty && $0.utf8.count < 900 }) || value.isEmpty
        else { return encoded(value, startingAt: start) }
        var result = "", column = start
        for word in words {
            if !result.isEmpty {
                let folds = column + word.utf8.count + 1 > 76
                result += folds ? "\r\n " : " "
                column = folds ? 1 : column + 1
            }
            result += word
            column += word.utf8.count
        }
        return result
    }

    /// Text outside ASCII (RFC 2047), in pieces short enough for one line each.
    private static func encoded(_ value: String, startingAt start: Int) -> String {
        var words: [String] = []
        var piece: [UInt8] = []
        for scalar in value.unicodeScalars {
            let bytes = Array(String(scalar).utf8)
            if piece.count + bytes.count > (words.isEmpty ? 42 - start / 2 : 42) {
                words.append("=?utf-8?B?\(Data(piece).base64EncodedString())?=")
                piece = []
            }
            piece += bytes
        }
        if !piece.isEmpty { words.append("=?utf-8?B?\(Data(piece).base64EncodedString())?=") }
        return words.joined(separator: "\r\n ")
    }

    private static func clean(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.map { $0.value < 0x20 || (0x7f...0x9f).contains($0.value) ? " " : $0 }))
    }

    private static func type(_ type: String) -> String {
        let isValid = type.utf8.count < 100 && type.wholeMatch(of: /[A-Za-z0-9.+_-]+\/[A-Za-z0-9.+_-]+/) != nil
        // These two can't be sent as base64, and file data mustn't be taken for part of the message.
        guard isValid, !type.lowercased().hasPrefix("multipart/"), !type.lowercased().hasPrefix("message/") else { return "application/octet-stream" }
        return type
    }

    /// The `filename` parameter. Long or non-English names need several numbered pieces (RFC 2231).
    private static func fileName(_ name: String) -> String {
        let name = String(clean(name).prefix(200))
        let isSimple = name.utf8.count < 60 && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || " ._-()+".contains($0)) }
        if isSimple { return " filename=\"\(name)\"" }
        var pieces = [""]
        for byte in name.utf8 {
            let isPlain = Character(UnicodeScalar(byte)).isASCII && (Character(UnicodeScalar(byte)).isLetter || Character(UnicodeScalar(byte)).isNumber || byte == UInt8(ascii: "."))
            if pieces.last!.utf8.count > 50 { pieces.append("") }
            pieces[pieces.count - 1] += isPlain ? String(UnicodeScalar(byte)) : String(format: "%%%02X", byte)
        }
        return pieces.enumerated().map { "\r\n filename*\($0)*=\($0 == 0 ? "utf-8''" : "")\($1)" }.joined(separator: ";")
    }

    private static func body(_ text: String, parameter: String = "", _ headers: String = "") -> String {
        let lines = text.replacing("\r\n", with: "\n").replacing("\r", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        let isPlain = lines.allSatisfy { line in
            line.utf8.count <= 78 && line.utf8.allSatisfy { $0 >= 0x20 && $0 < 0x7f || $0 == 0x09 } && line.last != " " && line.last != "\t"
        }
        let encoded = isPlain ? lines.joined(separator: "\r\n") : lines.map(quotedPrintable).joined(separator: "\r\n")
        return "Content-Type: text/plain; charset=utf-8\(parameter)\r\n\(headers)Content-Transfer-Encoding: \(isPlain ? "7bit" : "quoted-printable")\r\n\r\n\(encoded)\r\n"
    }

    private static func quotedPrintable(_ line: Substring) -> String {
        var result: [UInt8] = []
        var column = 0
        let bytes = Array(line.utf8)
        let hex = Array("0123456789ABCDEF".utf8)
        for (index, byte) in bytes.enumerated() {
            let isLast = index == bytes.count - 1
            let isPlain = byte > 0x20 && byte < 0x7f && byte != 0x3d || (byte == 0x20 || byte == 0x09) && !isLast
            let piece = isPlain ? [byte] : [0x3d, hex[Int(byte >> 4)], hex[Int(byte & 15)]]
            if column + piece.count > 75 {
                result += [0x3d, 0x0d, 0x0a]
                column = 0
            }
            result += piece
            column += piece.count
        }
        return String(decoding: result, as: UTF8.self)
    }
}
