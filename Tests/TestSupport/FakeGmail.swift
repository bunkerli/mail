import Foundation
import IMAP
import Synchronization

/// An in-memory Gmail that speaks as much IMAP and SMTP as Bunkerli Mail uses. It follows Google's documentation and,
/// where that says nothing, assumes the worst: changed labels aren't in the list of changes, and sent copies
/// appear late. It doesn't replace trying the real one.
public final class FakeGmail: ByteStreamOpener {
    public struct Message: Sendable {
        public var id: UInt64, thread: UInt64
        public var folder: String, uid: Int
        public var labels: Set<String>, flags: Set<String>
        public var raw: Data
        public var date: Date
        var change = 0
    }
    struct State {
        var messages: [Message] = []
        var nextUID = ["[Gmail]/All Mail": 1, "[Gmail]/Trash": 1, "[Gmail]/Spam": 1]
        var validity = 7
        var change = 1
        var nextID: UInt64 = 1_700_000_000_000_000_001
        var labels: [String] = []
        var password = "abcdefghijklmnop"
        var capabilities = "IMAP4rev1 UNSELECT IDLE ID UIDPLUS MOVE CONDSTORE ESEARCH X-GM-EXT-1"
        var commands: [String] = []
        var fetchedBytes = 0
        var sent: [(from: String, to: [String], raw: Data)] = []
        var addresses: Set<String> = ["me@gmail.com"]
        var refusedRecipients: Set<String> = []
        var sendRefusal: String?
        var signInRefusal: String?
        var losesNextSend = false, losesNextSendBefore = false, filesSent = true
        var losing: Set<String> = []
        var isOffline = false
        var open = 0, peak = 0
        var pipes: [Pipe] = []
        var idle: [UUID: Pipe] = [:]
        var hidesAllMail = false
        var ignoresMoves = false
    }
    let state = Mutex(State())
    public init() {}

    // MARK: - Test controls

    static let all = "[Gmail]/All Mail", trash = "[Gmail]/Trash", spam = "[Gmail]/Spam"

