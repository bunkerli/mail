import Foundation
import IMAP

/// Gmail over IMAP and SMTP, with Google's additions for labels and conversations.
public struct GmailBackend: MailBackend {
    /// What Gmail takes through IMAP, which is a little less than through SMTP.
    private static let maxMessageBytes = 35_000_000
    private static let maxRecipients = 100
    private static let maxBodyBytes = 512 * 1024
    private static let rowHeaders = "FROM TO CC SUBJECT CONTENT-TYPE DELIVERED-TO X-ANONADDY-ORIGINAL-SENDER"
    /// How long Gmail may take to file a message it has accepted. Until then, not finding it means nothing.
    private static let filingTime: TimeInterval = 60

    private let access: GmailAccess
    private let mailbox: GmailMailbox
    private let filingTime: TimeInterval

    /// `file` keeps the index between starts, encrypted with `key`. Without it, it's collected again each time.
    public init(access: GmailAccess, file: URL? = nil, key: Data? = nil) { self.init(access: access, file: file, key: key, filingTime: Self.filingTime) }

    init(access: GmailAccess, file: URL?, key: Data?, filingTime: TimeInterval) {
        self.access = access
        self.filingTime = filingTime
        mailbox = GmailMailbox(access: access, file: file, key: key)
    }

    /// Kept with unsent mail, not in the system's cache folder, because it also notes what's being sent.
    public static func defaultFile(for account: AccountID = .first, isDevelopment: Bool = false) throws -> URL {
        try Outbox.defaultFile(for: account, isDevelopment: isDevelopment).deletingPathExtension().appendingPathExtension("index")
    }

    /// Finds out whether the account can be used at all.
    public func check() async throws { try await mapErrors { _ = try await mailbox.reloadFolders() } }

    public func erase() async {
        await access.disconnect()
        await mailbox.erase()
    }

    public func features() async throws -> BackendFeatures { BackendFeatures(supportsLabels: true, maxMessageBytes: Self.maxMessageBytes) }

