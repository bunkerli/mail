import Foundation

/// A parsed piece of mail (RFC 2045). The server does this for ordinary mail, but it can't see inside
/// encrypted mail, and mustn't be sent the contents.
///
/// All of this is hostile input: depth, number of parts and number of headers are limited, and
/// anything malformed becomes plain content instead of an error. The parts share one copy of the
/// message, and are only decoded when needed.
struct MIMEPart: Sendable {
    private static let maxDepth = 12
    private static let maxParts = 500
    private static let maxHeaders = 500

    typealias Bytes = ArraySlice<UInt8>

    /// Names are in lower case.
    private let headers: [(name: String, value: String)]
    /// Everything including the headers, exactly as received. Signatures cover this.
    let raw: Bytes
    let body: Bytes
    let type: HeaderValue
    let parts: [MIMEPart]

    init(_ message: Data) {
        var budget = Self.maxParts
        self.init(Bytes(message), depth: 0, budget: &budget)
    }

    private init(_ raw: Bytes, depth: Int, budget: inout Int) {
        self.raw = raw
        (headers, body) = Self.split(raw)
        let contentType = headers.first { $0.name == "content-type" }?.value ?? ""
        let type = HeaderValue(contentType.isEmpty ? "text/plain" : contentType)
        self.type = type
        guard type.value.hasPrefix("multipart/"), depth < Self.maxDepth, let boundary = type.parameters["boundary"], !boundary.isEmpty
        else {
            parts = []
            return
        }
        var parts: [MIMEPart] = []
        for piece in Self.pieces(of: body, boundary: Array(boundary.utf8)) {
            guard budget > 0 else { break }
            budget -= 1
            parts.append(MIMEPart(piece, depth: depth + 1, budget: &budget))
        }
        self.parts = parts
    }

    func header(_ name: String) -> String? { headers.first { $0.name == name }?.value }
    /// All with this name, from the top.
    func headers(_ name: String) -> [String] { headers.filter { $0.name == name }.map(\.value) }

    // MARK: Contents

    /// What comes before the first part, for mail programs that can't read parts. Only the start of it.
    var opening: String {
        guard let first = parts.first?.raw.startIndex else { return "" }
        return Self.string(body[..<max(body.startIndex, first)].prefix(500))
    }

    var decoded: Data {
        switch HeaderValue(header("content-transfer-encoding") ?? "").value {
        case "base64": TransferEncoding.base64(body)
        case "quoted-printable": TransferEncoding.quotedPrintable(body)
        default: Data(body)
        }
    }

    /// How large `decoded` is. Only an estimate for large parts, so they needn't be decoded for it.
    var size: Int {
        if body.count < 1 << 20 { return decoded.count }
        return HeaderValue(header("content-transfer-encoding") ?? "").value == "base64" ? body.count / 78 * 57 + body.count % 78 * 3 / 4 : body.count
    }

    var text: String { Charset.decode(decoded, type.parameters["charset"]) }

    var fileName: String? {
        let name = HeaderValue(header("content-disposition") ?? "").parameters["filename"] ?? type.parameters["name"]
        return name.map(EncodedWords.decode)
    }