    @discardableResult
    public func deliver(
        _ raw: String, labels: Set<String> = ["\\Inbox"], flags: Set<String> = [], thread: UInt64? = nil, date: Date = Date(timeIntervalSince1970: 1_797_000_000),
        folder: String = "[Gmail]/All Mail", telling: Bool = true
    ) -> UInt64 {
        let (id, idle) = state.withLock { s in (Self.add(Data(raw.replacing("\n", with: "\r\n").utf8), labels, flags, thread, date, folder, &s), Array(s.idle.values)) }
        if telling { idle.forEach { $0.write(Data("* 1 EXISTS\r\n".utf8)) } }
        return id
    }
    /// Plain messages, the last one newest, a minute apart.
    @discardableResult
    public func fill(_ count: Int) -> [UInt64] {
        (0..<count).map { number in
            deliver(
                "From: Ann <ann@example.com>\nTo: me@gmail.com\nSubject: Message \(number)\nMessage-ID: <\(number)@example.com>\n\nText of \(number)\n",
                date: Date(timeIntervalSince1970: 1_790_000_000 + Double(number) * 60), telling: false)
        }
    }
    private static func add(_ raw: Data, _ labels: Set<String>, _ flags: Set<String>, _ thread: UInt64?, _ date: Date, _ folder: String, _ s: inout State) -> UInt64 {
        let id = s.nextID
        s.nextID += 1
        s.change += 1
        s.messages.append(
            Message(id: id, thread: thread ?? id, folder: folder, uid: s.nextUID[folder]!, labels: labels, flags: flags, raw: raw, date: date, change: s.change))
        s.nextUID[folder]! += 1
        return id
    }
    public func change(_ id: UInt64, isListed: Bool = false, _ body: (inout Message) -> Void) {
        state.withLock { s in
            guard let index = s.messages.firstIndex(where: { $0.id == id }) else { return }
            body(&s.messages[index])
            if isListed { s.change += 1; s.messages[index].change = s.change }
        }
    }
    public func move(_ id: UInt64, to folder: String) {
        state.withLock { s in if let index = s.messages.firstIndex(where: { $0.id == id }) { Self.move(index, to: folder, &s) } }
    }
    private static func move(_ index: Int, to folder: String, _ s: inout State) {
        s.change += 1
        let place = [trash, spam].contains(folder) ? folder : all
        if s.messages[index].folder != place {
            s.messages[index].folder = place
            s.messages[index].uid = s.nextUID[place]!
            s.nextUID[place]! += 1
        }
        s.messages[index].labels = place == all ? folder == all ? [] : [mark(folder)] : []
        s.messages[index].change = s.change
    }
    public func remove(_ id: UInt64) { state.withLock { $0.messages.removeAll { $0.id == id } } }
    public func message(_ id: UInt64) -> Message? { state.withLock { $0.messages.first { $0.id == id } } }
    public var messages: [Message] { state.withLock(\.messages) }
    public var sent: [(from: String, to: [String], raw: Data)] { state.withLock(\.sent) }
    public var commands: [String] { state.withLock(\.commands) }
    public var fetchedBytes: Int { state.withLock(\.fetchedBytes) }
    public var peakConnections: Int { state.withLock(\.peak) }
    public var isIdling: Bool { state.withLock { !$0.idle.isEmpty } }
    public func resetCounters() { state.withLock { $0.commands = []; $0.fetchedBytes = 0 } }
    public func addLabel(_ name: String) { state.withLock { $0.labels.append(name) } }
    public func allowSender(_ address: String) { state.withLock { _ = $0.addresses.insert(address) } }
    public func setPassword(_ new: String) { state.withLock { $0.password = new }; dropConnections() }
    public func setCapabilities(_ new: String) { state.withLock { $0.capabilities = new } }
    public func setOffline(_ on: Bool) { state.withLock { $0.isOffline = on }; if on { dropConnections() } }
    public func refuseSignIn(_ text: String?) { state.withLock { $0.signInRefusal = text } }
    public func refuseRecipients(_ addresses: Set<String>) { state.withLock { $0.refusedRecipients = addresses } }
    /// The whole answer to the message itself, such as `550 5.4.5 Daily limit`.
    public func refuseSending(_ text: String?) { state.withLock { $0.sendRefusal = text } }
    /// The next message is accepted, or else lost, but the connection breaks before the answer.
    public func loseNextSend(accepting: Bool) { state.withLock { if accepting { $0.losesNextSend = true } else { $0.losesNextSendBefore = true } } }
    /// The next command like this is carried out, but the connection breaks before the answer.
    public func loseAnswer(to command: String) { state.withLock { _ = $0.losing.insert(command) } }
    public func setFilesSent(_ on: Bool) { state.withLock { $0.filesSent = on } }
    /// Says that messages were moved, and leaves them where they are.
    public func ignoreMoves() { state.withLock { $0.ignoresMoves = true } }
    public func hideAllMail() { state.withLock { $0.hidesAllMail = true } }
    /// The server has numbered everything anew, the other way round. The old numbers now mean other messages.
    public func renumber() {
        state.withLock { s in
            s.validity += 1
            for index in s.messages.indices { s.messages[index].uid = s.nextUID[s.messages[index].folder]! - s.messages[index].uid }
        }
    }
    public func dropConnections() { state.withLock { s in defer { s.pipes = [] }; return s.pipes }.forEach { $0.end() } }

    // MARK: - Connections