    private func mapErrors<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch IMAPError.signIn { throw BackendError.needsSignIn } catch is IMAPError {
            // A refusal to something that's always allowed is trouble on their side, so it's worth another try.
            throw URLError(.badServerResponse)
        }
    }

    // MARK: - Lists

    public func labels() async throws -> [MailLabel] {
        try await mapErrors {
            try await mailbox.ready()
            return Self.outline(try await mailbox.reloadFolders(), await mailbox.counts())
        }
    }

    static func outline(_ folders: GmailMailbox.Folders, _ counts: [LabelID: GmailIndex.Count]) -> [MailLabel] {
        var roles: [String: MailLabel.Role] = [folders.inbox: .inbox, folders.all: .all]
        for (name, role) in [(folders.drafts, MailLabel.Role.drafts), (folders.sent, .sent), (folders.trash, .trash), (folders.junk, .junk), (folders.important, .important)] {
            if let name { roles[name] = role }
        }
        let order: [MailLabel.Role] = [.inbox, .important, .drafts, .sent, .all, .junk, .trash]
        // Starred mail is marked as such, so it needs no place of its own.
        let listed = folders.listed.filter { $0.name != folders.starred }, names = Set(listed.map(\.name))
        func parent(_ folder: IMAPSession.Listed) -> String? {
            guard roles[folder.name] == nil, let separator = folder.separator, !separator.isEmpty else { return nil }
            var parts = folder.name.components(separatedBy: separator)
            while parts.count > 1 {
                parts.removeLast()
                let name = parts.joined(separator: separator)
                if names.contains(name) { return name }
            }
            return nil
        }
        let children = Dictionary(grouping: listed, by: parent)
        var result: [MailLabel] = []
        func add(_ folder: IMAPSession.Listed, depth: Int) {
            let id = LabelID(rawValue: folder.name), above = parent(folder)
            var name = folder.name
            if let above { name = String(name.dropFirst(above.count + 1)) } else if roles[name] != nil, let separator = folder.separator {
                name = name.components(separatedBy: separator).last ?? name
            }
            result.append(
                MailLabel(
                    id: id, parentID: above.map(LabelID.init), name: roles[folder.name] == .inbox ? "Inbox" : MailboxName.decode(name), role: roles[folder.name],
                    unread: counts[id]?.unread ?? 0, total: counts[id]?.total ?? 0, depth: depth))
            guard depth < 20 else { return }
            for child in sorted(children[folder.name] ?? []) { add(child, depth: depth + 1) }
        }
        func sorted(_ list: [IMAPSession.Listed]) -> [IMAPSession.Listed] {
            list.sorted { a, b in
                let first = roles[a.name].flatMap(order.firstIndex) ?? order.count, second = roles[b.name].flatMap(order.firstIndex) ?? order.count
                return first != second ? first < second : MailboxName.decode(a.name).localizedStandardCompare(MailboxName.decode(b.name)) == .orderedAscending
            }
        }
        for folder in sorted(children[nil] ?? []) { add(folder, depth: 0) }
        return result
    }

    public func page(of query: ListQuery, offset: Int, limit: Int) async throws -> (ListWindow, Rows) {
        let window = try await window(of: query, offset: offset, limit: limit)
        let loaded = try await rows(for: window.ids)
        guard query.groupsConversations else { return (window, loaded) }
        let members = try await conversations(Array(Set(loaded.rows.map(\.conversationID))))
        return (window, Rows(rows: loaded.rows, token: loaded.token, conversations: members))
    }

    public func window(of query: ListQuery, offset: Int, limit: Int) async throws -> ListWindow {
        try await mapErrors {
            try await mailbox.ready()
            let (ids, version) = await mailbox.list(query, try await answers(to: query.filter))
            return ListWindow(ids: ids.dropFirst(offset).prefix(limit).map(MessageID.init(gmail:)), total: ids.count, version: version)
        }
    }

    /// Asks the server about the parts of a search that need a message's contents.
    private func answers(to filter: ListQuery.Filter) async throws -> [ListQuery.Filter: Set<UInt64>] {
        var questions: [ListQuery.Filter: [IMAPSession.Part]] = [:]
        func collect(_ filter: ListQuery.Filter) {
            switch filter {
            // In Gmail's own search, so that it finds what the user is used to.
            case .text(let text): questions[filter] = [.raw("X-GM-RAW "), .string("\"" + text.replacing("\"", with: " ") + "\"")]
            case .from(let text): questions[filter] = [.raw("FROM "), .string(text)]
            case .to(let text): questions[filter] = [.raw("TO "), .string(text)]
            case .subject(let text): questions[filter] = [.raw("SUBJECT "), .string(text)]
            case .body(let text): questions[filter] = [.raw("BODY "), .string(text)]
            case .hasAttachment: questions[filter] = [.raw("X-GM-RAW "), .string("has:attachment")]
            case .all(let filters), .any(let filters), .none(let filters): filters.forEach(collect)
            case .label, .unread, .flagged, .since: break
            }
        }
        collect(filter)
        guard !questions.isEmpty else { return [:] }
        let folders = try await mailbox.currentFolders()
        var found: [ListQuery.Filter: Set<UInt64>] = [:]
        for folder in GmailIndex.Folder.allCases {
            guard let name = folders.name(of: folder), folder == .all || Self.mayInclude(LabelID(rawValue: name), filter) else { continue }
            for (question, parts) in questions {
                let uids = try await access.use { session in
                    try await session.use(name)
                    return try await session.search([.raw("CHARSET UTF-8 ")] + parts)
                }
                found[question, default: []].formUnion(await mailbox.ids(of: uids, in: folder))
            }
        }
        return found
    }

    /// Whether messages with this label could match, going by the labels that the filter names.
    private static func mayInclude(_ label: LabelID, _ filter: ListQuery.Filter) -> Bool {
        switch filter {
        case .label(let wanted): wanted == label
        case .all(let filters): filters.allSatisfy { mayInclude(label, $0) }
        case .any(let filters): filters.contains { mayInclude(label, $0) }
        case .none(let filters): !filters.contains(.label(label))
        default: true
        }
    }

    // MARK: - Messages

    /// Runs `body` for each folder that has some of these messages, with that folder open.
    private func inFolders<T: Sendable>(
        _ ids: [MessageID], readOnly: Bool = true, _ body: @Sendable (IMAPSession, GmailIndex.Folder, [UInt32: UInt64]) async throws -> [T]
    ) async throws -> [T] {
        try await mailbox.ready()
        let wanted = ids.compactMap(\.gmail), folders = try await mailbox.currentFolders()
        var entries = await mailbox.entries(wanted)
        if entries.count < Set(wanted).count {
            // Something that's just come in, perhaps.
            try await mailbox.sync()
            entries = await mailbox.entries(wanted)
        }
        var result: [T] = []
        for (folder, entries) in Dictionary(grouping: entries, by: \.folder) {
            guard let name = folders.name(of: folder) else { continue }
            for chunk in entries.chunked(500) {
                result += try await access.use { session in
                    try await session.use(name, readOnly: readOnly)
                    return try await body(session, folder, Dictionary(chunk.map { ($0.uid, $0.id) }) { $1 })
                }
            }
        }
        return result
    }

    public func rows(for ids: [MessageID]) async throws -> Rows {
        try await mapErrors {
            let token = try await currentToken()
            guard !ids.isEmpty else { return Rows(rows: [], token: token) }
            struct Part: Sendable { let id: UInt64, uid: UInt32, thread: UInt64, flags: MessageFlags, date: Date, header: MIMEPart, structure: BodyStructure, preview: String }
            let folders = try await mailbox.currentFolders()
            let parts = try await inFolders(ids) { session, folder, _ in
                let items = GmailMailbox.items + " BODYSTRUCTURE BODY.PEEK[HEADER.FIELDS (\(Self.rowHeaders))]"
                let uids = await mailbox.entries(ids.compactMap(\.gmail)).filter { $0.folder == folder }.map(\.uid)
                let messages = try await session.fetch(UIDSet(uids).text, items)
                let structures = Dictionary(messages.map { ($0.uid, BodyStructure($0["BODYSTRUCTURE"])) }) { $1 }
                let previews = try await previews(of: structures, session)
                await mailbox.noticed(messages.compactMap { GmailMailbox.read($0, folder, folders) }, in: folder)
                return messages.compactMap { message -> Part? in
                    guard let found = GmailMailbox.read(message, folder, folders), let structure = structures[message.uid] else { return nil }
                    var index = GmailIndex()
                    index.put(found, in: folder)
                    return Part(
                        id: found.id, uid: message.uid, thread: found.thread, flags: index.flags(of: index.entries[found.id]!),
                        date: Date(timeIntervalSince1970: Double(found.date)), header: MIMEPart(message.first(startingWith: "BODY[HEADER")?.data ?? Data()),
                        structure: structure, preview: previews[message.uid] ?? "")
                }
            }
            let relays = await relays(of: parts.map { (MessageID(gmail: $0.id), $0.header) })
            let rows = parts.map { part in
                let id = MessageID(gmail: part.id), header = part.header
                let to = Self.addresses(header, "to") + Self.addresses(header, "cc")
                return MessageRow(
                    id: id, conversationID: ConversationID(gmail: part.thread), from: Array(Self.addresses(header, "from").prefix(10)),
                    subject: Self.clipped(EncodedWords.decode(header.header("subject") ?? "")), preview: Self.clipped(part.preview), receivedAt: part.date,
                    hasAttachment: part.structure.hasAttachment, encryption: MessageSecurity.Encryption(contentType: header.header("content-type"), preview: part.preview),
                    recipients: to.prefix(50).map { $0.email.lowercased() }, to: ReadableMessage.summary(to), deliveredTo: Self.deliveredTo(header), relay: relays[id], flags: part.flags)
            }
            // In the order they were asked for, like other servers do.
            let order = Dictionary(ids.enumerated().map { ($1, $0) }) { first, _ in first }
            return Rows(rows: rows.sorted { (order[$0.id] ?? 0) < (order[$1.id] ?? 0) }, token: token)
        }
    }

    /// The start of each message's text. Gmail doesn't offer it separately, so a little of the right part is loaded.
    private func previews(of structures: [UInt32: BodyStructure], _ session: IMAPSession) async throws -> [UInt32: String] {
        var parts: [String: [UInt32: BodyStructure.Leaf]] = [:]
        for (uid, structure) in structures {
            guard let leaf = structure.previewPart else { continue }
            // Web pages often start with a long style sheet.
            parts["BODY.PEEK[\(leaf.path)]<0.\(leaf.type == "text/html" ? 6_000 : 1_500)>", default: [:]][uid] = leaf
        }
        var result: [UInt32: String] = [:]
        for (item, leaves) in parts {
            for message in try await session.fetch(UIDSet(leaves.keys).text, item) {
                guard let leaf = leaves[message.uid], let data = message["BODY[\(leaf.path)]"]?.data else { continue }
                let text = MIMEPart(leaf.header + data).text
                result[message.uid] = leaf.type == "text/html" ? Self.plain(text) : text
            }
        }
        return result
    }

    /// A rough version of a web page's text. Only for one line in the list.
    private static func plain(_ html: String) -> String {
        html.replacing(/(?is)<(style|script|head|title)\b.*?(<\/\1>|$)/, with: " ").replacing(/(?s)<!--.*?(-->|$)/, with: " ")
            .replacing(/<[^>]*(>|$)/, with: " ").replacing("&nbsp;", with: " ").replacing("&lt;", with: "<").replacing("&gt;", with: ">")
            .replacing("&quot;", with: "\"").replacing("&#39;", with: "'").replacing(/&(zwnj|shy|#8204|#847|#173);/, with: "").replacing("&amp;", with: "&")
    }

    /// `headers` must include `From` and `X-AnonAddy-Original-Sender`.
    private func relays(of headers: [(MessageID, MIMEPart)]) async -> [MessageID: Relay] {
        var relays: [MessageID: Relay] = [:]
        for (id, header) in headers {
            relays[id] = Relay.read(Self.addresses(header, "from"), originalSender: header.headers("x-anonaddy-original-sender"))
        }
        guard !relays.isEmpty else { return [:] }
        let possible = relays
        // Without an answer, the sender is shown as the message has it.
        let items = "BODY.PEEK[HEADER.FIELDS (AUTHENTICATION-RESULTS RECEIVED X-SIMPLELOGIN-TYPE X-SIMPLELOGIN-ORIGINAL-FROM)]"
        let confirmed = try? await inFolders(Array(possible.keys)) { session, _, ids in
            try await session.fetch(UIDSet(ids.keys).text, items).compactMap { message -> (MessageID, Relay)? in
                guard let id = ids[message.uid].map(MessageID.init(gmail:)), let data = message.first(startingWith: "BODY[HEADER")?.data else { return nil }
                let header = MIMEPart(data)
                return possible[id]?.confirmed(
                    results: header.headers("authentication-results"), received: Self.received(header), type: header.header("x-simplelogin-type"),
                    originalFrom: header.header("x-simplelogin-original-from")).map { (id, $0) }
            }
        }
        return Dictionary(confirmed ?? []) { $1 }
    }

    /// Gmail notes its own inner workings above the line that says where a message came in.
    private static func received(_ header: MIMEPart) -> [String] {
        Array(header.headers("received").drop { $0.firstMatch(of: /^\s*by\s+[0-9a-fA-F]{1,4}:[0-9a-fA-F:]+\s/) != nil })
    }

    public func correspondence(of ids: [MessageID]) async throws -> [Correspondence] {
        try await mapErrors {
            let messages = try await inFolders(ids) { session, _, ids in
                try await session.fetch(UIDSet(ids.keys).text, "BODY.PEEK[HEADER.FIELDS (FROM TO CC BCC DELIVERED-TO X-ANONADDY-ORIGINAL-SENDER)]").compactMap { message in
                    ids[message.uid].map { ($0, MIMEPart(message.first(startingWith: "BODY[HEADER")?.data ?? Data())) }
                }
            }
            let relays = await relays(of: messages.map { (MessageID(gmail: $0), $1) })
            let entries = Dictionary(await mailbox.entries(messages.map(\.0)).map { ($0.id, $0) }) { $1 }, flags = await mailbox.flags(of: messages.map(\.0))
            return messages.compactMap { gmail, header in
                guard let entry = entries[gmail], let flags = flags[gmail] else { return nil }
                let id = MessageID(gmail: gmail)
                return Correspondence(
                    id: id, from: Self.addresses(header, "from"), to: ["to", "cc", "bcc"].flatMap { Self.addresses(header, $0) },
                    deliveredTo: Self.deliveredTo(header), relay: relays[id], date: Date(timeIntervalSince1970: Double(entry.date)), flags: flags)
            }
        }
    }

    public func currentToken() async throws -> SyncToken {
        try await mapErrors {
            try await mailbox.ready()
            return await mailbox.token
        }
    }

    public func flags(for ids: [MessageID]) async throws -> [MessageID: MessageFlags] {
        try await mapErrors {
            try await mailbox.ready()
            let flags = try await mailbox.refresh(ids.compactMap(\.gmail))
            return Dictionary(flags.map { (MessageID(gmail: $0), $1) }) { $1 }
        }
    }

    public func conversations(_ ids: [ConversationID]) async throws -> [ConversationID: [MessageID]] {
        try await mapErrors {
            try await mailbox.ready()
            let members = await mailbox.members(of: ids.compactMap(\.gmail))
            return Dictionary(members.map { (ConversationID(gmail: $0), $1.map(MessageID.init(gmail:))) }) { $1 }
        }
    }

    public func changes(since token: SyncToken) async throws -> MessageChanges {
        try await mapErrors {
            try await mailbox.sync()
            return try await mailbox.changes(since: token)
        }
    }

    // MARK: - Contents

    public func content(of id: MessageID) async throws -> MessageContent {
        try await mapErrors {
            let found = try await inFolders([id]) { session, _, ids in
                let uids = UIDSet(ids.keys).text
                guard let message = try await session.fetch(uids, "BODYSTRUCTURE BODY.PEEK[HEADER]").first,
                    let header = message["BODY[HEADER]"]?.data
                else { return [(Data(), Data(), false)] }
                let structure = BodyStructure(message["BODYSTRUCTURE"])
                // Texts and the description of each file, but not the files themselves.
                let items = structure.leaves.flatMap { leaf -> [String] in
                    (structure.isSingle ? [] : ["BODY.PEEK[\(leaf.path).MIME]"]) + (leaf.isText ? ["BODY.PEEK[\(leaf.path)]<0.\(Self.maxBodyBytes)>"] : [])
                }
                var parts: [String: Data] = [:], isCut = false
                for chunk in items.chunked(50) {
                    guard let message = try await session.fetch(uids, chunk.joined(separator: " ")).first else { break }
                    for leaf in structure.leaves {
                        for name in ["\(leaf.path).MIME", leaf.path] { message["BODY[\(name)]"]?.data.map { parts[name] = $0 } }
                    }
                }
                for leaf in structure.leaves where leaf.isText && leaf.size > (parts[leaf.path]?.count ?? 0) { isCut = true }
                return [(header, structure.assembled(header: header, parts), isCut)]
            }
            guard let (header, message, isCut) = found.first, !header.isEmpty else { throw BackendError.notFound }
            return Self.content(id, MIMEPart(header), MIMEPart(message), isCut)
        }
    }

    public func headers(of id: MessageID) async throws -> String {
        try await mapErrors {
            let found = try await inFolders([id]) { session, _, ids in
                [try await session.fetch(UIDSet(ids.keys).text, "BODY.PEEK[HEADER]").first?["BODY[HEADER]"]?.data]
            }
            guard let header = found.first ?? nil else { throw BackendError.notFound }
            // Headers should be ASCII. Anything else is shown as it would be in Latin-1, which can't fail.
            return HeaderText.make(String(validating: header.prefix(HeaderText.maxBytes + 1), as: UTF8.self)
                ?? String(decoding: header.prefix(HeaderText.maxBytes + 1).map { UInt16($0) }, as: UTF16.self))
        }
    }

    private static func content(_ id: MessageID, _ header: MIMEPart, _ root: MIMEPart, _ isCut: Bool) -> MessageContent {
        let contents = MIMEContents(root, limit: maxBodyBytes), from = addresses(header, "from")
        func ids(_ name: String) -> [String] { (header.header(name) ?? "").matches(of: /<([^<>\s]{1,500})>/).prefix(200).map { String($0.1) } }
        let protection: MessageContent.Protection = switch root.type.value {
        case "multipart/encrypted": .openPGPEncrypted
        case "application/pkcs7-mime", "application/x-pkcs7-mime": .smime
        case "multipart/signed": .signed
        default: .none
        }
        return MessageContent(
            id: id, from: from, to: addresses(header, "to"), cc: addresses(header, "cc"), replyTo: addresses(header, "reply-to"),
            subject: EncodedWords.decode(header.header("subject") ?? ""), sentAt: header.header("date").flatMap(date), text: contents.text,
            html: contents.html, isTruncated: contents.isTruncated || isCut,
            attachments: contents.attachments.prefix(500).compactMap { part in
                part.header(BodyStructure.pathHeader).map { path in
                    .init(
                        id: AttachmentID(rawValue: "\(id.rawValue)/\(path)"), name: part.fileName ?? (part.type.value == "message/rfc822" ? "Message.eml" : nil),
                        type: part.type.value, size: part.header(BodyStructure.sizeHeader).flatMap { Int($0) } ?? 0, contentID: part.contentID)
                }
            },
            protection: protection, raw: AttachmentID(rawValue: "\(id.rawValue)/raw"), bcc: addresses(header, "bcc"), messageID: ids("message-id").first,
            references: ids("references"),
            senderKey: SenderKey.find(
                from: from, autocrypt: header.headers("autocrypt"), results: header.headers("authentication-results"), received: received(header)))
    }

    public func download(_ id: AttachmentID) async throws -> Data {
        let pieces = id.rawValue.split(separator: "/")
        guard pieces.count == 2, pieces[1] == "raw" || pieces[1] == "whole" || pieces[1].split(separator: ".").allSatisfy({ UInt16($0) != nil }) else {
            throw BackendError.notFound
        }
        let path = String(pieces[1])
        // "whole" is a message that is nothing but a file, so its headers describe the file.
        let (header, body) = path == "whole" ? ("HEADER", "TEXT") : ("\(path).MIME", path)
        return try await mapErrors {
            let found = try await inFolders([MessageID(rawValue: String(pieces[0]))]) { session, _, ids -> [Data] in
                if path == "raw" { return try await session.fetch(UIDSet(ids.keys).text, "BODY.PEEK[]").compactMap { $0["BODY[]"]?.data } }
                return try await session.fetch(UIDSet(ids.keys).text, "BODY.PEEK[\(header)] BODY.PEEK[\(body)]").compactMap { message in
                    guard let description = message["BODY[\(header)]"]?.data, let data = message["BODY[\(body)]"]?.data else { return nil }
                    return MIMEPart(BodyStructure.closed(description) + data).decoded
                }
            }
            guard let data = found.first else { throw BackendError.notFound }
            return data
        }
    }

    // MARK: - Changing

    public func apply(_ changes: [MessageChange], to ids: [MessageID]) async throws {
        try await mapErrors {
            let folders = try await mailbox.currentFolders()
            let added = changes.compactMap { if case .addLabel(let id) = $0 { id.rawValue } else { nil } }
            let removed = changes.compactMap { if case .removeLabel(let id) = $0 { id.rawValue } else { nil } }
            let known = try await inFolders(ids, readOnly: false) { session, folder, messages -> [UInt64] in
                let uids = UIDSet(messages.keys)
                for case .setKeyword(let keyword, let on) in changes {
                    let flag: String? = switch keyword {
                    case Keyword.seen: "\\Seen"
                    case Keyword.flagged: "\\Flagged"
                    case Keyword.answered: "\\Answered"
                    case Keyword.forwarded: "$Forwarded"
                    // Gmail learns from what's moved to Spam, and knows drafts by itself.
                    default: nil
                    }
                    guard let flag else { continue }
                    do { try await session.store(uids, [.raw("\(on ? "+" : "-")FLAGS.SILENT (\(flag))")]) } catch let error as IMAPError {
                        // Not every server keeps marks that it doesn't know. This one is only nice to have.
                        if keyword != Keyword.forwarded { throw error }
                    }
                }
                // Labels that stand for a place. Gmail moves the message there itself, and it loses the rest.
                let place: GmailIndex.Folder? = added.contains(folders.trash ?? "") ? .trash : added.contains(folders.junk ?? "") ? .junk : nil
                if let place, place != folder {
                    await mailbox.moved(try await session.move(uids, to: folders.name(of: place)!), from: folder, to: place, folders)
                    return Array(messages.values)
                }
                var labels = added
                if folder != .all {
                    guard place == nil, let target = added.contains(folders.inbox) ? folders.inbox : added.first(where: { $0 != folders.all }) ?? added.first else {
                        return Array(messages.values)
                    }
                    _ = try await session.move(uids, to: target)
                    labels.removeAll { $0 == target || $0 == folders.all }
                    guard !labels.isEmpty else { return Array(messages.values) }
                    // They have other numbers now, so find them by their ids.
                    try await session.select(folders.all, readOnly: false)
                    for id in messages.values {
                        let found = UIDSet(try await session.search([.raw("X-GM-MSGID \(id)")]))
                        for label in labels { if let label = Self.label(label, folders) { try await session.store(found, [.raw("+X-GM-LABELS (")] + [label, .raw(")")]) } }
                    }
                    return Array(messages.values)
                }
                for (names, sign) in [(added, "+"), (removed, "-")] {
                    for name in names { if let label = Self.label(name, folders) { try await session.store(uids, [.raw("\(sign)X-GM-LABELS ("), label, .raw(")")]) } }
                }
                return Array(messages.values)
            }
            // Lists come from the index, so it has to know before anyone asks for them again.
            _ = try? await mailbox.refresh(known)
            let lost = Set(ids).subtracting(known.map(MessageID.init(gmail:)))
            if !lost.isEmpty { throw PartialFailure(failed: Dictionary(lost.map { ($0, "notFound") }) { $1 }) }
        }
    }

    /// How a label is written in changes. `nil` for what can't be put on or taken off.
    private static func label(_ name: String, _ folders: GmailMailbox.Folders) -> IMAPSession.Part? {
        switch name {
        case folders.inbox: .raw("\\Inbox")
        case folders.important: .raw("\\Important")
        case folders.all, folders.trash, folders.junk, folders.sent, folders.drafts: nil
        default: .string(name)
        }
    }

    public func createLabel(_ name: String) async throws -> LabelID {
        let name = MailboxName.encode(name)
        do { try await access.use { _ = try await $0.run([.raw("CREATE "), .string(name)]) } } catch IMAPError.refused(let code, _) {
            throw BackendError.rejected(code == "ALREADYEXISTS" ? "alreadyExists" : "invalidName")
        }
        return LabelID(rawValue: name)
    }

    /// Gmail deletes only what's in Trash or Spam. Anywhere else, deleting just takes a label off, so
    /// these have to be moved to the Trash first.
    public func delete(_ ids: [MessageID]) async throws {
        try await mapErrors {
            let folders = try await mailbox.currentFolders()
            guard folders.trash != nil else { throw BackendError.rejected("noTrash") }
            let here = await mailbox.entries(ids.compactMap(\.gmail))
            let elsewhere = here.filter { $0.folder == .all }.map { MessageID(gmail: $0.id) }
            if !elsewhere.isEmpty {
                try await apply([.addLabel(LabelID(rawValue: folders.trash!))], to: elsewhere)
                try await mailbox.sync()
            }
            let failed = try await inFolders(ids, readOnly: false) { session, folder, messages -> [UInt64] in
                // Never from a place where Gmail would do something else.
                guard folder != .all else { return Array(messages.values) }
                try await session.expunge(UIDSet(messages.keys))
                await mailbox.deleted(Array(messages.keys), from: folder)
                return []
            }
            if !failed.isEmpty { throw PartialFailure(failed: Dictionary(failed.map { (MessageID(gmail: $0), "notDeleted") }) { $1 }) }
        }
    }

    // MARK: - Sending

    public func saveDraft(_ message: Data) async throws -> MessageID {
        guard let drafts = try await mapErrors({ try await mailbox.currentFolders() }).drafts else { throw BackendError.rejected("noDrafts") }
        do {
            let id = try await access.use { session -> UInt64? in
                guard let uid = try await session.append(message, to: drafts, flags: "\\Draft \\Seen") else { return nil }
                try await session.select(drafts)
                return try await session.fetch("\(uid)", "X-GM-MSGID").first?["X-GM-MSGID"]?.number
            }
            // It's there, but there's no telling which one it is. The next try looks for it.
            guard let id else { throw URLError(.cannotParseResponse) }
            return MessageID(gmail: id)
        } catch IMAPError.refused(let code, _) {
            throw BackendError.rejected(code == "OVERQUOTA" ? "overQuota" : message.count > Self.maxMessageBytes || code == "TOOBIG" ? "tooLarge" : "draftRefused")
        }
    }

    public func draft(withMessageID id: String) async throws -> MessageID? {
        guard let drafts = try await mapErrors({ try await mailbox.currentFolders() }).drafts else { return nil }
        return try await find(id, in: drafts).map(MessageID.init(gmail:))
    }

    /// Looks at the newest messages one by one, because what's just come in may not be searchable yet, and
    /// searches for the rest.
    private func find(_ messageID: String, in folder: String) async throws -> UInt64? {
        try await mapErrors {
            try await access.use { session in
                let count = try await session.select(folder).count
                guard count > 0 else { return nil }
                let items = "X-GM-MSGID BODY.PEEK[HEADER.FIELDS (MESSAGE-ID X-GOOGLE-ORIGINAL-MESSAGE-ID)]"
                func match(_ messages: [IMAPSession.Fetched]) -> UInt64? {
                    messages.first { message in
                        let header = MIMEPart(message.first(startingWith: "BODY[HEADER")?.data ?? Data())
                        return ["message-id", "x-google-original-message-id"].contains { header.header($0)?.contains("<\(messageID)>") == true }
                    }?["X-GM-MSGID"]?.number
                }
                // These numbers count up without gaps, so this is the newest twenty.
                let newest = try await session.run([.raw("FETCH \(max(1, count - 19)):* (UID \(items))")]).data.compactMap(IMAPSession.Fetched.init)
                if let id = match(newest) { return id }
                let found = try await session.search([.raw("HEADER MESSAGE-ID "), .string(messageID)])
                return match(try await session.fetch(UIDSet(found.suffix(20)).text, items))
            }
        }
    }

    /// Gmail files the sent copy itself, as a new message. The draft is deleted afterwards.
    public func send(_ draft: MessageID, as identity: String) async throws {
        guard let folders = try? await mailbox.currentFolders() else { throw URLError(.notConnectedToInternet) }
        let message = try await download(AttachmentID(rawValue: draft.rawValue + "/raw")), header = MIMEPart(message)
        guard let sender = Self.addresses(header, "from").first?.email else { throw BackendError.rejected("noIdentity") }
        let recipients = Array(Set(["to", "cc", "bcc"].flatMap { Self.addresses(header, $0).map(\.email) })).sorted()
        guard recipients.count <= Self.maxRecipients else { throw BackendError.rejected("tooManyRecipients") }
        // Gmail doesn't refuse a sender it doesn't know. It puts the main address there instead, which would
        // give away whose alias it is.
        guard try await identities().contains(where: { $0.owns(sender) }) else { throw BackendError.rejected("forbiddenFrom") }
        guard let messageID = header.header("message-id")?.firstMatch(of: /<([^<>\s]+)>/).map({ String($0.1) }) else { throw BackendError.rejected("noMessageID") }

        do {
            try await SMTP.send(
                Self.withoutBcc(message), from: sender, to: recipients, access.opener, host: "smtp.gmail.com", user: access.user, password: access.currentPassword
            ) {
                // From here on, it may have been sent, whatever happens next.
                await mailbox.note(.init(messageID: messageID, date: .now, isDone: false), of: draft.rawValue)
            }
        } catch SMTPError.signIn {
            throw BackendError.needsSignIn
        } catch SMTPError.refused(let code, let text) {
            await mailbox.note(nil, of: draft.rawValue)
            throw BackendError.rejected(Self.reason(code, text))
        } catch SMTPError.unknown {
            guard try await wasFiled(messageID, since: .now, folders) else {
                await mailbox.note(nil, of: draft.rawValue)
                throw URLError(.networkConnectionLost)
            }
        } catch let error as URLError {
            // A clear "not now".
            await mailbox.note(nil, of: draft.rawValue)
            throw error
        }
        await mailbox.note(.init(messageID: messageID, date: .now, isDone: true), of: draft.rawValue)
        try? await delete([draft])
    }

    private static func reason(_ code: Int, _ text: String) -> String {
        // The longer code says more: 5.4.5 is the daily limit, and 5.1 is about addresses.
        let detail = text.prefixMatch(of: /5\.\d+\.\d+/).map { String($0.output) } ?? ""
        if detail == "5.4.5" || text.lowercased().contains("limit exceeded") { return "forbiddenToSend" }
        if detail.hasPrefix("5.1") || detail.isEmpty && [501, 550, 553].contains(code) { return "invalidRecipients" }
        if detail == "5.3.4" || detail.isEmpty && code == 552 { return "tooLarge" }
        return "\(code) \(detail)".trimmingCharacters(in: .whitespaces)
    }

    /// Looks for the sent copy until Gmail has had enough time to file it. Fails if that can't be found out.
    private func wasFiled(_ messageID: String, since: Date, _ folders: GmailMailbox.Folders) async throws -> Bool {
        // Better to hold a message back than to send it twice.
        guard let sent = folders.sent else { throw BackendError.rejected("noSentMail") }
        while true {
            let time = Date(timeIntervalSinceNow: 0)
            if try await find(messageID, in: sent) != nil { return true }
            if time.timeIntervalSince(since) > filingTime { return false }
            try await Task.sleep(for: .seconds(min(3, filingTime / 4)))
        }
    }

    public func delivery(of id: MessageID) async throws -> Delivery? {
        guard let handover = await mailbox.handover(of: id.rawValue) else { return nil }
        if !handover.isDone {
            let folders = try await mapErrors { try await mailbox.currentFolders() }
            guard try await wasFiled(handover.messageID, since: handover.date, folders) else {
                await mailbox.note(nil, of: id.rawValue)
                return nil
            }
            await mailbox.note(.init(messageID: handover.messageID, date: handover.date, isDone: true), of: id.rawValue)
            try? await delete([id])
        }
        // Gmail sends a message if someone can't be reached.
        return Delivery(refused: [])
    }

    private static func withoutBcc(_ message: Data) -> Data {
        var result = Data(capacity: message.count), position = message.startIndex, isHidden = false
        while position < message.endIndex {
            let end = message[position...].firstIndex(of: 0x0a).map { $0 + 1 } ?? message.endIndex
            let line = message[position..<end]
            if line == Data("\r\n".utf8) || line == Data("\n".utf8) { break }
            if line.first != 0x20, line.first != 0x09 { isHidden = String(decoding: line.prefix(4), as: UTF8.self).lowercased() == "bcc:" }
            if !isHidden { result += line }
            position = end
        }
        return result + message[position...]
    }

    /// Gmail doesn't list the user's other addresses here. But it only accepts them as senders once they're
    /// set up, so those in sent mail are the ones that work.
    public func identities() async throws -> [MailIdentity] {
        try await mapErrors {
            let folders = try await mailbox.currentFolders()
            var names: [String: String] = [:], order = [access.user.lowercased()]
            if let sent = folders.sent {
                let messages = try await access.use { session -> [IMAPSession.Fetched] in
                    let count = try await session.select(sent).count
                    guard count > 0 else { return [] }
                    return try await session.run([.raw("FETCH \(max(1, count - 499)):* (UID BODY.PEEK[HEADER.FIELDS (FROM)])")]).data.compactMap(IMAPSession.Fetched.init)
                }
                for message in messages.sorted(by: { $0.uid > $1.uid }) {
                    guard let from = Self.addresses(MIMEPart(message.first(startingWith: "BODY[HEADER")?.data ?? Data()), "from").first else { continue }
                    let email = from.email.lowercased()
                    if !order.contains(email) { order.append(email) }
                    if names[email] == nil, let name = from.name, name.lowercased() != email { names[email] = name }
                }
            }
            return order.prefix(50).map { MailIdentity(id: $0, name: names[$0] ?? "", email: $0, signature: "") }
        }
    }

    // MARK: - Following

    /// New mail is reported at once. For anything else, such as mail read on a phone, Gmail has to be asked.
    public func pushes() -> AsyncThrowingStream<Void, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            do {
                try await mapErrors {
                    let folders = try await mailbox.currentFolders()
                    try await mailbox.ready()
                    continuation.yield()
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            while !Task.isCancelled {
                                while try await mailbox.collectMore() { continuation.yield() }
                                continuation.yield()
                                // It may have to start over one day.
                                try await Task.sleep(for: .seconds(120))
                            }
                        }
                        group.addTask {
                            let session = try await access.connect()
                            defer { session.close() }
                            guard await session.capabilities.contains("IDLE") else { throw URLError(.badServerResponse) }
                            while !Task.isCancelled {
                                try await session.select(folders.inbox)
                                continuation.yield()
                                try await session.idle(for: .seconds(90))
                            }
                        }
                        // The first to fail ends the other. `waitForAll` would let it go on.
                        while try await group.next() != nil {}
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    // MARK: - Helpers

    static func addresses(_ header: MIMEPart, _ name: String) -> [MailAddress] {
        guard let text = header.header(name) else { return [] }
        let (addresses, invalid) = AddressList.parse(text)
        if addresses.isEmpty, name == "from", let first = invalid.first {
            // Show what it says, rather than nothing.
            return [MailAddress(name: nil, email: clipped(EncodedWords.decode(first)))]
        }
        return addresses.prefix(1_000).map { MailAddress(name: $0.name.map { clipped(EncodedWords.decode($0)) }, email: $0.email) }
    }

    private static func deliveredTo(_ header: MIMEPart) -> [String] {
        header.headers("delivered-to").prefix(5).flatMap { AddressList.parse(String($0.prefix(500))).addresses.map { $0.email.lowercased() } }
    }

    /// Senders control how long these are. Rows are drawn on the main thread, so keep them short.
    private static func clipped(_ text: String) -> String { String(text.prefix(300)).replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespaces) }

    private static func date(_ text: String) -> Date? {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        let text = text.replacing(/\s*\(.*\)\s*$/, with: "").trimmingCharacters(in: .whitespaces)
        for pattern in ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z", "EEE, d MMM yyyy HH:mm:ss zzz"] {
            format.dateFormat = pattern
            if let date = format.date(from: text) { return date }
        }
        return nil
    }
}

