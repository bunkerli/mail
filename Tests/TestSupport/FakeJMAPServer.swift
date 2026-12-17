import Foundation
import JMAP
import Synchronization

/// An in-memory JMAP server covering the parts of RFC 8620 and RFC 8621 that Bunkerli Mail uses.
/// It follows our reading of the RFCs, so it doesn't replace testing against a real server.
public final class FakeJMAPServer: HTTPTransport {
    struct Flags { var keywords: Set<String>; var mailboxes: Set<String> }

    /// A complete message, for mail that the app opens itself.
    struct Message { let raw: Data; let from: String; let type: String; let text: String; let receivedAt: String }

    struct State {
        var order: [String] = []
        /// When plain messages arrived, if it matters. Otherwise they're all from the same moment.
        var dates: [String: Date] = [:]
        var flags: [String: Flags] = [:]
        /// Messages that belong to a conversation. Every other message is on its own.
        var threads: [String: String] = [:]
        var history: [(id: String, kind: String)] = []
        var oldestState = 0
        var rejectedIDs: Set<String> = []
        var lostIDs: Set<String> = []
        var unauthorized = false
        var offline = false
        var calls: [String] = []
        var fetchedRows = 0
        var active = 0
        var peakActive = 0
        var delay: Duration = .zero
        var held: [String: [CheckedContinuation<Void, Never>]] = [:]
        var holding: Set<String> = []
        var pushes: [(lines: AsyncThrowingStream<String, any Error>.Continuation, opened: AsyncStream<Void>.Continuation)] = []
        var unknownStateError = "cannotCalculateChanges"
        var maxMailboxesPerEmail: Int?
        var messages: [String: Message] = [:]
        // Sending
        var hasSendingLabels = false
        var blobs: [String: Data] = [:]
        var submissions: [(id: String, email: String, identity: String)] = []
        var refusedAddresses: Set<String> = []
        var sendError: String?
        var importError: String?
        var createdLabels: [String] = []
        /// Methods whose next answer gets lost, although the server did the work.
        var losing: Set<String> = []
        var identities = [["id": "i1", "name": "Tess Ter", "email": "me@example.com"], ["id": "i2", "name": "", "email": "sales@example.com"]]
    }

    let state: Mutex<State>
    public static let sessionURL = URL(string: "https://mail.example.com/jmap/session")!

    public init(messages: Int = 0) {
        var state = State()
        state.order = (0..<messages).reversed().map { "m\($0)" }
        self.state = Mutex(state)
    }

    /// Plain messages that arrived at these times, newest first.
    public convenience init(dates: [Date]) {
        self.init(messages: dates.count)
        state.withLock { s in s.dates = Dictionary(uniqueKeysWithValues: zip(s.order, dates)) }
    }

    // MARK: - Test controls