    final class Pipe: Sendable {
        private struct Inside { var data = Data(), isOver = false, waiting: CheckedContinuation<Data?, Never>? }
        private let inside = Mutex(Inside())
        // Continuations resume outside the lock: cancelling takes another one first, and then this one.
        func write(_ data: Data) {
            let waiting = inside.withLock { i -> CheckedContinuation<Data?, Never>? in
                guard !i.isOver else { return nil }
                defer { i.waiting = nil }
                if i.waiting == nil { i.data += data }
                return i.waiting
            }
            waiting?.resume(returning: data)
        }
        func end() {
            inside.withLock { i in
                i.isOver = true
                defer { i.waiting = nil }
                return i.waiting
            }?.resume(returning: nil)
        }
        func read() async -> Data? {
            await withCheckedContinuation { done in
                let ready = inside.withLock { i -> Data?? in
                    if !i.data.isEmpty { defer { i.data = Data() }; return .some(i.data) }
                    if i.isOver { return .some(nil) }
                    i.waiting = done
                    return nil
                }
                if let ready { done.resume(returning: ready) }
            }
        }
    }
    private struct Stream: ByteStream {
        let toServer: Pipe, toClient: Pipe
        let willClose: @Sendable () -> Void
        func send(_ data: Data) async throws { try Task.checkCancellation(); toServer.write(data) }
        func receive() async throws -> Data? {
            let data = await withTaskCancellationHandler { await toClient.read() } onCancel: { close() }
            try Task.checkCancellation()
            return data
        }
        func close() { toServer.end(); toClient.end(); willClose() }
    }

    public func open(host: String, port: UInt16) async throws -> any ByteStream {
        let isMail = host == "imap.gmail.com" && port == 993
        guard isMail || host == "smtp.gmail.com" && port == 465 else { throw URLError(.cannotFindHost) }
        let toServer = Pipe(), toClient = Pipe(), isOpen = Mutex(true)
        try state.withLock { s in
            if s.isOffline { throw URLError(.notConnectedToInternet) }
            s.open += 1
            s.peak = max(s.peak, s.open)
            s.pipes += [toServer, toClient]
        }
        let connection = Connection(server: self, input: toServer, output: toClient)
        Task { if isMail { await connection.mail() } else { await connection.sending() }; toClient.end() }
        return Stream(toServer: toServer, toClient: toClient) { [weak self] in
            if isOpen.withLock({ open in defer { open = false }; return open }) { self?.state.withLock { $0.open -= 1 } }
        }
    }

    static func mark(_ folder: String) -> String {
        switch folder {
        case "INBOX": "\\Inbox"
        case "[Gmail]/Sent Mail": "\\Sent"
        case "[Gmail]/Drafts": "\\Draft"
        case "[Gmail]/Important": "\\Important"
        case "[Gmail]/Starred": "\\Starred"
        default: folder
        }
    }
    static func contents(_ folder: String, _ s: State) -> [(Message, uid: Int)] {
        if s.nextUID[folder] != nil { return s.messages.filter { $0.folder == folder }.map { ($0, $0.uid) }.sorted { $0.1 < $1.1 } }
        // Numbers mean something else in every folder, so a mix-up shows.
        return s.messages.filter { $0.folder == all && $0.labels.contains(mark(folder)) }.map { ($0, $0.uid + 100_000) }.sorted { $0.1 < $1.1 }
    }

    private final class Connection: @unchecked Sendable {
        indirect enum Token { case text(String), list([Token]); var text: String { if case .text(let t) = self { t } else { "" } } }
        let server: FakeGmail, input: Pipe, output: Pipe
        var buffer = Data()
        var folder: String?
        var canWrite = false

        init(server: FakeGmail, input: Pipe, output: Pipe) { self.server = server; self.input = input; self.output = output }

        func say(_ line: String) { output.write(Data((line + "\r\n").utf8)) }
        func line() async -> String? {
            while true {
                if let end = buffer.firstRange(of: Data("\r\n".utf8)) {
                    let line = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                    buffer = Data(buffer[end.upperBound...])
                    return line
                }
                guard let more = await input.read() else { return nil }
                buffer += more
            }
        }
        func bytes(_ count: Int) async -> Data? {
            while buffer.count < count { guard let more = await input.read() else { return nil }; buffer += more }
            defer { buffer = Data(buffer.dropFirst(count)) }
            return Data(buffer.prefix(count))
        }

        // MARK: SMTP

