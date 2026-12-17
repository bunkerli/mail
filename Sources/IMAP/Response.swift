import Foundation

/// One piece of an IMAP answer (RFC 3501, section 9).
public enum IMAPValue: Sendable, Equatable {
    case atom(String), string(Data), list([IMAPValue]), null

    /// `nil` for lists and missing values.
    public var text: String? {
        switch self {
        case .atom(let text): text
        case .string(let data): String(validating: data, as: UTF8.self) ?? String(data: data, encoding: .isoLatin1)
        case .list, .null: nil
        }
    }
    public var data: Data? {
        switch self {
        case .string(let data): data
        case .atom(let text): Data(text.utf8)
        case .list, .null: nil
        }
    }
    public var number: UInt64? { text.flatMap(UInt64.init) }
    public var list: [IMAPValue]? { if case .list(let values) = self { values } else { nil } }
}

public struct IMAPResponse: Sendable, Equatable {
    /// `*` for data, `+` if the server waits for more, or else the command it answers.
    public let tag: String
    public let values: [IMAPValue]
    /// What a status says in brackets, such as `[UIDNEXT 5]`, and the text after it.
    public let code: [IMAPValue]
    public let text: String

    /// `OK`, `NO`, `FETCH` and so on, in upper case.
    public var name: String {
        // Data about a message or a count comes after its number: "* 5 FETCH (…)".
        (values.first?.number == nil ? values.first : values.dropFirst().first)?.text?.uppercased() ?? ""
    }
    public var number: UInt64? { values.first?.number }
}

/// Puts an answer together from its lines and literals, then reads it. The server is trusted with the mail,
/// but a mistake there mustn't crash or hang Bunkerli Mail: sizes and depth are limited, and nonsense ends the connection.
struct IMAPParser {
    static let maxLiteral = 80 << 20
    private static let maxDepth = 40

    private enum Piece { case bytes(ArraySlice<UInt8>), literal(Data) }

    /// The size of the literal that a line announces at its end: `… {120}`.
    static func literalSize(_ line: Data) -> Int? {
        guard line.last == 0x7d, let start = line.lastIndex(of: 0x7b) else { return nil }
        let digits = line[(start + 1)...].dropLast()
        guard !digits.isEmpty, digits.count < 12, digits.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return Int(String(decoding: digits, as: UTF8.self))
    }

    /// `literals` belong at the end of each line but the last.
    static func parse(lines: [Data], literals: [Data]) throws -> IMAPResponse {
        guard let first = lines.first, let space = first.firstIndex(of: 0x20) ?? (first == Data("+".utf8) ? first.endIndex : nil) else { throw malformed }
        let tag = String(decoding: first[..<space], as: UTF8.self)
        let rest = space < first.endIndex ? first[(space + 1)...] : Data()
        if tag == "+" { return IMAPResponse(tag: tag, values: [], code: [], text: String(decoding: rest, as: UTF8.self)) }

        let word = String(decoding: rest.prefix { $0 != 0x20 }, as: UTF8.self).uppercased()
        if ["OK", "NO", "BAD", "BYE", "PREAUTH"].contains(word), literals.isEmpty {
            var text = rest.dropFirst(word.utf8.count + 1), code: [IMAPValue] = []
            if text.first == 0x5b, let end = text.firstIndex(of: 0x5d) {
                var parser = IMAPParser([.bytes(ArraySlice(text[(text.startIndex + 1)..<end]))])
                code = (try? parser.values(until: nil, depth: 0)) ?? []
                text = text[(end + 1)...].drop { $0 == 0x20 }
            }
            return IMAPResponse(tag: tag, values: [.atom(word)], code: code, text: String(decoding: text, as: UTF8.self))
        }
        var pieces: [Piece] = []
        for (index, line) in lines.enumerated() {
            var bytes = ArraySlice(index == 0 ? rest : line)
            if index < literals.count {
                bytes = bytes[..<(bytes.lastIndex(of: 0x7b) ?? bytes.endIndex)]
                pieces += [.bytes(bytes), .literal(literals[index])]
            } else {
                pieces.append(.bytes(bytes))
            }
        }
        var parser = IMAPParser(pieces)
        return IMAPResponse(tag: tag, values: try parser.values(until: nil, depth: 0), code: [], text: "")
    }

    private static var malformed: any Error { URLError(.cannotParseResponse) }

    private var pieces: ArraySlice<Piece>
    private var bytes: ArraySlice<UInt8> = []

    private init(_ pieces: [Piece]) {
        self.pieces = pieces[...]
        advance()
    }

    private mutating func advance() {
        if case .bytes(let next) = pieces.first { bytes = next; pieces.removeFirst() } else { bytes = [] }
    }

