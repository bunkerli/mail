import Foundation

public enum IMAPError: Error, Sendable, Equatable {
    /// The server doesn't accept the name or password.
    case signIn
    /// The server understood and said no. `code` is the word in brackets, if any.
    case refused(code: String, text: String)
}

/// What a folder looks like when it's opened.
public struct IMAPFolder: Sendable, Equatable {
    public var count = 0
    public var uidValidity: UInt32 = 0
    public var uidNext: UInt32 = 0
    /// The newest change. `nil` if the server doesn't keep track.
    public var changeNumber: UInt64?
}

/// One signed-in connection to an IMAP server. It does one thing at a time, so whoever borrows it has it alone.
/// After any error other than `IMAPError.refused`, it can't be used any more.
public actor IMAPSession {
    public enum Part: Sendable {
        /// Goes out as it is. Must never hold anything from outside.
        case raw(String)
        /// Anything else: quoted, or sent as a counted literal if quoting can't carry it.
        case string(String)
        case data(Data)
    }

    private let stream: any ByteStream
    private let reader: LineReader
    private var number = 0
    public private(set) var capabilities: Set<String> = []
    public private(set) var selected: String?
    private var isReadOnly = true
    /// When it was last used.
    public private(set) var lastUse = ContinuousClock.now

    private init(_ stream: any ByteStream) {
        self.stream = stream
        reader = LineReader(stream)
    }

    nonisolated public func close() { stream.close() }

    public static func open(
        _ opener: any ByteStreamOpener, host: String, port: UInt16 = 993, user: String, password: String
    ) async throws -> IMAPSession {
        let session = IMAPSession(try await opener.open(host: host, port: port))
        do {
            try await session.signIn(user, password)
            return session
        } catch {
            session.close()
            throw error
        }
    }

    private func signIn(_ user: String, _ password: String) async throws {
        guard try await read(.seconds(30)).name == "OK" else { throw URLError(.cannotConnectToHost) }
        let secret = Data("\0\(user)\0\(password)".utf8).base64EncodedString()
        do {
            _ = try await run([.raw("AUTHENTICATE PLAIN " + secret)])
        } catch IMAPError.refused(let code, let text) {
            let about = text.lowercased()
            // Others, such as too many connections, pass by themselves.
            guard ["AUTHENTICATIONFAILED", "AUTHORIZATIONFAILED", "EXPIRED", "WEBALERT"].contains(code) || about.contains("password")
                || about.contains("credentials") || about.contains("web login") || about.contains("not enabled") || about.contains("disabled")
            else { throw URLError(.cannotConnectToHost) }
            throw IMAPError.signIn
        }
        // What a server offers often depends on who asks.
        for response in try await run([.raw("CAPABILITY")]).data where response.name == "CAPABILITY" {
            capabilities = Set(response.values.dropFirst().compactMap { $0.text?.uppercased() })
        }
        if capabilities.contains("ID") { _ = try? await run([.raw(#"ID ("name" "Bunkerli Mail")"#)]) }
    }

    // MARK: - Commands

    public struct Answer: Sendable {
        public let data: [IMAPResponse]
        public let code: [IMAPValue]
    }

    @discardableResult
    public func run(_ parts: [Part], timeout: Duration = .seconds(60)) async throws -> Answer {
        number += 1
        let tag = "j\(number)"
        var data: [IMAPResponse] = []
        var line = Data((tag + " ").utf8)
        for part in parts {
            let literal: Data
            switch part {
            case .raw(let text): line += Data(text.utf8); continue
            case .string(let text):
                if text.utf8.allSatisfy({ (0x20...0x7e).contains($0) }) {
                    line += Data(("\"" + text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\"").utf8)
                    continue
                }
                literal = Data(text.utf8)
            case .data(let data): literal = data
            }
            // The server has to agree before the bytes go out. If it refuses, they never do.
            try await stream.send(line + Data("{\(literal.count)}\r\n".utf8))
            let (reply, before) = try await wait(for: "+", tag, timeout)
            data += before
            guard reply.tag == "+" else { return try finish(reply, data) }
            line = literal
        }
        try await stream.send(line + Data("\r\n".utf8))
        let (reply, rest) = try await wait(for: tag, tag, timeout)
        return try finish(reply, data + rest)
    }

    /// Returns the answer that was waited for, and everything that came before it.
    private func wait(for wanted: String, _ tag: String, _ timeout: Duration) async throws -> (IMAPResponse, [IMAPResponse]) {
        var data: [IMAPResponse] = []
        while true {
            let response = try await read(timeout)
            if response.tag == wanted { return (response, data) }
            if response.tag == tag {
                // An early end. Only a refusal makes sense here.
                if response.name == "OK" { throw URLError(.cannotParseResponse) }
                return (response, data)
            }
            if response.tag == "*" {
                if response.name == "BYE" { throw URLError(.networkConnectionLost) }
                data.append(response)
            }
        }
    }

    private func finish(_ response: IMAPResponse, _ data: [IMAPResponse]) throws -> Answer {
        lastUse = .now
        guard response.name == "OK" else {
            throw IMAPError.refused(code: response.code.first?.text?.uppercased() ?? "", text: String(response.text.prefix(300)))
        }
        return Answer(data: data, code: response.code)
    }

    private func read(_ timeout: Duration) async throws -> IMAPResponse {
        var lines: [Data] = [], literals: [Data] = [], total = 0
        while true {
            let line = try await reader.line(timeout: timeout)
            lines.append(line)
            guard let size = IMAPParser.literalSize(line) else { break }
            total += size
            guard total <= IMAPParser.maxLiteral else { throw URLError(.dataLengthExceedsMaximum) }
            literals.append(try await reader.bytes(size, timeout: timeout))
        }
        return try IMAPParser.parse(lines: lines, literals: literals)
    }

    // MARK: - Folders

    public struct Listed: Sendable, Equatable {
        /// As the server writes it, for use in other commands.
        public let name: String
        public let separator: String?
        public let attributes: Set<String>
    }

    public func folders() async throws -> [Listed] {
        try await run([.raw(#"LIST "" "*""#)]).data.filter { $0.name == "LIST" && $0.values.count >= 4 }.compactMap { response in
            response.values[3].text.map {
                Listed(name: $0, separator: response.values[2].text, attributes: Set((response.values[1].list ?? []).compactMap { $0.text?.lowercased() }))
            }
        }
    }

    /// Opens a folder, also if it's open already, because only that brings its numbers up to date.
    @discardableResult
    public func select(_ folder: String, readOnly: Bool = true) async throws -> IMAPFolder {
        let hasChanges = capabilities.contains("CONDSTORE")
        selected = nil
        let answer = try await run([.raw(readOnly ? "EXAMINE " : "SELECT "), .string(folder), .raw(hasChanges ? " (CONDSTORE)" : "")])
        selected = folder
        isReadOnly = readOnly
        var result = IMAPFolder()
        for response in answer.data {
            if response.name == "EXISTS" { result.count = Int(response.number ?? 0) }
            guard response.name == "OK", let code = response.code.first?.text?.uppercased() else { continue }
            let value = response.code.dropFirst().first?.number
            switch code {
            case "UIDVALIDITY": result.uidValidity = value.flatMap(UInt32.init(exactly:)) ?? 0
            case "UIDNEXT": result.uidNext = value.flatMap(UInt32.init(exactly:)) ?? 0
            case "HIGHESTMODSEQ": result.changeNumber = value
            default: break
            }
        }
        return result
    }

    /// Makes sure that a folder is open, without asking again if it is.
    public func use(_ folder: String, readOnly: Bool = true) async throws {
        if selected != folder || isReadOnly && !readOnly { try await select(folder, readOnly: readOnly) }
    }

    /// The same numbers without opening it.
    public func status(_ folder: String) async throws -> IMAPFolder {
        let hasChanges = capabilities.contains("CONDSTORE")
        var result = IMAPFolder()
        let answer = try await run([.raw("STATUS "), .string(folder), .raw(" (MESSAGES UIDNEXT UIDVALIDITY\(hasChanges ? " HIGHESTMODSEQ" : ""))")])
        for response in answer.data where response.name == "STATUS" {
            let values = response.values.last?.list ?? []
            for index in stride(from: 0, to: values.count - 1, by: 2) {
                let value = values[index + 1].number ?? 0
                switch values[index].text?.uppercased() {
                case "MESSAGES": result.count = Int(value)
                case "UIDNEXT": result.uidNext = UInt32(truncatingIfNeeded: value)
                case "UIDVALIDITY": result.uidValidity = UInt32(truncatingIfNeeded: value)
                case "HIGHESTMODSEQ": result.changeNumber = value
                default: break
                }
            }
        }
        return result
    }

    // MARK: - Messages

    public struct Fetched: Sendable {
        public let uid: UInt32
        /// Names are in upper case, without what's in angle brackets.
        private let items: [String: IMAPValue]

        public init?(_ response: IMAPResponse) {
            guard response.name == "FETCH", let values = response.values.last?.list else { return nil }
            var items: [String: IMAPValue] = [:]
            for index in stride(from: 0, to: values.count - 1, by: 2) {
                guard let name = values[index].text?.uppercased() else { continue }
                items[String(name.prefix { $0 != "<" })] = values[index + 1]
            }
            guard let uid = items["UID"]?.number.flatMap(UInt32.init(exactly:)) else { return nil }
            self.uid = uid
            self.items = items
        }
        public subscript(name: String) -> IMAPValue? { items[name] }
        /// The first whose name starts like this, for header fields, whose names servers write differently.
        public func first(startingWith name: String) -> IMAPValue? { items.first { $0.key.hasPrefix(name) }?.value }
    }

    /// `range` is a set of numbers such as `5:*`. `items` and `options` must not hold anything from outside.
    public func fetch(_ range: String, _ items: String, options: String = "") async throws -> [Fetched] {
        guard !range.isEmpty else { return [] }
        // Some servers split what they say about a message into several answers.
        return try await run([.raw("UID FETCH \(range) (UID \(items))\(options.isEmpty ? "" : " (\(options))")")]).data.compactMap(Fetched.init)
    }

    public func search(_ parts: [Part]) async throws -> [UInt32] {
        let isExtended = capabilities.contains("ESEARCH")
        let answer = try await run([.raw(isExtended ? "UID SEARCH RETURN (ALL) " : "UID SEARCH ")] + parts)
        var found: [UInt32] = []
        for response in answer.data {
            if response.name == "SEARCH" { found += response.values.dropFirst().compactMap { $0.number.flatMap(UInt32.init(exactly:)) } }
            if response.name == "ESEARCH", let index = response.values.firstIndex(where: { $0.text?.uppercased() == "ALL" }), index + 1 < response.values.count {
                guard let set = UIDSet.parse(response.values[index + 1].text ?? "") else { throw URLError(.cannotParseResponse) }
                found += set
            }
        }
        return found
    }

    public func store(_ uids: UIDSet, _ change: [Part]) async throws {
        guard !uids.isEmpty else { return }
        try await run([.raw("UID STORE \(uids.text) ")] + change)
    }

    /// Moves messages from the open folder. Returns their new numbers there by their old ones, if the server says.
    public func move(_ uids: UIDSet, to folder: String) async throws -> [UInt32: UInt32] {
        guard !uids.isEmpty else { return [:] }
        guard capabilities.contains("MOVE") else { throw IMAPError.refused(code: "CANNOT", text: "The server can't move messages") }
        let answer = try await run([.raw("UID MOVE \(uids.text) "), .string(folder)])
        var moved: [UInt32: UInt32] = [:]
        // It may come before the answer that ends the command.
        for code in answer.data.map(\.code) + [answer.code] where code.first?.text?.uppercased() == "COPYUID" && code.count >= 4 {
            guard let old = UIDSet.parse(code[2].text ?? ""), let new = UIDSet.parse(code[3].text ?? ""), old.count == new.count else { continue }
            for (old, new) in zip(old, new) { moved[old] = new }
        }
        return moved
    }

    /// Deletes exactly these messages from the open folder for good. Refuses if the server can only delete
    /// everything that's marked, because that could include others.
    public func expunge(_ uids: UIDSet) async throws {
        guard !uids.isEmpty else { return }
        guard capabilities.contains("UIDPLUS") else { throw IMAPError.refused(code: "CANNOT", text: "The server can't delete single messages") }
        try await run([.raw("UID STORE \(uids.text) +FLAGS.SILENT (\\Deleted)")])
        try await run([.raw("UID EXPUNGE \(uids.text)")])
    }

    /// Stores a message and returns its number, if the server says.
    public func append(_ message: Data, to folder: String, flags: String) async throws -> UInt32? {
        let code = try await run([.raw("APPEND "), .string(folder), .raw(" (\(flags)) "), .data(message)], timeout: .seconds(180)).code
        guard code.first?.text?.uppercased() == "APPENDUID", code.count >= 3 else { return nil }
        return code[2].number.flatMap(UInt32.init(exactly:))
    }

    /// Waits until something happens in the open folder, at most for `limit`.
    public func idle(for limit: Duration) async throws {
        number += 1
        let tag = "j\(number)"
        try await stream.send(Data("\(tag) IDLE\r\n".utf8))
        while true {
            let response = try await read(.seconds(30))
            if response.tag == "+" { break }
            if response.tag == tag { throw URLError(.cannotParseResponse) }
        }
        // Ending it makes the server answer, so there's always something to read in the end.
        let finish = Task { [stream] in
            try await Task.sleep(for: limit)
            try await stream.send(Data("DONE\r\n".utf8))
        }
        var isOver = false
        while true {
            let response = try await read(limit + .seconds(30))
            if response.tag == tag { break }
            if response.name == "BYE" { throw URLError(.networkConnectionLost) }
            // Servers also say "still here" now and then.
            if response.tag == "*", response.name != "OK", !isOver {
                isOver = true
                finish.cancel()
                // If it was just about to send that itself, it did.
                if case .failure = await finish.result { try await stream.send(Data("DONE\r\n".utf8)) }
            }
        }
        finish.cancel()
        lastUse = .now
    }
}