        func sending() async {
            say("220 smtp.gmail.com ESMTP")
            var from = "", to: [String] = []
            while let command = await line() {
                let upper = command.uppercased()
                if upper.hasPrefix("EHLO") { say("250-smtp.gmail.com at your service\r\n250 AUTH PLAIN") } else if upper.hasPrefix("AUTH PLAIN ") {
                    let isRight = server.isRight(String(command.dropFirst(11)))
                    say(isRight ? "235 2.7.0 Accepted" : "535-5.7.8 Username and Password not accepted.\r\n535 5.7.8 gsmtp")
                } else if upper.hasPrefix("MAIL FROM:") { from = Self.address(command); say("250 2.1.0 OK") } else if upper.hasPrefix("RCPT TO:") {
                    let address = Self.address(command)
                    if server.state.withLock({ $0.refusedRecipients.contains(address) }) { say("550 5.1.1 No such user"); continue }
                    to.append(address)
                    say("250 2.1.5 OK")
                } else if upper == "DATA" {
                    say("354 Go ahead")
                    var raw = Data()
                    while true {
                        guard let line = await line() else { return }
                        if line == "." { break }
                        raw += Data(((line.hasPrefix(".") ? String(line.dropFirst()) : line) + "\r\n").utf8)
                    }
                    if let refusal = server.state.withLock({ $0.sendRefusal }) { say(refusal); continue }
                    if server.state.withLock({ s in defer { s.losesNextSendBefore = false }; return s.losesNextSendBefore }) { return }
                    let isLost = server.state.withLock { s in
                        s.sent.append((from, to, raw))
                        if s.filesSent {
                            // An address that isn't the user's is replaced without a word.
                            let filed = s.addresses.contains(from) ? raw : Data(String(decoding: raw, as: UTF8.self).replacing(from, with: "me@gmail.com").utf8)
                            _ = FakeGmail.add(filed, ["\\Sent"], ["\\Seen"], nil, .now, FakeGmail.all, &s)
                        }
                        defer { s.losesNextSend = false }
                        return s.losesNextSend
                    }
                    if isLost { return }
                    say("250 2.0.0 OK")
                } else if upper == "QUIT" { say("221 Bye"); return } else { say("502 5.5.1 Unrecognized") }
            }
        }
        static func address(_ command: String) -> String { String(command.split(separator: "<").last?.split(separator: ">").first ?? "") }

        // MARK: IMAP

        func mail() async {
            say("* OK Gimap ready")
            while let start = await line() {
                var pieces = [start], literals: [Data] = []
                while let last = pieces.last, last.hasSuffix("}"), let size = Int(last[last.index(after: last.lastIndex(of: "{")!)...].dropLast()) {
                    say("+ go ahead")
                    guard let data = await bytes(size), let next = await line() else { return }
                    literals.append(data)
                    pieces.append(next)
                }
                var tokens = Self.tokens(pieces, literals)
                guard tokens.count > 1 else { say("* BAD"); return }
                let tag = tokens.removeFirst().text
                var name = tokens.removeFirst().text.uppercased()
                if name == "UID" { name += " " + tokens.removeFirst().text.uppercased() }
                server.state.withLock { $0.commands.append(([name] + tokens.map(Self.describe)).joined(separator: " ")) }
                if name == "IDLE" {
                    let id = UUID()
                    say("+ idling")
                    server.state.withLock { $0.idle[id] = output }
                    let done = await line()
                    server.state.withLock { $0.idle[id] = nil }
                    guard done == "DONE" else { return }
                    say("\(tag) OK IDLE terminated")
                    continue
                }
                let answer = run(name, tokens, literals)
                if server.state.withLock({ $0.losing.remove(name) }) != nil { return }
                say("\(tag) \(answer)")
            }
        }
        static func describe(_ token: Token) -> String {
            switch token { case .text(let t): t.count > 200 ? "…" : t; case .list(let l): "(" + l.map(describe).joined(separator: " ") + ")" }
        }