/// How a message is put together, as the server describes it, without its contents.
struct BodyStructure: Sendable {
    /// Added to each part, above anything the sender wrote, so that the parts can be told apart after parsing.
    static let pathHeader = "x-bunkerli-part", sizeHeader = "x-bunkerli-size"
    private static let maxLeaves = 500, maxDepth = 12

    struct Leaf: Sendable {
        /// The part's number on the server, such as `1.2`.
        let path: String
        let type: String, charset: String?, encoding: String, size: Int
        let isAttachment: Bool, hasName: Bool, isInline: Bool
        var isText: Bool { (type == "text/plain" || type == "text/html") && !isAttachment }
        var header: Data {
            let charset = (charset ?? "utf-8").filter { $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }
            let encoding = encoding.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            return Data("Content-Type: text/plain; charset=\(charset)\r\nContent-Transfer-Encoding: \(encoding)\r\n\r\n".utf8)
        }
    }

    private indirect enum Node: Sendable { case leaf(Leaf), multipart(String, [Node]) }
    private let root: Node
    private(set) var leaves: [Leaf] = []

    init(_ value: IMAPValue?) {
        var leaves: [Leaf] = []
        root = Self.read(value, path: [], depth: 0, &leaves)
        self.leaves = leaves
    }

    /// The message is a single part, so it has no descriptions of its own.
    var isSingle: Bool { if case .leaf = root { true } else { false } }
    var hasAttachment: Bool {
        leaves.contains { leaf in
            guard !["application/pgp-signature", "application/pkcs7-signature", "application/x-pkcs7-signature", "application/pgp-encrypted"].contains(leaf.type) else { return false }
            return leaf.isAttachment || leaf.hasName && !leaf.isInline
        }
    }
    var previewPart: Leaf? { leaves.first { $0.isText && $0.type == "text/plain" } ?? leaves.first(where: \.isText) }

