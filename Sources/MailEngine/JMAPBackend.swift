import Foundation
import JMAP

/// Maps the engine's needs onto JMAP Mail.
public struct JMAPBackend: MailBackend {
    private static let rowProperties = [
        "id", "threadId", "mailboxIds", "keywords", "receivedAt", "from", "to", "cc", "subject", "preview", "hasAttachment",
        "header:Content-Type:asRaw", "header:Delivered-To:asRaw:all", "header:X-AnonAddy-Original-Sender:asRaw:all",
    ]
    private static let correspondenceProperties = [
        "id", "mailboxIds", "keywords", "receivedAt", "from", "to", "cc", "bcc", "header:Delivered-To:asRaw:all",
        "header:X-AnonAddy-Original-Sender:asRaw:all",
    ]
    /// Only asked for where the sender looks like a forwarding service, because these are long.
    private static let relayProperties = [
        "id", "header:Authentication-Results:asRaw:all", "header:Received:asRaw:all", "header:X-SimpleLogin-Type:asRaw",
        "header:X-SimpleLogin-Original-From:asRaw",
    ]
    private static let contentProperties = [
        "id", "blobId", "from", "to", "cc", "bcc", "replyTo", "subject", "sentAt", "messageId", "references",
        "bodyStructure", "bodyValues", "textBody", "htmlBody", "attachments",
        "header:Autocrypt:asRaw:all", "header:Authentication-Results:asRaw:all", "header:Received:asRaw:all",
    ]
    private static let maxBodyBytes = 512 * 1024

    private let client: JMAPClient

    public init(client: JMAPClient) { self.client = client }

    public func features() async throws -> BackendFeatures {
        try await mapErrors {
            let account = try await client.mailAccount()
            let session = try await client.session()
            return BackendFeatures(
                supportsLabels: session.accounts[account]?.mail?.maxMailboxesPerEmail != 1, maxMessageBytes: session.limits.maxSizeUpload)
        }
    }

    public func labels() async throws -> [MailLabel] {
        try await mapErrors {
            var request = JMAPRequest()
            let get = request.add(Get<Mailbox>(try await client.mailAccount()))
            return Self.outline(try await client.send(request).value(get).list)
        }
    }

    public func page(of query: ListQuery, offset: Int, limit: Int) async throws -> (ListWindow, Rows) {
        try await mapErrors {
            let account = try await client.mailAccount()
            var request = JMAPRequest()
            let list = request.add(Self.emailQuery(query, account, offset, limit))
            let get = request.add(
                Get<Email>(account, ids: .reference(list.reference("/ids")), properties: Self.rowProperties))
            let threads = query.groupsConversations
                ? request.add(Get<EmailThread>(account, ids: .reference(get.reference("/list/*/threadId")))) : nil
            let response = try await client.send(request)
            let emails = try response.value(get)
            return (
                Self.window(try response.value(list)),
                Rows(
                    rows: await rows(emails.list), token: SyncToken(rawValue: emails.state),
                    conversations: try threads.map { Self.conversations(try response.value($0).list) } ?? [:]))
        }
    }

    public func window(of query: ListQuery, offset: Int, limit: Int) async throws -> ListWindow {
        try await mapErrors {
            var request = JMAPRequest()
            let list = request.add(Self.emailQuery(query, try await client.mailAccount(), offset, limit))
            return Self.window(try await client.send(request).value(list))
        }
    }

    public func rows(for ids: [MessageID]) async throws -> Rows {
        let (emails, state) = try await emails(ids, properties: Self.rowProperties)
        return Rows(rows: await rows(emails), token: SyncToken(rawValue: state))
    }

    private func rows(_ list: [Email]) async -> [MessageRow] {
        let relays = await relays(of: list)
        return list.map { Self.row($0, relays[$0.id]) }
    }

    private func relays(of list: [Email]) async -> [Id<Email>: Relay] {
        var relays: [Id<Email>: Relay] = [:]
        for email in list { relays[email.id] = Relay.read(Self.addresses(email.from), originalSender: email.anonAddySender ?? []) }
        if !relays.isEmpty {
            // Without an answer, the sender is shown as the message has it.
            let details = try? await emails(relays.keys.map { MessageID(rawValue: $0.rawValue) }, properties: Self.relayProperties).0
            let found = relays
            relays = [:]
            for email in details ?? [] {
                relays[email.id] = found[email.id]?.confirmed(
                    results: email.authenticationResults ?? [], received: email.receivedHeaders ?? [], type: email.simpleLoginType,
                    originalFrom: email.simpleLoginFrom)
            }
        }
        return relays
    }