        static func tokens(_ lines: [String], _ literals: [Data]) -> [Token] {
            var stack: [[Token]] = [[]]
            for (number, line) in lines.enumerated() {
                var text = Substring(line)
                if number < literals.count { text = text[..<text.lastIndex(of: "{")!] }
                while let character = text.first {
                    switch character {
                    case " ": text.removeFirst()
                    case "(": text.removeFirst(); stack.append([])
                    case ")": text.removeFirst(); let list = stack.removeLast(); stack[stack.count - 1].append(.list(list))
                    case "\"":
                        text.removeFirst()
                        var word = ""
                        while let next = text.popFirst(), next != "\"" { word.append(next == "\\" ? text.popFirst()! : next) }
                        stack[stack.count - 1].append(.text(word))
                    default:
                        var word = "", isInside = false
                        while let next = text.first, isInside || !" ()".contains(next) {
                            if next == "[" { isInside = true } else if next == "]" { isInside = false }
                            word.append(next); text.removeFirst()
                        }
                        stack[stack.count - 1].append(.text(word))
                    }
                }
                if number < literals.count { stack[stack.count - 1].append(.text(String(decoding: literals[number], as: UTF8.self))) }
            }
            return stack[0]
        }

        func run(_ name: String, _ arguments: [Token], _ literals: [Data]) -> String {
            server.state.withLock { s in
                func exists(_ folder: String) -> Bool { FakeGmail.folders(s).contains { $0.name == folder } }
                switch name {
                case "AUTHENTICATE":
                    if let refusal = s.signInRefusal { return "NO " + refusal }
                    return FakeGmail.isRight(arguments[1].text, s) ? "OK Success" : "NO [AUTHENTICATIONFAILED] Invalid credentials (Failure)"
                case "CAPABILITY": say("* CAPABILITY " + s.capabilities); return "OK Success"
                case "ID": say("* ID NIL"); return "OK Success"
                case "NOOP": return "OK Success"
                case "LIST":
                    for folder in FakeGmail.folders(s) { say("* LIST (\(folder.attributes)) \"/\" \"\(folder.name)\"") }
                    return "OK Success"
                case "CREATE":
                    if exists(arguments[0].text) { return "NO [ALREADYEXISTS] Duplicate folder name (Failure)" }
                    s.labels.append(arguments[0].text)
                    return "OK Success"
                case "SELECT", "EXAMINE":
                    folder = nil
                    guard exists(arguments[0].text) else { return "NO [NONEXISTENT] Unknown Mailbox" }
                    folder = arguments[0].text
                    canWrite = name == "SELECT"
                    let inside = FakeGmail.contents(folder!, s)
                    say("* FLAGS (\\Answered \\Flagged \\Draft \\Deleted \\Seen)")
                    say("* OK [UIDVALIDITY \(s.validity)] UIDs valid.")
                    say("* \(inside.count) EXISTS")
                    say("* OK [UIDNEXT \((inside.last?.uid ?? 0) + 1)] Predicted next UID.")
                    if s.capabilities.contains("CONDSTORE") { say("* OK [HIGHESTMODSEQ \(s.change)]") }
                    return "OK [READ-ONLY] selected"
                case "STATUS":
                    let inside = FakeGmail.contents(arguments[0].text, s)
                    say("* STATUS \"\(arguments[0].text)\" (MESSAGES \(inside.count) UIDNEXT \((inside.last?.uid ?? 0) + 1) UIDVALIDITY \(s.validity)\(s.capabilities.contains("CONDSTORE") ? " HIGHESTMODSEQ \(s.change)" : ""))")
                    return "OK Success"
                case "APPEND":
                    guard case .list(let flags) = arguments[1] else { return "BAD" }
                    let id = FakeGmail.add(literals.last!, [FakeGmail.mark(arguments[0].text)], Set(flags.map(\.text)), nil, .now, FakeGmail.all, &s)
                    return "OK [APPENDUID \(s.validity) \(s.messages.first { $0.id == id }!.uid + 100_000)] (Success)"
                default: break
                }
                guard let folder else { return "BAD No folder" }
                let inside = FakeGmail.contents(folder, s)
                func chosen(_ set: String) -> [(number: Int, Message, uid: Int)] {
                    let isUID = name.hasPrefix("UID"), highest = isUID ? inside.last?.uid ?? 0 : inside.count
                    let ranges = set.split(separator: ",").map { piece -> ClosedRange<Int> in
                        let ends = piece.split(separator: ":").map { $0 == "*" ? highest : Int($0)! }
                        return min(ends.first!, ends.last!)...max(ends.first!, ends.last!)
                    }
                    return inside.enumerated().filter { number, entry in ranges.contains { $0.contains(isUID ? entry.uid : number + 1) } }.map { ($0 + 1, $1.0, $1.uid) }
                }
                switch name {
                case "FETCH", "UID FETCH":
                    guard case .list(let items) = arguments[1] else { return "BAD" }
                    var since = -1
                    if arguments.count > 2, case .list(let options) = arguments[2] { since = Int(options[1].text)! }
                    for (number, message, uid) in chosen(arguments[0].text) where message.change > since {
                        var result = Data("* \(number) FETCH (UID \(uid)".utf8), index = 0
                        while index < items.count {
                            let item = items[index].text
                            index += 1
                            if item == "UID" { continue }
                            result += Data(" ".utf8) + FakeGmail.item(item, message)
                        }
                        result += Data(")\r\n".utf8)
                        s.fetchedBytes += result.count
                        output.write(result)
                    }
                    return "OK Success"
                case "UID SEARCH":
                    var arguments = arguments[...], isExtended = false
                    if arguments.first?.text == "RETURN" { isExtended = true; arguments = arguments.dropFirst(2) }
                    if arguments.first?.text == "CHARSET" { arguments = arguments.dropFirst(2) }
                    let found = inside.filter { FakeGmail.matches($0.0, arguments.map(\.text)) }.map(\.uid)
                    if isExtended {
                        guard !found.isEmpty else { say("* ESEARCH (TAG \"x\") UID"); return "OK Success" }
                        say("* ESEARCH (TAG \"x\") UID ALL " + UIDSet(found.map(UInt32.init)).text)
                    } else { say((["* SEARCH"] + found.map(String.init)).joined(separator: " ")) }
                    return "OK Success"
                case "UID STORE":
                    guard canWrite else { return "NO [READ-ONLY]" }
                    guard case .list(let values) = arguments[2] else { return "BAD" }
                    let sign = arguments[1].text.first!, isLabels = arguments[1].text.contains("LABELS"), names = values.map(\.text)
                    for (_, message, _) in chosen(arguments[0].text) {
                        let index = s.messages.firstIndex { $0.id == message.id }!
                        if isLabels {
                            for name in names where !name.hasPrefix("\\") && !s.labels.contains(name) { s.labels.append(name) }
                            if sign == "+" { s.messages[index].labels.formUnion(names) } else { s.messages[index].labels.subtract(names) }
                        } else if sign == "+" { s.messages[index].flags.formUnion(names) } else { s.messages[index].flags.subtract(names) }
                    }
                    return "OK Success"
                case "UID MOVE":
                    guard canWrite else { return "NO [READ-ONLY]" }
                    let target = arguments[1].text
                    guard exists(target) else { return "NO [TRYCREATE]" }
                    if s.ignoresMoves { return "OK Success" }
                    var old: [Int] = [], new: [Int] = []
                    for (_, message, uid) in chosen(arguments[0].text) {
                        let index = s.messages.firstIndex { $0.id == message.id }!
                        FakeGmail.move(index, to: target, &s)
                        old.append(uid)
                        new.append(s.messages[index].uid + (s.nextUID[target] == nil ? 100_000 : 0))
                    }
                    say("* OK [COPYUID \(s.validity) \(old.map(String.init).joined(separator: ",")) \(new.map(String.init).joined(separator: ","))]")
                    return "OK Success"
                case "UID EXPUNGE":
                    for (_, message, _) in chosen(arguments[0].text) where message.flags.contains("\\Deleted") {
                        let index = s.messages.firstIndex { $0.id == message.id }!
                        // Elsewhere, Gmail only takes the label off.
                        if folder == FakeGmail.trash || folder == FakeGmail.spam { s.messages.remove(at: index) } else {
                            s.messages[index].labels.remove(FakeGmail.mark(folder))
                            s.messages[index].flags.remove("\\Deleted")
                        }
                    }
                    return "OK Success"
                default: return "BAD Unknown command"
                }
            }
        }
    }