    private static func read(_ value: IMAPValue?, path: [Int], depth: Int, _ leaves: inout [Leaf]) -> Node {
        let values = value?.list ?? []
        if case .list = values.first, depth < maxDepth {
            let parts = values.prefix { $0.list != nil }
            var children: [Node] = []
            for (index, part) in parts.enumerated() where leaves.count < maxLeaves { children.append(read(part, path: path + [index + 1], depth: depth + 1, &leaves)) }
            let subtype = (values.dropFirst(parts.count).first?.text ?? "mixed").lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            return .multipart(subtype, children)
        }
        func text(_ index: Int) -> String? { index < values.count ? values[index].text : nil }
        let type = "\(text(0) ?? "text")/\(text(1) ?? "plain")".lowercased()
        var parameters: [String: String] = [:]
        let list = values.count > 2 ? values[2].list ?? [] : []
        for index in stride(from: 0, to: list.count - 1, by: 2) { parameters[list[index].text?.lowercased() ?? ""] = list[index + 1].text }
        // Where it is depends on the kind of part, because some have more to say before it.
        let first = type.hasPrefix("text/") ? 9 : type == "message/rfc822" ? 11 : 8
        let disposition = first < values.count ? values[first].list ?? [] : []
        let names = (disposition.count > 1 ? disposition[1].list ?? [] : []).compactMap { $0.text?.lowercased() }
        let leaf = Leaf(
            path: path.isEmpty ? "1" : path.map(String.init).joined(separator: "."), type: type, charset: parameters["charset"],
            encoding: (text(5) ?? "7bit").lowercased(), size: text(6).flatMap { Int($0) } ?? 0,
            isAttachment: disposition.first?.text?.lowercased() == "attachment",
            hasName: names.contains { $0.hasPrefix("filename") } || parameters.keys.contains { $0.hasPrefix("name") },
            isInline: values.count > 3 && values[3] != .null && disposition.first?.text?.lowercased() == "inline")
        leaves.append(leaf)
        return .leaf(leaf)
    }