    public func deliver(_ id: String) { state.withLock { $0.order.insert(id, at: 0); $0.history.append((id, "created")) }; push() }
    /// Puts messages in one conversation, before or after they're delivered. The first one names it.
    public func link(_ ids: String...) { state.withLock { s in ids.forEach { s.threads[$0] = "t" + ids[0] } } }
    public func setMailboxes(_ id: String, _ mailboxes: Set<String>, keywords: Set<String> = []) {
        state.withLock { s in
            s.flags[id] = Flags(keywords: keywords, mailboxes: mailboxes)
            s.history.append((id, "updated"))
        }
        push()
    }
    /// `type` is the message's content type. `text` is the body, if the server can read it.
    public func deliver(
        _ id: String, _ raw: Data, from: String, type: String, text: String = "", receivedAt: String = "2026-12-14T09:30:05Z"
    ) {
        state.withLock { $0.messages[id] = Message(raw: raw, from: from, type: type, text: text, receivedAt: receivedAt) }
        deliver(id)
    }
    public func destroy(_ id: String) {
        state.withLock { s in s.order.removeAll { $0 == id }; s.history.append((id, "destroyed")) }
        push()
    }
    public func setSeen(_ id: String, _ seen: Bool, pushing: Bool = true) {
        state.withLock { s in
            var flags = Self.flags(id, s)
            if seen { flags.keywords.insert("$seen") } else { flags.keywords.remove("$seen") }
            s.flags[id] = flags
            s.history.append((id, "updated"))
        }
        if pushing { push() }
    }
    public func isSeen(_ id: String) -> Bool { state.withLock { Self.flags(id, $0).keywords.contains("$seen") } }
    public func mailboxes(of id: String) -> Set<String> { state.withLock { Self.flags(id, $0).mailboxes } }
    public func forgetHistory(error: String = "cannotCalculateChanges") {
        state.withLock { $0.oldestState = $0.history.count; $0.unknownStateError = error }
    }
    /// Conversations still name these messages, but there's nothing to be had of them.
    public func lose(_ ids: Set<String>) { state.withLock { $0.lostIDs = ids } }
    public func reject(_ ids: Set<String>) { state.withLock { $0.rejectedIDs = ids } }
    public func setUnauthorized(_ on: Bool) { state.withLock { $0.unauthorized = on } }
    public func setOffline(_ on: Bool) { state.withLock { $0.offline = on } }
    public func setDelay(_ delay: Duration) { state.withLock { $0.delay = delay } }
    public func setMaxMailboxes(_ max: Int?) { state.withLock { $0.maxMailboxesPerEmail = max } }
    public var calls: [String] { state.withLock(\.calls) }
    public var fetchedRows: Int { state.withLock(\.fetchedRows) }
    public var peakActive: Int { state.withLock(\.peakActive) }
    public func resetCounters() { state.withLock { $0.calls = []; $0.fetchedRows = 0; $0.peakActive = 0 } }

    /// Adds drafts, sent mail, an archive and trash to the mailboxes.
    public func addSendingLabels() { state.withLock { $0.hasSendingLabels = true } }
    public func refuseDelivery(to addresses: Set<String>) { state.withLock { $0.refusedAddresses = addresses } }
    public func refuseSending(_ error: String?) { state.withLock { $0.sendError = error } }
    public func refuseImports(_ error: String?) { state.withLock { $0.importError = error } }
    public func setIdentities(_ list: [[String: String]]) { state.withLock { $0.identities = list } }
    /// The connection breaks before the next answer to this method arrives.
    public func loseAnswer(to method: String) { state.withLock { _ = $0.losing.insert(method) } }
    /// Every accepted submission, as the raw message and the identity used.
    public var sent: [(raw: Data, identity: String)] {
        state.withLock { s in s.submissions.map { (s.messages[$0.email]?.raw ?? Data(), $0.identity) } }
    }
    public func messages(in mailbox: String) -> [(id: String, raw: Data)] {
        state.withLock { s in
            s.order.filter { s.messages[$0] != nil && Self.flags($0, s).mailboxes.contains(mailbox) }.map { ($0, s.messages[$0]!.raw) }
        }
    }
    public func keywords(of id: String) -> Set<String> { state.withLock { Self.flags(id, $0).keywords } }
    /// Puts a draft on the server, as another device would.
    public func addDraft(_ id: String, _ raw: Data, text: String) {
        state.withLock { s in
            s.messages[id] = Message(raw: raw, from: "me@example.com", type: "text/plain", text: text, receivedAt: "2026-12-14T09:30:05Z")
            s.flags[id] = Flags(keywords: ["$draft", "$seen"], mailboxes: ["drafts"])
        }
        deliver(id)
    }

    /// Responses containing this method are computed, then held until `release`.
    public func hold(_ method: String) { state.withLock { _ = $0.holding.insert(method) } }
    /// Lets later responses through, while those already held stay held.
    public func stopHolding(_ method: String) { state.withLock { _ = $0.holding.remove(method) } }
    public func release(_ method: String) {
        let waiting = state.withLock { s in s.holding.remove(method); return s.held.removeValue(forKey: method) ?? [] }
        waiting.forEach { $0.resume() }
    }
    public func heldCount(_ method: String) -> Int { state.withLock { $0.held[method]?.count ?? 0 } }