    func isRight(_ secret: String) -> Bool { state.withLock { Self.isRight(secret, $0) } }
    private static func isRight(_ secret: String, _ s: State) -> Bool { Data(base64Encoded: secret) == Data("\0me@gmail.com\0\(s.password)".utf8) }

    private static func folders(_ s: State) -> [(name: String, attributes: String)] {
        [("INBOX", "\\HasNoChildren"), ("[Gmail]", "\\HasChildren \\Noselect")] + (s.hidesAllMail ? [] : [(all, "\\All \\HasNoChildren")]) + [
            ("[Gmail]/Drafts", "\\Drafts \\HasNoChildren"), ("[Gmail]/Important", "\\HasNoChildren \\Important"),
            ("[Gmail]/Sent Mail", "\\HasNoChildren \\Sent"), (spam, "\\HasNoChildren \\Junk"), ("[Gmail]/Starred", "\\Flagged \\HasNoChildren"),
            (trash, "\\HasNoChildren \\Trash"),
        ] + s.labels.map { ($0, "\\HasNoChildren") }
    }

    private static func matches(_ message: Message, _ criteria: [String]) -> Bool {
        let text = String(decoding: message.raw, as: UTF8.self).lowercased(), header = text.components(separatedBy: "\r\n\r\n")[0]
        func field(_ name: String) -> String { header.components(separatedBy: "\r\n").first { $0.hasPrefix(name + ":") } ?? "" }
        let value = (criteria.last ?? "").lowercased()
        switch criteria[0] {
        case "ALL": return true
        case "FROM", "TO", "SUBJECT": return field(criteria[0].lowercased()).contains(value)
        case "BODY": return text.dropFirst(header.count).contains(value)
        case "HEADER": return field(criteria[1].lowercased()).contains(value)
        case "X-GM-MSGID": return String(message.id) == value
        case "X-GM-RAW": return value == "has:attachment" ? text.contains("filename=") : text.contains(value.replacing("\"", with: ""))
        default: return false
        }
    }