    public func correspondence(of ids: [MessageID]) async throws -> [Correspondence] {
        let (emails, _) = try await emails(ids, properties: Self.correspondenceProperties)
        let relays = await relays(of: emails)
        return emails.map { email in
            Correspondence(
                id: MessageID(rawValue: email.id.rawValue), from: Self.addresses(email.from),
                to: Self.addresses(email.to) + Self.addresses(email.cc) + Self.addresses(email.bcc), deliveredTo: Self.deliveredTo(email),
                relay: relays[email.id], date: email.receivedAt ?? .distantPast, flags: Self.flags(email))
        }
    }

    public func currentToken() async throws -> SyncToken {
        try await mapErrors {
            var request = JMAPRequest()
            let get = request.add(Get<Email>(try await client.mailAccount(), ids: .value([]), properties: ["id"]))
            return SyncToken(rawValue: try await client.send(request).value(get).state)
        }
    }

    public func flags(for ids: [MessageID]) async throws -> [MessageID: MessageFlags] {
        let (emails, _) = try await emails(ids, properties: ["id", "mailboxIds", "keywords"])
        return Dictionary(emails.map { (MessageID(rawValue: $0.id.rawValue), Self.flags($0)) }) { $1 }
    }

    public func conversations(_ ids: [ConversationID]) async throws -> [ConversationID: [MessageID]] {
        try await mapErrors {
            let account = try await client.mailAccount()
            var found: [ConversationID: [MessageID]] = [:]
            for chunk in ids.chunked(try await client.session().limits.maxObjectsInGet) {
                var request = JMAPRequest()
                let get = request.add(Get<EmailThread>(account, ids: .value(chunk.map { Id($0.rawValue) })))
                found.merge(Self.conversations(try await client.send(request).value(get).list)) { $1 }
            }
            return found
        }
    }

    private static func conversations(_ threads: [EmailThread]) -> [ConversationID: [MessageID]] {
        Dictionary(threads.map { (ConversationID(rawValue: $0.id.rawValue), $0.emailIds.map { MessageID(rawValue: $0.rawValue) }) }) { $1 }
    }

    public func changes(since token: SyncToken) async throws -> MessageChanges {
        try await mapErrors {
            var request = JMAPRequest()
            let changes = request.add(Changes<Email>(try await client.mailAccount(), since: token.rawValue))
            let result: ChangesResponse<Email>
            do {
                result = try await client.send(request).value(changes)
            } catch JMAPError.method(let error) where error.type == "invalidArguments" {
                // Stalwart's answer to a state it doesn't recognize, for example after a restore.
                throw BackendError.cannotCalculateChanges
            }
            return MessageChanges(
                updated: result.updated.map { MessageID(rawValue: $0.rawValue) },
                removed: result.destroyed.map { MessageID(rawValue: $0.rawValue) }, added: result.created.map { MessageID(rawValue: $0.rawValue) },
                token: SyncToken(rawValue: result.newState), hasMore: result.hasMoreChanges)
        }
    }

    public func content(of id: MessageID) async throws -> MessageContent {
        try await mapErrors {
            var request = JMAPRequest()
            let get = request.add(
                Get<Email>(
                    try await client.mailAccount(), ids: .value([Id(id.rawValue)]),
                    properties: Self.contentProperties
                ).includingBodies(maxBytes: Self.maxBodyBytes))
            guard let email = try await client.send(request).value(get).list.first else {
                throw BackendError.notFound
            }
            return Self.content(email)
        }
    }

    public func headers(of id: MessageID) async throws -> String {
        try await mapErrors {
            var request = JMAPRequest()
            let get = request.add(Get<Email>(try await client.mailAccount(), ids: .value([Id(id.rawValue)]), properties: ["id", "headers"]))
            guard let headers = try await client.send(request).value(get).list.first?.headers else { throw BackendError.notFound }
            return HeaderText.make(headers.map { "\($0.name):\($0.value)" }.joined(separator: "\n"))
        }
    }

    public func download(_ id: AttachmentID) async throws -> Data {
        try await mapErrors {
            try await client.download(Id(id.rawValue), account: try await client.mailAccount())
        }
    }

    public func apply(_ changes: [MessageChange], to ids: [MessageID]) async throws {
        try await mapErrors {
            let account = try await client.mailAccount()
            let patches = changes.map(Self.patch)
            var failed: [MessageID: String] = [:]
            for chunk in ids.chunked(try await client.session().limits.maxObjectsInSet) {
                var request = JMAPRequest()
                let set = request.add(EmailSet(account, update: chunk.map { Id($0.rawValue) }, patches: patches))
                for (id, error) in try await client.send(request).value(set).notUpdated ?? [:] {
                    failed[MessageID(rawValue: id.rawValue)] = error.type
                }
            }
            if !failed.isEmpty { throw PartialFailure(failed: failed) }
        }
    }