    private mutating func values(until end: UInt8?, depth: Int) throws -> [IMAPValue] {
        guard depth < Self.maxDepth else { throw Self.malformed }
        var result: [IMAPValue] = []
        while true {
            guard let byte = bytes.first else {
                if case .literal(let data) = pieces.first {
                    result.append(.string(data))
                    pieces.removeFirst()
                    advance()
                    continue
                }
                guard end == nil, pieces.isEmpty else { throw Self.malformed }
                return result
            }
            switch byte {
            case 0x20: bytes.removeFirst()
            case 0x28:
                bytes.removeFirst()
                result.append(.list(try values(until: 0x29, depth: depth + 1)))
            case 0x29:
                guard end == 0x29 else { throw Self.malformed }
                bytes.removeFirst()
                return result
            case 0x22: result.append(.string(try quoted()))
            default: result.append(atom())
            }
        }
    }

    private mutating func quoted() throws -> Data {
        bytes.removeFirst()
        var result = Data()
        while let byte = bytes.popFirst() {
            if byte == 0x22 { return result }
            if byte == 0x5c { if let next = bytes.popFirst() { result.append(next) } } else { result.append(byte) }
        }
        throw Self.malformed
    }

    /// Something like `BODY[HEADER.FIELDS (FROM TO)]<0>` is one atom, with all that's in the brackets.
    private mutating func atom() -> IMAPValue {
        var result: [UInt8] = [], isInBrackets = false
        while let byte = bytes.first {
            if !isInBrackets, byte == 0x20 || byte == 0x28 || byte == 0x29 || byte == 0x22 { break }
            if byte == 0x5b { isInBrackets = true } else if byte == 0x5d { isInBrackets = false }
            result.append(byte)
            bytes.removeFirst()
        }
        let text = String(decoding: result, as: UTF8.self)
        return text.uppercased() == "NIL" ? .null : .atom(text)
    }
}

/// Names of folders, which IMAP writes in a variant of UTF-7 (RFC 3501, section 5.1.3).
public enum MailboxName {
    public static func encode(_ name: String) -> String {
        var result = "", waiting: [UInt16] = []
        func flush() {
            guard !waiting.isEmpty else { return }
            let data = Data(waiting.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xff)] })
            result += "&" + data.base64EncodedString().replacing("=", with: "").replacing("/", with: ",") + "-"
            waiting = []
        }
        for character in name.unicodeScalars {
            if (0x20...0x7e).contains(character.value) {
                flush()
                result += character == "&" ? "&-" : String(character)
            } else {
                waiting += Array(String(character).utf16)
            }
        }
        flush()
        return result
    }

    public static func decode(_ name: String) -> String {
        var result = "", rest = Substring(name)
        while let start = rest.firstIndex(of: "&") {
            result += rest[..<start]
            guard let end = rest[start...].firstIndex(of: "-") else { return result + rest[start...] }
            let coded = rest[rest.index(after: start)..<end]
            if coded.isEmpty { result += "&" } else {
                var base64 = String(coded).replacing(",", with: "/")
                while base64.utf8.count % 4 != 0 { base64 += "=" }
                let bytes = Data(base64Encoded: base64) ?? Data()
                var units: [UInt16] = []
                for index in stride(from: 0, to: bytes.count - 1, by: 2) { units.append(UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])) }
                result += units.isEmpty ? String(rest[start...end]) : String(decoding: units, as: UTF16.self)
            }
            rest = rest[rest.index(after: end)...]
        }
        return result + rest
    }
}

/// A set of message numbers, written as short as possible: `1:5,9`.
public struct UIDSet: Sendable, Equatable {
    public let uids: [UInt32]
    public init(_ uids: some Sequence<UInt32>) { self.uids = Array(Set(uids)).sorted() }
    public var isEmpty: Bool { uids.isEmpty }

    public var text: String {
        var ranges: [(UInt32, UInt32)] = []
        for uid in uids {
            if let last = ranges.last, last.1 + 1 == uid { ranges[ranges.count - 1].1 = uid } else { ranges.append((uid, uid)) }
        }
        return ranges.map { $0.0 == $0.1 ? "\($0.0)" : "\($0.0):\($0.1)" }.joined(separator: ",")
    }

    /// Reads one from an answer, in the order given. At most `limit` numbers, so a few bytes can't fill the memory.
    public static func parse(_ text: String, limit: Int = 5_000_000) -> [UInt32]? {
        var result: [UInt32] = []
        for piece in text.split(separator: ",") {
            let ends = piece.split(separator: ":").compactMap { UInt32(String($0)) }
            guard ends.count == piece.split(separator: ":").count, (1...2).contains(ends.count) else { return nil }
            let low = min(ends[0], ends[ends.count - 1]), high = max(ends[0], ends[ends.count - 1])
            guard result.count + Int(high - low) < limit else { return nil }
            if ends[0] <= ends[ends.count - 1] { result.append(contentsOf: low...high) } else { result.append(contentsOf: (low...high).reversed()) }
        }
        return result
    }
}