    // MARK: - Messages

    private static func quoted(_ text: String) -> String { "\"" + text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\"" }
    private static func literal(_ data: Data) -> Data { Data("{\(data.count)}\r\n".utf8) + data }

    private static func item(_ name: String, _ message: Message) -> Data {
        switch name {
        case "X-GM-MSGID": return Data("X-GM-MSGID \(message.id)".utf8)
        case "X-GM-THRID": return Data("X-GM-THRID \(message.thread)".utf8)
        case "X-GM-LABELS": return Data("X-GM-LABELS (\(message.labels.sorted().map { $0.hasPrefix("\\") ? quoted($0) : $0.contains(" ") ? quoted($0) : $0 }.joined(separator: " ")))".utf8)
        case "FLAGS": return Data("FLAGS (\(message.flags.sorted().joined(separator: " ")))".utf8)
        case "INTERNALDATE":
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT: 3_600)
            format.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
            return Data("INTERNALDATE \(quoted(format.string(from: message.date)))".utf8)
        case "BODYSTRUCTURE": return Data("BODYSTRUCTURE ".utf8) + Data(Part(message.raw).structure.utf8)
        default: break
        }
        guard name.hasPrefix("BODY.PEEK["), let end = name.lastIndex(of: "]") else { return Data("X NIL".utf8) }
        let section = String(name[name.index(name.startIndex, offsetBy: 10)..<end])
        var data = Part(message.raw).section(section), suffix = ""
        if name.hasSuffix(">"), let limit = Int(name.split(separator: ".").last!.dropLast()) { data = data.prefix(limit); suffix = "<0>" }
        return Data("BODY[\(section)]\(suffix) ".utf8) + literal(Data(data))
    }

    struct Part {
        let header: Data, body: Data
        let fields: [(name: String, value: String)]
        var parts: [Part] = []

        init(_ raw: Data) {
            if raw.starts(with: Data("\r\n".utf8)) { (header, body) = (Data("\r\n".utf8), Data(raw.dropFirst(2))) } else if let gap = raw.firstRange(of: Data("\r\n\r\n".utf8)) {
                (header, body) = (Data(raw[..<gap.upperBound]), Data(raw[gap.upperBound...]))
            } else { (header, body) = (raw, Data()) }
            let text = String(decoding: header, as: UTF8.self).replacing("\r\n ", with: " ").replacing("\r\n\t", with: " ")
            fields = text.components(separatedBy: "\r\n").compactMap { line in line.firstIndex(of: ":").map { (line[..<$0].lowercased(), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces)) } }
            if type.hasPrefix("multipart/"), let boundary = parameter("boundary", in: "content-type") {
                for piece in ("\r\n" + String(decoding: body, as: UTF8.self)).components(separatedBy: "\r\n--" + boundary).dropFirst() where !piece.hasPrefix("--") {
                    parts.append(Part(Data(piece.dropFirst(piece.hasPrefix("\r\n") ? 1 : 0).utf8)))
                }
            }
        }
        func value(_ name: String) -> String? { fields.first { $0.name == name }?.value }
        var type: String { (value("content-type") ?? "text/plain").split(separator: ";")[0].trimmingCharacters(in: .whitespaces).lowercased() }
        func parameters(_ name: String) -> [(String, String)] {
            (value(name) ?? "").components(separatedBy: ";").dropFirst().compactMap { piece in
                let pair = piece.split(separator: "=", maxSplits: 1)
                return pair.count == 2 ? (pair[0].trimmingCharacters(in: .whitespaces), pair[1].trimmingCharacters(in: CharacterSet(charactersIn: " \""))) : nil
            }
        }
        func parameter(_ name: String, in field: String) -> String? { parameters(field).first { $0.0.lowercased() == name }?.1 }

        var structure: String {
            func list(_ pairs: [(String, String)]) -> String { pairs.isEmpty ? "NIL" : "(" + pairs.map { "\(quoted($0.0)) \(quoted($0.1))" }.joined(separator: " ") + ")" }
            func text(_ value: String?) -> String { value.map(quoted) ?? "NIL" }
            let pieces = type.split(separator: "/").map { String($0).uppercased() }
            if !parts.isEmpty { return "(" + parts.map(\.structure).joined() + " \(quoted(pieces[1])) \(list(parameters("content-type"))) NIL NIL)" }
            let disposition = value("content-disposition").map { "(\(quoted($0.split(separator: ";")[0].uppercased())) \(list(parameters("content-disposition"))))" } ?? "NIL"
            let lines = pieces[0] == "TEXT" ? " \(body.filter { $0 == 10 }.count)" : ""
            return "(\(quoted(pieces[0])) \(quoted(pieces[1])) \(list(parameters("content-type"))) \(text(value("content-id"))) NIL \(quoted(value("content-transfer-encoding") ?? "7BIT")) \(body.count)\(lines) NIL \(disposition) NIL)"
        }

        func section(_ name: String) -> Data {
            if name.isEmpty { return header + body }
            if name == "HEADER" { return header }
            if name == "TEXT" { return body }
            if name.hasPrefix("HEADER.FIELDS") {
                let wanted = Set(name.split(separator: "(")[1].dropLast().split(separator: " ").map { $0.lowercased() })
                var result = "", isWanted = false
                for line in String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n") where !line.isEmpty {
                    if let first = line.first, first != " ", first != "\t" { isWanted = wanted.contains(line.prefix { $0 != ":" }.lowercased()) }
                    if isWanted { result += line + "\r\n" }
                }
                return Data((result + "\r\n").utf8)
            }
            var part = self, path = name.split(separator: ".").map(String.init)
            let wantsHeader = path.last == "MIME"
            if wantsHeader { path.removeLast() }
            for step in path {
                let index = Int(step)! - 1
                if part.parts.isEmpty { guard index == 0 else { return Data() } } else { part = part.parts[index] }
            }
            return wantsHeader ? part.header : part.body
        }
    }
}