    // MARK: - Sending

    public func saveDraft(_ message: Data) async throws -> MessageID {
        guard let drafts = try await labels().first(where: { $0.role == .drafts }) else { throw BackendError.rejected("noDrafts") }
        return try await mapSendErrors {
            let account = try await client.mailAccount()
            let blob = try await client.upload(message, type: "message/rfc822", account: account)
            var request = JMAPRequest()
            let new = request.add(
                EmailImport(account, blob: blob, into: Id(drafts.id.rawValue), keywords: [Keyword.draft, Keyword.seen]))
            return MessageID(rawValue: try await client.send(request).value(new).result.get().rawValue)
        }
    }

    public func draft(withMessageID id: String) async throws -> MessageID? {
        guard let drafts = try await labels().first(where: { $0.role == .drafts }) else { return nil }
        let newest = try await window(of: ListQuery(.label(drafts.id), groupsConversations: false), offset: 0, limit: 20)
        // Stalwart can't search by message id.
        let (emails, _) = try await emails(newest.ids, properties: ["id", "messageId"])
        return emails.first { $0.messageId?.first == id }.map { MessageID(rawValue: $0.id.rawValue) }
    }

    public func send(_ draft: MessageID, as identity: String) async throws {
        let labels = try await labels()
        func id(_ role: MailLabel.Role) -> Id<Mailbox>? { labels.first { $0.role == role }.map { Id($0.id.rawValue) } }
        var patches: [EmailPatch] = [.keyword(Keyword.draft, false)]
        if let sent = id(.sent) ?? id(.archive) ?? id(.inbox) {
            patches.append(.mailbox(sent, true))
            if let drafts = id(.drafts) { patches.append(.mailbox(drafts, false)) }
        }
        try await mapSendErrors {
            var request = JMAPRequest()
            let submission = request.add(EmailSubmissionSet(
                try await client.mailAccount(), send: Id(draft.rawValue), as: Id(identity), thenApply: patches))
            _ = try await client.send(request).value(submission).result.get()
        }
    }

    public func delivery(of id: MessageID) async throws -> Delivery? {
        try await mapErrors {
            let account = try await client.mailAccount()
            var request = JMAPRequest()
            let query = request.add(EmailSubmissionQuery(account, of: Id(id.rawValue)))
            let get = request.add(Get<EmailSubmission>(
                account, ids: .reference(query.reference("/ids")), properties: ["id", "deliveryStatus"]))
            let submissions = try await client.send(request).value(get).list
            guard !submissions.isEmpty else { return nil }
            let refused = submissions.flatMap { ($0.deliveryStatus ?? [:]).filter { $0.value.delivered == "no" }.keys }
            return Delivery(refused: Set(refused).sorted())
        }
    }

    public func delete(_ ids: [MessageID]) async throws {
        try await mapErrors {
            let account = try await client.mailAccount()
            var failed: [MessageID: String] = [:]
            for chunk in ids.chunked(try await client.session().limits.maxObjectsInSet) {
                var request = JMAPRequest()
                let set = request.add(EmailSet(account, destroy: chunk.map { Id($0.rawValue) }))
                // Already gone is fine.
                for (id, error) in try await client.send(request).value(set).notDestroyed ?? [:] where error.type != "notFound" {
                    failed[MessageID(rawValue: id.rawValue)] = error.type
                }
            }
            if !failed.isEmpty { throw PartialFailure(failed: failed) }
        }
    }

    public func identities() async throws -> [MailIdentity] {
        try await mapErrors {
            var request = JMAPRequest()
            let get = request.add(Get<Identity>(try await client.mailAccount()))
            return try await client.send(request).value(get).list.map {
                MailIdentity(id: $0.id.rawValue, name: $0.name, email: $0.email, signature: $0.textSignature)
            }
        }
    }

    public func createLabel(_ name: String) async throws -> LabelID {
        try await mapSendErrors {
            var request = JMAPRequest()
            let new = request.add(MailboxCreate(try await client.mailAccount(), name: name))
            return LabelID(rawValue: try await client.send(request).value(new).result.get().rawValue)
        }
    }