    /// Puts the message together from the parts that were loaded, so that it can be read like any other.
    /// What wasn't loaded is empty.
    func assembled(header: Data, _ parts: [String: Data]) -> Data {
        func mark(_ leaf: Leaf) -> Data {
            let size = leaf.encoding == "base64" ? leaf.size / 78 * 57 + leaf.size % 78 * 3 / 4 : leaf.size
            return Data("\(Self.pathHeader): \(isSingle ? "whole" : leaf.path)\r\n\(Self.sizeHeader): \(size)\r\n".utf8)
        }
        func join(_ node: Node) -> Data {
            switch node {
            case .leaf(let leaf):
                return mark(leaf) + Self.closed(isSingle ? header : parts[leaf.path + ".MIME"] ?? Data()) + (parts[leaf.path] ?? Data())
            case .multipart(let type, let children):
                let boundary = "bunkerli-" + UUID().uuidString
                var result = Data("Content-Type: multipart/\(type); boundary=\"\(boundary)\"\r\n\r\n".utf8)
                for child in children { result += Data("--\(boundary)\r\n".utf8) + join(child) + Data("\r\n".utf8) }
                return result + Data("--\(boundary)--\r\n".utf8)
            }
        }
        return join(root)
    }

    /// Headers with exactly one empty line at the end.
    static func closed(_ header: Data) -> Data {
        var header = header
        while let last = header.last, last == 0x0a || last == 0x0d { header.removeLast() }
        return header.isEmpty ? Data("\r\n".utf8) : header + Data("\r\n\r\n".utf8)
    }
}

extension MessageSecurity.Encryption {
    /// What a message's type and the start of its text say about it.
    init(contentType: String?, preview: String) {
        let type = (contentType ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if type.hasPrefix("multipart/encrypted") { self = .openPGP; return }
        // The same type is used for signed mail.
        if type.hasPrefix("application/pkcs7-mime") || type.hasPrefix("application/x-pkcs7-mime") { self = type.contains("signed-data") ? .none : .smime; return }
        self = preview.drop(while: \.isWhitespace).hasPrefix("-----BEGIN PGP MESSAGE-----") ? .openPGP : .none
    }
}