    public func push() {
        let (number, targets) = state.withLock { ($0.history.count, $0.pushes) }
        for target in targets {
            target.opened.yield()
            target.lines.yield("event: state")
            target.lines.yield(#"data: {"@type":"StateChange","changed":{"a1":{"Email":"\#(number)"}}}"#)
            target.lines.yield("")
        }
    }
    public func dropPushConnections() {
        state.withLock { s in defer { s.pushes = [] }; return s.pushes }
            .forEach { $0.opened.yield(); $0.lines.finish() }
    }
    public var pushConnections: Int { state.withLock(\.pushes.count) }

    // MARK: - HTTPTransport

    public func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, any Error>, HTTPURLResponse) {
        try checkReachable()
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: String.self)
        let (opened, open) = AsyncStream.makeStream(of: Void.self)
        state.withLock { $0.pushes.append((continuation, open)) }
        // Like URLSession, return only when the first data arrives.
        for await _ in opened { break }
        return (stream, Self.response(request, 200))
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try checkReachable()
        if state.withLock(\.unauthorized) || request.value(forHTTPHeaderField: "Authorization") == nil {
            return (Data(), Self.response(request, 401))
        }
        let path = request.url!.path()
        if path == "/jmap/session" { return (session(), Self.response(request, 200)) }
        if path.hasPrefix("/download/") {
            if state.withLock({ $0.losing.remove("download") }) != nil { throw URLError(.networkConnectionLost) }
            let blob = path.split(separator: "/").dropFirst(2).first.map(String.init) ?? ""
            let message = state.withLock { s in
                s.calls.append("download")
                return s.messages[String(blob.dropFirst())]
            }
            if let file = state.withLock({ $0.blobs[blob] }) { return (file, Self.response(request, 200)) }
            return (message?.raw ?? Data(path.utf8), Self.response(request, 200))
        }
        if path.hasPrefix("/upload/") {
            let id = state.withLock { s in
                s.calls.append("upload")
                let id = "u\(s.blobs.count)"
                s.blobs[id] = request.httpBody
                return id
            }
            return (Data(#"{"accountId":"a1","blobId":"\#(id)","type":"message/rfc822","size":1}"#.utf8), Self.response(request, 201))
        }

        let delay = state.withLock { s in
            s.active += 1
            s.peakActive = max(s.peakActive, s.active)
            return s.delay
        }
        defer { state.withLock { $0.active -= 1 } }
        if delay > .zero { try await Task.sleep(for: delay) }

        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        let (data, names) = try handle(body["methodCalls"] as! [[Any]])
        for name in names where state.withLock({ $0.losing.remove(name) }) != nil { throw URLError(.networkConnectionLost) }
        for name in names {
            await withCheckedContinuation { continuation in
                let hold = state.withLock { s in
                    guard s.holding.contains(name) else { return false }
                    s.held[name, default: []].append(continuation)
                    return true
                }
                if !hold { continuation.resume() }
            }
        }
        return (data, Self.response(request, 200))
    }

    private func checkReachable() throws {
        if state.withLock(\.offline) { throw URLError(.notConnectedToInternet) }
    }

    private static func response(_ request: URLRequest, _ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private func session() -> Data {
        let max = state.withLock(\.maxMailboxesPerEmail).map(String.init) ?? "null"
        return Data("""
        {"capabilities":{"urn:ietf:params:jmap:core":{"maxSizeUpload":50000000,"maxConcurrentUpload":1,"maxSizeRequest":1,
        "maxConcurrentRequests":4,"maxCallsInRequest":16,"maxObjectsInGet":100,"maxObjectsInSet":100,"collationAlgorithms":[]},
        "urn:ietf:params:jmap:mail":{}},
        "accounts":{"a1":{"name":"t","isPersonal":true,"isReadOnly":false,
        "accountCapabilities":{"urn:ietf:params:jmap:mail":{"maxMailboxesPerEmail":\(max)}}}},
        "primaryAccounts":{"urn:ietf:params:jmap:mail":"a1"},"username":"t",
        "apiUrl":"/jmap/api","downloadUrl":"https://mail.example.com/download/{accountId}/{blobId}/{name}?type={type}",
        "uploadUrl":"https://mail.example.com/upload/{accountId}",
        "eventSourceUrl":"https://mail.example.com/events?types={types}&closeafter={closeafter}&ping={ping}","state":"s"}
        """.utf8)
    }

    // MARK: - Methods

    private func handle(_ calls: [[Any]]) throws -> (Data, [String]) {
        try state.withLock { s in
            var responses: [[Any]] = []
            var names: [String] = []
            for call in calls {
                let name = call[0] as! String, id = call[2] as! String
                var args = call[1] as! [String: Any]
                s.calls.append(name)
                names.append(name)
                for (key, value) in args where key.hasPrefix("#") {
                    let reference = value as! [String: String]
                    let source = responses.first { $0[2] as? String == reference["resultOf"] }!
                    precondition(source[0] as? String == reference["name"])
                    let path = reference["path"]!.split(separator: "/").map(String.init), result = source[1] as! [String: Any]
                    if path.count == 3, path[1] == "*" {
                        let values = (result[path[0]] as! [[String: Any]]).map { $0[path[2]] as! String }
                        args[String(key.dropFirst())] = values.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                    } else {
                        args[String(key.dropFirst())] = result[path[0]]
                    }
                }
                let (resultName, result) = Self.run(name, args, &s)
                responses.append([resultName, result, id])
            }
            let data = try JSONSerialization.data(withJSONObject: ["sessionState": "x", "methodResponses": responses])
            return (data, names)
        }
    }

    private static func flags(_ id: String, _ s: State) -> Flags { s.flags[id] ?? Flags(keywords: [], mailboxes: ["inbox"]) }

    private static func thread(_ id: String, _ s: State) -> String { s.threads[id] ?? "t" + id }

    private static func matches(_ id: String, _ filter: [String: Any], _ s: State) -> Bool {
        let f = flags(id, s)
        if let conditions = filter["conditions"] as? [[String: Any]] {
            let results = conditions.map { matches(id, $0, s) }
            return switch filter["operator"] as? String {
            case "AND": !results.contains(false)
            case "OR": results.contains(true)
            default: !results.contains(true)
            }
        }
        return filter.allSatisfy { key, value in
            let value = value as? String ?? ""
            return switch key {
            case "inMailbox": f.mailboxes.contains(value)
            case "notKeyword": !f.keywords.contains(value)
            case "hasKeyword": f.keywords.contains(value)
            case "after":
                // Formatting thousands of dates would take up the time that other tests need.
                if s.messages[id] == nil, let date = s.dates[id] { date >= (try! Date(value, strategy: .iso8601)) } else { receivedAt(id, s) >= value }
            case "text", "subject": "subject \(id)".split(separator: " ").contains(Substring(value.lowercased()))
            default: false
            }
        }
    }

    private static func receivedAt(_ id: String, _ s: State) -> String {
        s.messages[id]?.receivedAt ?? s.dates[id]?.formatted(.iso8601) ?? "2026-12-14T09:00:00Z"
    }

    private static func run(_ name: String, _ args: [String: Any], _ s: inout State) -> (String, [String: Any]) {
        let now = String(s.history.count)
        switch name {
        case "Mailbox/get":
            func box(_ id: String, _ role: Any, _ parent: Any, _ order: Int) -> [String: Any] {
                ["id": id, "name": id.capitalized, "role": role, "parentId": parent, "sortOrder": order,
                 "totalEmails": s.order.count, "unreadEmails": 0, "totalThreads": s.order.count, "unreadThreads": 0]
            }
            let more = s.hasSendingLabels ? ["drafts", "sent", "archive", "trash", "junk"].map { box($0, $0, NSNull(), 6) } : []
            return (name, ["state": now, "notFound": [], "list": [
                box("work", NSNull(), NSNull(), 1), box("client", NSNull(), "work", 0),
                box("inbox", "inbox", NSNull(), 5), box("orphan", NSNull(), "gone", 9),
            ] + more + s.createdLabels.map { box($0, NSNull(), NSNull(), 9) }])

        case "Mailbox/set":
            let label = ((args["create"] as! [String: [String: Any]])["new"]!["name"] as! String).lowercased()
            if s.createdLabels.contains(label) { return (name, ["newState": now, "notCreated": ["new": ["type": "invalidProperties"]]]) }
            s.createdLabels.append(label)
            return (name, ["newState": now, "created": ["new": ["id": label]]])

        case "Identity/get":
            return (name, ["state": now, "notFound": [], "list": s.identities.map {
                $0.merging(["textSignature": $0["signature"] ?? "", "htmlSignature": ""]) { $1 }
            }])

        case "Email/import":
            if let error = s.importError { return (name, ["newState": now, "notCreated": ["new": ["type": error]]]) }
            let new = (args["emails"] as! [String: [String: Any]])["new"]!
            let raw = s.blobs[new["blobId"] as! String]!
            let id = "x\(s.blobs.count)-\(s.history.count)"
            let text = String(decoding: raw, as: UTF8.self).split(separator: "\r\n\r\n", maxSplits: 1).last.map(String.init) ?? ""
            s.messages[id] = Message(raw: raw, from: "me@example.com", type: "text/plain", text: text, receivedAt: "2026-12-14T09:30:05Z")
            s.flags[id] = Flags(
                keywords: Set((new["keywords"] as! [String: Bool]).keys), mailboxes: Set((new["mailboxIds"] as! [String: Bool]).keys))
            s.order.insert(id, at: 0)
            s.history.append((id, "created"))
            return (name, ["newState": String(s.history.count), "created": ["new": ["id": id]]])

        case "EmailSubmission/set":
            if let error = s.sendError { return (name, ["newState": now, "notCreated": ["new": ["type": error]]]) }
            let new = (args["create"] as! [String: [String: String]])["new"]!
            guard s.order.contains(new["emailId"]!) else { return (name, ["newState": now, "notCreated": ["new": ["type": "invalidProperties"]]]) }
            let id = "s\(s.submissions.count)"
            s.submissions.append((id, new["emailId"]!, new["identityId"]!))
            let patch = (args["onSuccessUpdateEmail"] as! [String: [String: Any]])["#new"]!
            _ = run("Email/set", ["update": [new["emailId"]!: patch]], &s)
            return (name, ["newState": now, "created": ["new": ["id": id]]])

        case "EmailSubmission/query":
            let wanted = (args["filter"] as! [String: [String]])["emailIds"]!
            return (name, ["queryState": now, "canCalculateChanges": false, "position": 0,
                           "ids": s.submissions.filter { wanted.contains($0.email) }.map(\.id)])

        case "EmailSubmission/get":
            let ids = args["ids"] as! [String]
            return (name, ["state": now, "notFound": [], "list": s.submissions.filter { ids.contains($0.id) }.map { submission in
                let raw = String(decoding: s.messages[submission.email]?.raw ?? Data(), as: UTF8.self)
                let refused = s.refusedAddresses.filter(raw.contains)
                return ["id": submission.id, "deliveryStatus": Dictionary(uniqueKeysWithValues: refused.map {
                    ($0, ["delivered": "no", "smtpReply": "550", "displayed": "unknown"])
                })]
            }])

        case "Email/query":
            let filter = args["filter"] as? [String: Any] ?? [:]
            let wanted = filter["inMailbox"] as? String
            let position = args["position"] as! Int, limit = args["limit"] as! Int
            // Untouched messages are all in the inbox, so avoid filtering a huge list for it.
            let moved = s.flags.contains { !$0.value.mailboxes.contains("inbox") }
            var matching = filter["operator"] != nil
                ? s.order.filter { matches($0, filter, s) } : wanted == nil || (wanted == "inbox" && !moved)
                ? s.order : s.order.filter { flags($0, s).mailboxes.contains(wanted!) }
            // Only the newest match of each conversation.
            if args["collapseThreads"] as? Bool == true, !s.threads.isEmpty {
                var seen: Set<String> = []
                matching = matching.filter { seen.insert(thread($0, s)).inserted }
            }
            return (name, ["queryState": now, "canCalculateChanges": false, "position": position,
                           "ids": Array(matching.dropFirst(position).prefix(limit)), "total": matching.count])

        case "Email/get":
            let ids = args["ids"] as! [String]
            precondition(ids.count <= 100, "client exceeded maxObjectsInGet")
            let properties = Set(args["properties"] as? [String] ?? [])
            if properties.contains("subject") { s.fetchedRows += ids.count }
            let existing = Set(ids).intersection(s.order.count > 5_000 && ids.allSatisfy { $0.hasPrefix("m") } ? Set(ids) : Set(s.order)).subtracting(s.lostIDs)
            return (name, ["state": now, "notFound": ids.filter { !existing.contains($0) },
                           "list": ids.filter(existing.contains).map { email($0, properties, s) }])

        case "Thread/get":
            let ids = args["ids"] as! [String]
            precondition(ids.count <= 100, "client exceeded maxObjectsInGet")
            let members = Dictionary(grouping: s.threads.isEmpty ? [] : s.order.filter { s.threads[$0] != nil }) { s.threads[$0]! }
            let list: [[String: Any]] = ids.compactMap { id in
                if let found = members[id] { return ["id": id, "emailIds": Array(found.reversed())] }
                let single = String(id.dropFirst())
                return s.threads[single] == nil && (s.order.count > 5_000 || s.order.contains(single)) ? ["id": id, "emailIds": [single]] : nil
            }
            let found = Set(list.map { $0["id"] as! String })
            return (name, ["state": now, "list": list, "notFound": ids.filter { !found.contains($0) }])

        case "Email/changes":
            let since = Int(args["sinceState"] as! String)!
            guard since >= s.oldestState else { return ("error", ["type": s.unknownStateError]) }
            let recent = s.history[since...]
            func of(_ kind: String) -> [String] { Array(Set(recent.filter { $0.kind == kind }.map(\.id))) }
            return (name, ["oldState": String(since), "newState": now, "hasMoreChanges": false,
                           "created": of("created"), "updated": of("updated"), "destroyed": of("destroyed")])

        case "Email/set":
            var failed: [String: Any] = [:]
            for id in args["destroy"] as? [String] ?? [] {
                s.order.removeAll { $0 == id }
                s.history.append((id, "destroyed"))
            }
            for (id, patch) in args["update"] as? [String: [String: Any]] ?? [:] {
                if s.rejectedIDs.contains(id) { failed[id] = ["type": "forbidden"]; continue }
                var f = flags(id, s)
                for (path, value) in patch {
                    let parts = path.split(separator: "/", maxSplits: 1).map(String.init)
                    let key = parts[1].replacing("~1", with: "/").replacing("~0", with: "~")
                    let on = !(value is NSNull)
                    if parts[0] == "keywords" { if on { f.keywords.insert(key) } else { f.keywords.remove(key) } }
                    else { if on { f.mailboxes.insert(key) } else { f.mailboxes.remove(key) } }
                }
                s.flags[id] = f
                s.history.append((id, "updated"))
            }
            return (name, ["oldState": now, "newState": String(s.history.count), "notUpdated": failed])

        default: return ("error", ["type": "unknownMethod"])
        }
    }

    private static func email(_ id: String, _ properties: Set<String>, _ s: State) -> [String: Any] {
        let f = flags(id, s)
        let encrypted = id.hasPrefix("pgp")
        var all: [String: Any] = [
            "id": id, "threadId": thread(id, s), "blobId": "b" + id, "subject": "Subject \(id)", "preview": "Preview",
            "keywords": Dictionary(uniqueKeysWithValues: f.keywords.map { ($0, true) }),
            "mailboxIds": Dictionary(uniqueKeysWithValues: f.mailboxes.map { ($0, true) }),
            "receivedAt": receivedAt(id, s), "sentAt": "2026-12-14T10:00:00+01:00", "hasAttachment": false,
            "from": [["name": NSNull(), "email": "a@example.com"]], "to": [["name": "B", "email": "b@example.com"]],
            "cc": NSNull(), "replyTo": NSNull(),
            "bodyStructure": ["type": encrypted ? "multipart/encrypted" : "text/plain", "partId": "1", "size": 4],
            "bodyValues": ["1": ["value": "Body \(id)", "isEncodingProblem": false, "isTruncated": false]],
            "textBody": encrypted ? [] : [["partId": "1", "type": "text/plain", "size": 4]], "htmlBody": [], "attachments": [],
        ]
        if let message = s.messages[id] {
            let isText = message.type.hasPrefix("text/")
            all["from"] = [["name": NSNull(), "email": message.from]]
            all["bodyStructure"] = ["type": message.type, "partId": "1", "size": message.raw.count]
            all["bodyValues"] = ["1": ["value": message.text, "isEncodingProblem": false, "isTruncated": false]]
            let header = { (name: String) -> String? in
                let head = String(decoding: message.raw, as: UTF8.self).components(separatedBy: "\r\n\r\n")[0]
                return head.components(separatedBy: "\r\n").first { $0.hasPrefix(name + ": ") }.map { String($0.dropFirst(name.count + 2)) }
            }
            // Raw headers, as `header:Name:asRaw:all`.
            for property in properties where property.hasPrefix("header:") {
                let name = property.split(separator: ":")[1].lowercased() + ":"
                let head = String(decoding: message.raw, as: UTF8.self).components(separatedBy: "\r\n\r\n")[0]
                let values = head.replacing("\r\n ", with: "\u{1}").components(separatedBy: "\r\n").filter { $0.lowercased().hasPrefix(name) }
                    .map { $0.dropFirst(name.count).replacing("\u{1}", with: "\r\n ") }
                if property.hasSuffix(":all") { all[property] = values } else { all[property] = values.last ?? NSNull() }
            }
            if properties.contains("headers") {
                let head = String(decoding: message.raw, as: UTF8.self).components(separatedBy: "\r\n\r\n")[0]
                all["headers"] = head.replacing("\r\n ", with: "\u{1}").replacing("\r\n\t", with: "\u{2}").components(separatedBy: "\r\n").compactMap { line -> [String: String]? in
                    guard let colon = line.firstIndex(of: ":") else { return nil }
                    let value = line[line.index(after: colon)...].replacing("\u{1}", with: "\r\n ").replacing("\u{2}", with: "\r\n\t")
                    return ["name": String(line[..<colon]), "value": String(value)]
                }
            }
            all["messageId"] = header("Message-ID").map { [$0.trimmingCharacters(in: ["<", ">"])] } ?? NSNull()
            if id.hasPrefix("x") || id.hasPrefix("draft") {
                if let subject = header("Subject") { all["subject"] = subject }
                if let to = header("To") { all["to"] = [["name": NSNull(), "email": to]] }
            }
            if id.hasPrefix("alias") {
                // These care about who it's from and to, so take both from the message: `Name <address>`.
                func addresses(_ name: String) -> [[String: Any]] {
                    (header(name) ?? "").components(separatedBy: ", ").filter { !$0.isEmpty }.map { entry in
                        guard let start = entry.range(of: " <", options: .backwards) else { return ["name": NSNull(), "email": entry] }
                        return ["name": entry[..<start.lowerBound].trimmingCharacters(in: ["\""]), "email": String(entry[start.upperBound...].dropLast())]
                    }
                }
                (all["subject"], all["preview"]) = (header("Subject") ?? "", message.text)
                (all["from"], all["to"], all["cc"]) = (addresses("From"), addresses("To"), addresses("Cc"))
            }
            if message.type.hasPrefix("text/html") { all["htmlBody"] = [["partId": "1", "type": "text/html", "size": message.raw.count]] }
            if id.hasPrefix("file") { all["attachments"] = [["blobId": "f1", "name": "notes.txt", "type": "text/plain", "size": 20]] }
            all["textBody"] = isText ? [["partId": "1", "type": message.type, "size": message.raw.count]] : []
        }
        return all.filter { $0.key == "id" || properties.contains($0.key) }
    }
}