    /// Tells a refusal, which is final, from trouble that may pass.
    private func mapSendErrors<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await mapErrors(body)
        } catch let error as SetError where error.type != "rateLimit" {
            throw BackendError.rejected(error.type)
        } catch JMAPError.method(let error)
            where !["serverUnavailable", "serverFail", "serverPartialFail", "rateLimit"].contains(error.type)
        {
            throw BackendError.rejected(error.type)
        } catch JMAPError.http(let status) where (400..<500).contains(status) && status != 408 {
            throw BackendError.rejected(status == 413 ? "tooLarge" : "http \(status)")
        } catch JMAPError.problem(let type, _) where type.hasSuffix(":limit") == false {
            throw BackendError.rejected(type)
        }
    }

    public func pushes() -> AsyncThrowingStream<Void, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            do {
                let changes = try await mapErrors { try await client.stateChanges(types: ["Email", "Mailbox"]) }
                continuation.yield()
                for try await _ in changes { continuation.yield() }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    // MARK: - Helpers

    /// Splits by `maxObjectsInGet`. The returned state is the earliest one, so no change is missed.
    private func emails(_ ids: [MessageID], properties: [String]) async throws -> ([Email], state: String) {
        try await mapErrors {
            let account = try await client.mailAccount()
            var emails: [Email] = []
            var state: String?
            for chunk in ids.chunked(try await client.session().limits.maxObjectsInGet) {
                var request = JMAPRequest()
                let get = request.add(
                    Get<Email>(account, ids: .value(chunk.map { Id($0.rawValue) }), properties: properties))
                let result = try await client.send(request).value(get)
                emails += result.list
                state = state ?? result.state
            }
            return (emails, state ?? "")
        }
    }

    private func mapErrors<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch JMAPError.unauthorized {
            throw BackendError.needsSignIn
        } catch JMAPError.method(let error) where error.isCannotCalculateChanges {
            throw BackendError.cannotCalculateChanges
        }
    }

    private static func emailQuery(
        _ query: ListQuery, _ account: Id<Account>, _ offset: Int, _ limit: Int
    ) -> EmailQuery {
        EmailQuery(
            account, filter: filter(query.filter), collapseThreads: query.groupsConversations,
            position: offset, limit: limit)
    }

    private static func filter(_ filter: ListQuery.Filter) -> EmailFilter {
        switch filter {
        case .label(let id): .inMailbox(Id(id.rawValue))
        case .text(let v): .text(v)
        case .from(let v): .from(v)
        case .to(let v): .to(v)
        case .subject(let v): .subject(v)
        case .body(let v): .body(v)
        case .unread: .notKeyword(Keyword.seen)
        case .flagged: .hasKeyword(Keyword.flagged)
        case .hasAttachment: .hasAttachment(true)
        case .since(let date): .after(date)
        case .all(let f): .all(f.map(Self.filter))
        case .any(let f): .any(f.map(Self.filter))
        case .none(let f): .none(f.map(Self.filter))
        }
    }

    private static func window(_ result: EmailQueryResponse) -> ListWindow {
        ListWindow(
            ids: result.ids.map { MessageID(rawValue: $0.rawValue) },
            total: result.total ?? result.position + result.ids.count, version: result.queryState)
    }

    private static func patch(_ change: MessageChange) -> EmailPatch {
        switch change {
        case .setKeyword(let keyword, let on): .keyword(keyword, on)
        case .addLabel(let id): .mailbox(Id(id.rawValue), true)
        case .removeLabel(let id): .mailbox(Id(id.rawValue), false)
        }
    }

    private static func flags(_ email: Email) -> MessageFlags {
        MessageFlags(
            keywords: Set((email.keywords ?? [:]).lazy.filter(\.value).map { $0.key.lowercased() }),
            labels: Set((email.mailboxIds ?? [:]).lazy.filter(\.value).map { LabelID(rawValue: $0.key.rawValue) }))
    }

    private static func row(_ email: Email, _ relay: Relay?) -> MessageRow {
        let to = addresses(email.to) + addresses(email.cc)
        return MessageRow(
            id: MessageID(rawValue: email.id.rawValue), conversationID: ConversationID(rawValue: email.threadId ?? email.id.rawValue),
            from: Array(addresses(email.from).prefix(10)), subject: clipped(email.subject), preview: clipped(email.preview),
            receivedAt: email.receivedAt ?? .distantPast, hasAttachment: email.hasAttachment ?? false,
            encryption: .init(contentType: email.contentType, preview: email.preview ?? ""), recipients: to.prefix(50).map { $0.email.lowercased() },
            to: ReadableMessage.summary(to), deliveredTo: deliveredTo(email), relay: relay, flags: flags(email))
    }

    private static func deliveredTo(_ email: Email) -> [String] {
        (email.deliveredTo ?? []).prefix(5).flatMap { AddressList.parse(String($0.prefix(500))).addresses.map { $0.email.lowercased() } }
    }

    /// Senders control how long these are. Rows are drawn on the main thread, so keep them short.
    private static func clipped(_ text: String?) -> String {
        String((text ?? "").prefix(300)).replacing(/\s+/, with: " ")
    }

    private static func addresses(_ list: [EmailAddress]?) -> [MailAddress] {
        (list ?? []).map { MailAddress(name: $0.name, email: $0.email) }
    }

    private static func content(_ email: Email) -> MessageContent {
        let values = email.bodyValues ?? [:]
        func body(_ parts: [BodyPart]?, _ type: String) -> [BodyValue] {
            (parts ?? []).filter { $0.type == type }.compactMap { $0.partId.flatMap { values[$0] } }
        }
        let text = body(email.textBody, "text/plain")
        let html = body(email.htmlBody, "text/html")
        return MessageContent(
            id: MessageID(rawValue: email.id.rawValue), from: addresses(email.from), to: addresses(email.to),
            cc: addresses(email.cc), replyTo: addresses(email.replyTo), subject: email.subject ?? "",
            sentAt: email.sentAt, text: text.map(\.value).joined(separator: "\n"),
            html: html.isEmpty ? nil : html.map(\.value).joined(separator: "\n"),
            isTruncated: (text + html).contains(where: \.isTruncated),
            attachments: (email.attachments ?? []).compactMap { part in
                part.blobId.map {
                    .init(
                        id: AttachmentID(rawValue: $0.rawValue), name: part.name,
                        type: part.type ?? "application/octet-stream", size: part.size ?? 0, contentID: part.cid)
                }
            },
            protection: protection(email.bodyStructure),
            raw: email.blobId.map { AttachmentID(rawValue: $0.rawValue) }, bcc: addresses(email.bcc),
            messageID: email.messageId?.first, references: email.references,
            senderKey: SenderKey.find(
                from: addresses(email.from), autocrypt: email.autocryptHeaders ?? [], results: email.authenticationResults ?? [],
                received: email.receivedHeaders ?? []))
    }

    private static func protection(_ root: BodyPart?) -> MessageContent.Protection {
        switch root?.type?.lowercased() {
        case "multipart/encrypted": .openPGPEncrypted
        case "application/pkcs7-mime", "application/x-pkcs7-mime": .smime
        case "multipart/signed": .signed
        default: .none
        }
    }

    /// Flattens the mailbox tree into display order, with the inbox first. Mailboxes whose parent is
    /// missing or part of a cycle are listed at the end.
    static func outline(_ mailboxes: [Mailbox]) -> [MailLabel] {
        let known = Set(mailboxes.map(\.id))
        let children = Dictionary(grouping: mailboxes) { box in box.parentId.flatMap { known.contains($0) ? $0 : nil } }
        func rank(_ box: Mailbox) -> Int {
            let usual = ["inbox", "drafts", "sent", "archive", "junk", "trash"]
            return box.role.flatMap(usual.firstIndex) ?? usual.count
        }
        func order(_ a: Mailbox, _ b: Mailbox) -> Bool {
            if (a.role == "inbox") != (b.role == "inbox") { return a.role == "inbox" }
            if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
            // Stalwart gives every mailbox the same sort order, so fall back to the usual one.
            let (first, second) = (rank(a), rank(b))
            if first != second { return first < second }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        var result: [MailLabel] = []
        var visited: Set<Id<Mailbox>> = []
        func add(_ box: Mailbox, depth: Int) {
            guard visited.insert(box.id).inserted else { return }
            result.append(
                MailLabel(
                    id: LabelID(rawValue: box.id.rawValue), parentID: box.parentId.map { LabelID(rawValue: $0.rawValue) },
                    name: box.name, role: box.role.flatMap(MailLabel.Role.init), unread: box.unreadThreads,
                    total: box.totalThreads, depth: depth))
            for child in (children[box.id] ?? []).sorted(by: order) { add(child, depth: depth + 1) }
        }
        for root in (children[nil] ?? []).sorted(by: order) { add(root, depth: 0) }
        for box in mailboxes.sorted(by: order) { add(box, depth: 0) }
        return result
    }
}

extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: Swift.max(1, size)).map {
            Array(self[$0..<Swift.min($0 + Swift.max(1, size), count)])
        }
    }
}