    /// The sender's mail program has put the real subject in here.
    var protectsHeaders: Bool { type.parameters["protected-headers"] != nil || type.parameters["hp"] != nil }
    var isAttachment: Bool { HeaderValue(header("content-disposition") ?? "").value == "attachment" }
    var contentID: String? { header("content-id")?.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")) }

    // MARK: Splitting

    private static func split(_ raw: Bytes) -> ([(name: String, value: String)], Bytes) {
        var headers: [(name: String, value: String)] = []
        var position = raw.startIndex
        while position < raw.endIndex {
            let end = raw[position...].firstIndex(of: 0x0a) ?? raw.endIndex
            let next = min(end + 1, raw.endIndex)
            let line = raw[position..<end].last == 0x0d ? raw[position..<end].dropLast() : raw[position..<end]
            position = next
            if line.isEmpty { break }
            guard headers.count < maxHeaders else { continue }
            if line.first == 0x20 || line.first == 0x09 {
                if !headers.isEmpty, headers.last!.value.utf8.count < 16_384 { headers[headers.count - 1].value += string(line) }
            } else if let colon = line.firstIndex(of: 0x3a) {
                let name = string(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                headers.append((name, string(line[(colon + 1)...]).trimmingCharacters(in: .whitespaces)))
            }
        }
        return (headers, raw[position...])
    }

    private static func string(_ line: Bytes) -> String {
        String(validating: line.prefix(16_384), as: UTF8.self) ?? String(decoding: line.prefix(16_384).map(UInt16.init), as: UTF16.self)
    }

    private static func pieces(of body: Bytes, boundary: [UInt8]) -> [Bytes] {
        let delimiter = [0x2d, 0x2d] + boundary
        var pieces: [Bytes] = []
        var start: Int?
        var position = body.startIndex
        while position < body.endIndex {
            let end = body[position...].firstIndex(of: 0x0a) ?? body.endIndex
            let line = body[position..<end]
            if line.starts(with: delimiter) {
                var rest = line.dropFirst(delimiter.count)
                while let last = rest.last, last == 0x0d || last == 0x20 || last == 0x09 { rest = rest.dropLast() }
                let isLast = rest.elementsEqual([0x2d, 0x2d])
                if rest.isEmpty || isLast {
                    if let start {
                        // The line break before a delimiter belongs to the delimiter.
                        var finish = max(start, position - 1)
                        if finish > start, body[finish - 1] == 0x0d { finish -= 1 }
                        pieces.append(body[start..<finish])
                    }
                    if isLast { return pieces }
                    start = min(end + 1, body.endIndex)
                    if pieces.count >= maxParts { return pieces }
                }
            }
            position = min(end + 1, body.endIndex)
        }
        if let start, start < body.endIndex { pieces.append(body[start...]) }
        return pieces
    }
}

/// A header such as `text/plain; charset=utf-8`, including long and non-English values (RFC 2231).
struct HeaderValue: Sendable {
    /// In lower case.
    let value: String
    /// Names are in lower case.
    let parameters: [String: String]

    init(_ header: String) {
        var fields = Self.fields(header)
        value = fields.isEmpty ? "" : fields.removeFirst().trimmingCharacters(in: .whitespaces).lowercased()
        var plain: [String: String] = [:]
        var extended: [String: [(index: Int, isEncoded: Bool, value: String)]] = [:]
        for field in fields {
            guard let equals = field.firstIndex(of: "=") else { continue }
            let name = field[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = Self.unquoted(field[field.index(after: equals)...].trimmingCharacters(in: .whitespaces))
            let pieces = name.split(separator: "*", omittingEmptySubsequences: false)
            if pieces.count == 1 {
                if plain[name] == nil { plain[name] = value }
            } else {
                // "name*", "name*0" or "name*0*"
                extended[String(pieces[0]), default: []].append((Int(pieces[1]) ?? 0, pieces.last == "", value))
            }
        }
        for (name, segments) in extended {
            var charset: String?
            var bytes = Data()
            for (position, segment) in segments.sorted(by: { $0.index < $1.index }).enumerated() {
                var value = Substring(segment.value)
                if position == 0, segment.isEncoded {
                    let pieces = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                    if pieces.count == 3 { (charset, value) = (String(pieces[0]), pieces[2]) }
                }
                bytes += segment.isEncoded ? TransferEncoding.escaped(Array(value.utf8), with: 0x25) : Data(value.utf8)
            }
            plain[name] = Charset.decode(bytes, charset)
        }
        parameters = plain
    }

    /// Splits at semicolons, except inside quotes.
    private static func fields(_ header: String) -> [String] {
        var fields = [""], isQuoted = false, isEscaped = false
        for character in header {
            if character == ";", !isQuoted {
                guard fields.count < 100 else { break }
                fields.append("")
                continue
            }
            if character == "\"", !isEscaped { isQuoted.toggle() }
            isEscaped = character == "\\" && !isEscaped
            fields[fields.count - 1].append(character)
        }
        return fields
    }

    private static func unquoted(_ value: String) -> String {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return value }
        var result = "", isEscaped = false
        for character in value.dropFirst().dropLast() {
            if character == "\\", !isEscaped { isEscaped = true } else { result.append(character); isEscaped = false }
        }
        return result
    }
}

enum TransferEncoding {
    /// Skips anything that isn't base64, and copes with a missing end.
    static func base64(_ bytes: some Sequence<UInt8>) -> Data {
        var characters = bytes.filter { byte in
            (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte) || (0x30...0x39).contains(byte) || byte == 0x2b || byte == 0x2f
        }
        if characters.count % 4 == 1 { characters.removeLast() }
        while characters.count % 4 != 0 { characters.append(0x3d) }
        return Data(base64Encoded: Data(characters)) ?? Data()
    }

    static func quotedPrintable(_ bytes: ArraySlice<UInt8>) -> Data { escaped(Array(bytes), with: 0x3d) }

    /// Decodes `=41` or `%41`. With `=`, also joins lines that end with one.
    static func escaped(_ bytes: [UInt8], with escape: UInt8) -> Data {
        func digit(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46: byte - 0x37
            case 0x61...0x66: byte - 0x57
            default: nil
            }
        }
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var position = 0
        while position < bytes.count {
            let byte = bytes[position]
            position += 1
            guard byte == escape else { result.append(byte); continue }
            if position + 1 < bytes.count, let high = digit(bytes[position]), let low = digit(bytes[position + 1]) {
                result.append(high << 4 | low)
                position += 2
                continue
            }
            var end = position
            while end < bytes.count, bytes[end] == 0x20 || bytes[end] == 0x09 || bytes[end] == 0x0d { end += 1 }
            if escape == 0x3d, end == bytes.count || bytes[end] == 0x0a { position = end + 1 } else { result.append(byte) }
        }
        return Data(result)
    }
}

enum Charset {
    static func decode(_ data: Data, _ name: String?) -> String {
        let name = (name ?? "utf-8").lowercased()
        if !["utf-8", "utf8", "us-ascii", "ascii"].contains(name) {
            let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if encoding != kCFStringEncodingInvalidId,
                let text = String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding)))
            {
                return text
            }
        }
        // It may have been cut off in the middle of a letter.
        for missing in 0...min(3, data.count) {
            if let text = String(validating: data.dropLast(missing), as: UTF8.self) { return text }
        }
        // Mail that claims the wrong character set is most often Windows text.
        return String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }
}

/// Text in headers outside ASCII, such as `=?utf-8?Q?Gr=C3=BC=C3=9Fe?=` (RFC 2047).
enum EncodedWords {
    static func decode(_ header: String) -> String {
        var result = ""
        var waiting: (charset: String, bytes: Data)?
        var rest = Substring(header.prefix(16_384))
        func flush() {
            if let word = waiting { result += Charset.decode(word.bytes, word.charset) }
            waiting = nil
        }
        while let match = rest.firstMatch(of: /=\?([^?\s]{1,80})\?([bBqQ])\?([^?\s]*)\?=/) {
            let before = rest[..<match.range.lowerBound]
            // Space between two encoded words only separates them.
            if waiting == nil || before.contains(where: { !$0.isWhitespace }) {
                flush()
                result += before
            }
            let charset = String(match.1.split(separator: "*").first ?? "").lowercased()
            let bytes = match.2.lowercased() == "b"
                ? TransferEncoding.base64(match.3.utf8)
                : TransferEncoding.escaped(match.3.utf8.map { $0 == 0x5f ? 0x20 : $0 }, with: 0x3d)
            // A letter may be split between two words, so join their bytes before decoding.
            if let word = waiting, word.charset == charset { waiting!.bytes += bytes } else {
                flush()
                waiting = (charset, bytes)
            }
            rest = rest[match.range.upperBound...]
        }
        flush()
        return result + rest
    }
}

/// What to show of a parsed message.
struct MIMEContents {
    private(set) var text = ""
    private(set) var html: String?
    private(set) var isTruncated = false
    private(set) var attachments: [MIMEPart] = []

    private enum Piece { case text(String), html(String) }

    /// `limit` is the number of bytes of text to keep.
    init(_ root: MIMEPart, limit: Int) {
        var pieces: [Piece] = []
        var room = limit
        collect(root, into: &pieces, room: &room)
        let hasHTML = pieces.contains { if case .html = $0 { true } else { false } }
        if hasHTML {
            html = pieces.map { piece in
                switch piece {
                case .html(let html): html
                case .text(let text): "<pre style=\"white-space:pre-wrap\">\(MessageDocument.escaped(text))</pre>"
                }
            }.joined(separator: "\n")
        } else {
            text = pieces.map { if case .text(let text) = $0 { text } else { "" } }.joined(separator: "\n")
        }
    }

    private mutating func collect(_ part: MIMEPart, into pieces: inout [Piece], room: inout Int) {
        switch part.type.value {
        case "multipart/alternative" where !part.parts.isEmpty:
            // The last one that can be shown is the best one.
            let best = part.parts.lastIndex(where: Self.canShow) ?? part.parts.startIndex
            for (index, part) in part.parts.enumerated() {
                if index == best { collect(part, into: &pieces, room: &room) } else if !Self.canShow(part) { attachments.append(part) }
            }
        case let type where type.hasPrefix("multipart/"):
            part.parts.forEach { collect($0, into: &pieces, room: &room) }
        case "text/rfc822-headers" where part.type.parameters["protected-headers"] != nil:
            break  // A copy of the headers for older mail programs.
        case "text/plain" where !part.isAttachment, "text/html" where !part.isAttachment:
            var text = part.text
            if text.utf8.count > room {
                text = String(decoding: text.utf8.prefix(room), as: UTF8.self)
                isTruncated = true
            }
            room -= min(room, text.utf8.count)
            pieces.append(part.type.value == "text/html" ? .html(text) : .text(text.replacing("\r\n", with: "\n")))
        default:
            attachments.append(part)
        }
    }

    private static func canShow(_ part: MIMEPart) -> Bool {
        if part.type.value.hasPrefix("multipart/") { return part.parts.contains(where: canShow) }
        return ["text/plain", "text/html"].contains(part.type.value) && !part.isAttachment
    }
}
