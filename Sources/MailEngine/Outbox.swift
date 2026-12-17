import Foundation
import MailCrypto
import UniformTypeIdentifiers

/// What the window for writing a message observes, apart from the text being typed there.
public struct DraftStatus: Sendable {
    public enum Problem: Sendable, Equatable {
        case noRecipients, noIdentity, tooLarge
        /// The first few entries that aren't addresses, as typed.
        case invalidRecipients([String])
        case unreadableFile(String)
        case cantAttachFolder(String)
        /// The files of the original message or draft couldn't be loaded.
        case missingFiles
        /// It was going to be encrypted, or has to be, and now it can't.
        case cantEncrypt(EncryptionStatus.Obstacle)
    }

    public var attachments: [Draft.Attachment] = []
    public var isAddingFiles = false
    public var problem: Problem?
    public var encryption = EncryptionStatus.undecided
    /// It quotes an encrypted message, so it can't be sent in any other way.
    public var needsEncryption = false
    /// `nil` while it's being found out.
    public var recipientKeys: RecipientKeys?
    /// Who addresses of forwarding services really reach, as "Ada <ada@example.org> via shop@alias.example".
    public var relayed: [String] = []
    public init() {}
    init(
        attachments: [Draft.Attachment], isAddingFiles: Bool, problem: Problem?, encryption: EncryptionStatus = .undecided,
        needsEncryption: Bool = false, recipientKeys: RecipientKeys? = nil
    ) {
        self.attachments = attachments; self.isAddingFiles = isAddingFiles; self.problem = problem; self.encryption = encryption
        self.needsEncryption = needsEncryption; self.recipientKeys = recipientKeys
    }
}

/// A message on its way out, or one that got stuck.
public struct OutgoingItem: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        case savingDraft, sending
        /// Goes out at this time, unless the user takes it back first.
        case held(until: Date)
        /// The server can't be reached. It's tried again by itself.
        case waiting
        /// The server said no, and gave this reason.
        case failed(String, wasSending: Bool)
        /// Sent, but these addresses didn't accept it.
        case undelivered([String])
    }

    public let id: UUID
    public let subject: String
    public let state: State
    public var needsAttention: Bool { switch state { case .failed, .undelivered: true; default: false } }
}

public struct OutboxSnapshot: Sendable {
    public static let empty = OutboxSnapshot(items: [], total: 0)
    /// The first few, with those that need attention on top.
    public let items: [OutgoingItem]
    public let total: Int
}

/// Looks after messages being written, and delivers them to the server.
///
/// Everything here is written to disk before it's acted on, so neither a crash nor a lost connection
/// loses a message or sends it twice. Once the server has a draft or sent message, it's removed here.
public actor Outbox {
    fileprivate enum Stage: Codable, Equatable {
        case editing
        /// Waiting to be uploaded, the second one also to be sent. The message gets this id, to find
        /// it again if the answer is lost.
        case savingDraft(attempt: UUID)
        case queued(attempt: UUID)
        /// Uploaded, and possibly already sent.
        case submitting(MessageID)
        /// Accepted by the server. What's left is tidying up.
        case sent(MessageID)
        case failed(String, wasSending: Bool)
        case undelivered([String])
    }

    private struct Item: Codable {
        var draft: Draft
        var stage: Stage
        var date: Date
        /// What the user was told when they let go of it. `nil` if that was still open.
        var isEncrypted: Bool?
        /// Until then, nothing has left this device, so the user can take it back.
        var sendAfter: Date?
    }

    private struct Editor {
        var output = LatestValue(DraftStatus())
        /// Unsaved changes compared to this decide whether there's anything to keep.
        var original: Draft
        var adding = 0
        var saving: Task<Void, Never>?
        var encryption = EncryptionStatus.undecided
        var checking: Task<Void, Never>?
        var recipientKeys: RecipientKeys?
    }

    private static let maxShown = 50
    /// How far a text can grow. Past this, Bunkerli Mail is the wrong tool.
    private static let maxTextBytes = 5 << 20

    let backend: any MailBackend
    private let account: MailAccount
    private let storage: Storage
    private let deliveryChecks: [Duration]
    private let undoPeriod: TimeInterval
    /// Something changed since the last step, so it's no time to wait.
    private var hasNews = false
    /// Without it, nothing gets encrypted.
    public nonisolated let keys: KeyFinder?

    private var items: [UUID: Item] = [:]
    private var order: [UUID] = []
    private var editors: [UUID: Editor] = [:]
    private var working: UUID?
    private var isOffline = false
    /// Uploads that were never tried, so there's no need to ask the server about them.
    private var untried: Set<UUID> = []
    /// What the server lists, and the same with the user's main address first and their other aliases.
    private var listedIdentities: [MailIdentity] = []
    private var identityList: [MailIdentity] = []
    private var aliases = AliasSettings()
    private var mainAddress = ""
    private var maxMessageBytes = 25 << 20
    private var output = LatestValue(OutboxSnapshot.empty)
    private var identityOutput = LatestValue<[MailIdentity]>([])
    private var listedOutput = LatestValue<[MailIdentity]>([])
    private var loading: Task<Void, Never>?
    private var following: Task<Void, Never>?
    private var followingKeys: Task<Void, Never>?
    private var delivering: Task<Void, Never>?
    private var pause: Task<Void, any Error>?
    private var checks: [UUID: Task<Void, Never>] = [:]
    private var isClosed = false

    /// `file` and `key` say where to keep unsent mail, and may be missing to keep it in memory only.
    /// Sent messages wait for `undoPeriod` seconds before they go out.
    public init(
        backend: any MailBackend, account: MailAccount, keys: KeyFinder? = nil, file: URL? = nil, key: Data? = nil, undoPeriod: TimeInterval = 10
    ) {
        self.init(
            backend: backend, account: account, keys: keys, file: file, key: key, deliveryChecks: [.seconds(2), .seconds(15)], undoPeriod: undoPeriod)
    }

    init(
        backend: any MailBackend, account: MailAccount, keys: KeyFinder? = nil, file: URL?, key: Data?, deliveryChecks: [Duration],
        undoPeriod: TimeInterval = 0
    ) {
        self.undoPeriod = undoPeriod
        self.keys = keys
        self.backend = backend
        self.account = account
        self.deliveryChecks = deliveryChecks
        storage = Storage(file: file, key: key)
    }

    /// Unlike the cache, this isn't in a folder that the system may empty.
    public static func defaultFile(for account: AccountID = .first, isDevelopment: Bool = false) throws -> URL {
        let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "Bunkerli Mail")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: (isDevelopment ? "development" : "unsent") + MailCache.suffix(account) + ".outbox")
    }

    // MARK: - Reading

    public func snapshots() -> AsyncStream<OutboxSnapshot> { output.subscribe() }
    /// The addresses to write from.
    public func identities() -> AsyncStream<[MailIdentity]> { identityOutput.subscribe() }
    /// Only those that the server knows about.
    public func serverIdentities() -> AsyncStream<[MailIdentity]> { listedOutput.subscribe() }

    /// Answers to mail that came through an alias are written from that alias, also if the server
    /// doesn't list it. If the server refuses that, the message stays here and the user is told. It
    /// never goes out from the main address instead, because that would give it away.
    public func setAliases(_ settings: AliasSettings, main: String) {
        (aliases, mainAddress) = (settings, main)
        updateIdentities()
    }

    private func updateIdentities() {
        let main = listedIdentities.first { $0.email.caseInsensitiveCompare(mainAddress) == .orderedSame }
        var list = (main.map { [$0] } ?? []) + listedIdentities.filter { $0 != main }
        if let base = list.first {
            for address in aliases.added where !list.contains(where: { $0.owns(address) }) {
                list.append(MailIdentity(id: base.id, name: base.name, email: address, signature: base.signature))
            }
        }
        if list != identityList {
            identityList = list
            identityOutput.send(list)
        }
        if listedIdentities != listedOutput.value { listedOutput.send(listedIdentities) }
    }

    func currentIdentities() -> [MailIdentity] { identityList }

    /// Messages that exist only on this device.
    public func unsentCount() async -> Int {
        await load()
        return items.values.count { if case .undelivered = $0.stage { false } else if case .sent = $0.stage { false } else { true } }
    }

    // MARK: - Writing

    /// Opens a new, empty message.
    public func compose() async -> Draft {
        await load()
        return open(.new(from: identityList))
    }

    /// Opens an answer to a message. When passing one on, its files follow in the background.
    public func compose(_ kind: Draft.Kind, _ message: ReadableMessage) async -> Draft {
        await load()
        let draft = open(await begin(kind, message))
        if kind == .forward, !draft.leavesOutOriginal { copyFiles(of: message, to: draft.id) }
        return draft
    }

    /// Quotes an encrypted message only in an encrypted one. An answer goes to people we know, so if one
    /// of them has no key, it leaves the original out instead. Whoever passes a message on wants it
    /// in there, and chooses the recipients later.
    private func begin(_ kind: Draft.Kind, _ message: ReadableMessage) async -> Draft {
        if message.security.encryption != .none, message.isReadable, let keys {
            let draft = await Draft.make(kind, message, from: identityList, quotesEncrypted: true)
            if kind == .forward { return draft }
            if message.isSafeToQuote, await keys.plan(for: draft, waitingUpTo: .seconds(3)).isEncrypted { return draft }
        }
        return await Draft.make(kind, message, from: identityList)
    }

    /// Opens a draft from the server. `nil` if part of it is missing here, as saving it would lose that.
    public func edit(_ message: ReadableMessage) async -> Draft? {
        await load()
        guard message.isReadable, !message.isTruncated else { return nil }
        if let open = items.values.first(where: { $0.draft.saved == message.id }) { return open.stage == .editing ? open.draft : nil }
        let draft = open(await Draft.editing(message, identities: identityList))
        copyFiles(of: message, to: draft.id)
        return draft
    }

    /// Opens a message that hasn't gone out yet. `nil` if it's too late.
    public func reopen(_ id: UUID) async -> Draft? {
        await load()
        guard let item = items[id], working != id else { return nil }
        switch item.stage {
        case .editing, .savingDraft, .queued, .failed: break
        // It may have been sent, or certainly was.
        case .submitting, .sent, .undelivered: return nil
        }
        guard editors[id] == nil else { return item.draft }
        items[id]!.stage = .editing
        items[id]!.sendAfter = nil
        // Compared to an empty message, so closing it again saves it.
        editors[id] = Editor(original: Draft(id: id))
        items[id]!.isEncrypted = nil
        await persist(id)
        publish()
        updateStatus(id)
        checkEncryption(id, after: .zero)
        return items[id]?.draft
    }

    public func status(of id: UUID) -> AsyncStream<DraftStatus> {
        guard editors[id] != nil else { return AsyncStream { $0.finish() } }
        return editors[id]!.output.subscribe()
    }

    public enum Change: Sendable {
        case from(MailIdentity), to(String), cc(String), bcc(String), subject(String)
        /// Replaces part of the text, with a position and length in UTF-16 units.
        case text(at: Int, length: Int, with: String)
    }

    /// Called for every key press, so it costs no more than the change itself on the main thread.
    public func apply(_ change: Change, to id: UUID) {
        guard editors[id] != nil, items[id]?.stage == .editing else { return }
        switch change {
        case .from(let value): items[id]!.draft.from = value
        case .to(let value): items[id]!.draft.to = value
        case .cc(let value): items[id]!.draft.cc = value
        case .bcc(let value): items[id]!.draft.bcc = value
        case .subject(let value): items[id]!.draft.subject = value
        case .text(let position, let length, let text):
            let current = items[id]!.draft.text as NSString
            let range = NSRange(location: position, length: length)
            guard position >= 0, length >= 0, range.upperBound <= current.length else { return }
            items[id]!.draft.text = current.replacingCharacters(in: range, with: text)
        }
        if editors[id]!.output.value.problem != nil { updateStatus(id) }
        switch change {
        // Someone may still be typing an address, so don't look up every stage of it.
        case .from, .to, .cc, .bcc: checkEncryption(id, after: .seconds(1))
        case .subject, .text: break
        }
        saveSoon(id)
    }

    /// Copies files into the message. Later changes to them don't matter.
    /// The contents of something dropped, pasted or picked, which has no file of its own.
    public struct FileCopy: Sendable {
        public let name: String, type: String
        /// `nil` if it's too large to even try.
        public let data: Data?

        /// Reads a file that's about to go again.
        public init(reading file: URL) throws {
            name = file.lastPathComponent
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
            type = values.contentType?.preferredMIMEType ?? "application/octet-stream"
            data = values.fileSize ?? 0 <= 200 << 20 ? try Data(contentsOf: file) : nil
        }

        public init(name: String, type: String, data: Data?) { (self.name, self.type, self.data) = (name, type, data) }
    }

    public func attach(_ copies: [FileCopy], to id: UUID) async {
        guard editors[id] != nil else { return }
        editors[id]!.adding += 1
        updateStatus(id)
        var problem: DraftStatus.Problem?
        for copy in copies {
            guard let data = copy.data, data.count <= maxFileBytes - totalBytes(id) else { problem = .tooLarge; break }
            _ = await add(data, name: copy.name, type: copy.type, to: id)
        }
        guard editors[id] != nil else { return }
        editors[id]!.adding -= 1
        updateStatus(id, problem)
    }

    public func attach(_ files: [URL], to id: UUID) async {
        guard editors[id] != nil else { return }
        editors[id]!.adding += 1
        updateStatus(id)
        var problem: DraftStatus.Problem?
        for file in files {
            let name = file.lastPathComponent
            do {
                let room = maxFileBytes - totalBytes(id)
                guard let (data, type) = try await Self.read(file, limit: room) else { problem = .tooLarge; break }
                _ = await add(data, name: name, type: type, to: id)
            } catch is IsFolder {
                problem = .cantAttachFolder(name)
            } catch {
                problem = .unreadableFile(name)
            }
        }
        guard editors[id] != nil else { return }
        editors[id]!.adding -= 1
        updateStatus(id, problem)
    }

    public func removeAttachment(_ attachment: UUID, from id: UUID) async {
        guard editors[id] != nil else { return }
        items[id]?.draft.attachments.removeAll { $0.id == attachment }
        await persist(id)
        await storage.remove(["file \(attachment)"])
        updateStatus(id)
    }

    /// Hands the message over for sending. Returns false if something is missing, which its status explains.
    public func send(_ id: UUID) async -> Bool {
        guard let editor = editors[id], let item = items[id], editor.adding == 0 else { return false }
        if let problem = problem(with: item.draft) {
            updateStatus(id, problem)
            return false
        }
        let encryption = await decideEncryption(id)
        // Finding keys can take a moment, and the window is still open.
        guard encryption != .undecided, editors[id]?.adding == 0, let draft = items[id]?.draft else { return false }
        if let problem = problem(with: draft) {
            updateStatus(id, problem)
            return false
        }
        let isEncrypted = if case .encrypted = encryption { true } else { false }
        if case .notEncrypted(let obstacle) = encryption, draft.needsEncryption || editor.encryption.isEncrypted {
            // Never do less than the window said. If it doesn't have to be encrypted, sending it again
            // is the user's decision.
            updateStatus(id, .cantEncrypt(obstacle))
            return false
        }
        if isEncrypted, totalBytes(id) > maxFileBytes / 100 * 73 {
            updateStatus(id, .tooLarge)
            return false
        }
        items[id]!.isEncrypted = isEncrypted
        items[id]!.sendAfter = undoPeriod > 0 ? Date(timeIntervalSinceNow: undoPeriod) : nil
        close(id, .queued(attempt: newAttempt()))
        await persist(id)
        deliver()
        return true
    }

    /// Stops editing and keeps what was written as a draft on the server, if there's anything new.
    public func close(_ id: UUID) async {
        guard let editor = editors[id], let item = items[id] else { return }
        if item.draft == editor.original || item.draft.isEmpty && item.draft.saved == nil {
            close(id, .editing)
            await forget(id)
            return
        }
        items[id]!.isEncrypted = editor.encryption.isEncrypted ? true : nil
        close(id, .savingDraft(attempt: newAttempt()))
        await persist(id)
        deliver()
    }

    /// Continues writing a new message in another account. Returns whether that worked.
    public func move(_ id: UUID, to other: Outbox) async -> Bool {
        guard let editor = editors[id], let draft = items[id]?.draft, editor.adding == 0, draft.isMovable else { return false }
        var files: [String: Data] = [:]
        for attachment in draft.attachments {
            guard let data = await storage.data("file \(attachment.id)") else { return false }
            files["file \(attachment.id)"] = data
        }
        // The copy is safe over there before this one goes.
        await other.adopt(draft, files, original: editor.original)
        close(id, .editing)
        await forget(id)
        return true
    }

    private func adopt(_ draft: Draft, _ files: [String: Data], original: Draft) async {
        await load()
        await storage.write(files)
        _ = open(draft)
        editors[draft.id]!.original = original
        await persist(draft.id)
    }

    /// Throws away a message being written. Its version on the server goes to the trash.
    public func discard(_ id: UUID) async {
        guard let item = items[id], working != id else { return }
        close(id, .editing)
        await forget(id)
        if let saved = item.draft.saved { await trash(saved) }
    }

    /// Tries again after the server refused a message.
    public func retry(_ id: UUID) async {
        guard case .failed(_, let wasSending) = items[id]?.stage else { return }
        let attempt = newAttempt()
        items[id]!.stage = wasSending ? .queued(attempt: attempt) : .savingDraft(attempt: attempt)
        await persist(id)
        deliver()
    }

    /// Removes the notice that a message wasn't delivered.
    public func dismiss(_ id: UUID) async {
        guard let item = items[id], case .undelivered = item.stage else { return }
        await forget(id)
    }

    // MARK: - Lifetime

    /// Picks up what was left from the last run, and follows the connection. Call `stop()` when done.
    public func start() async {
        guard following == nil else { return }
        following = Task { [weak self, account] in
            for await status in await account.status() {
                guard let self else { return }
                if status == .live { await self.connected() }
            }
        }
        followingKeys = keys.map { keys in
            Task { [weak self] in
                for await _ in await keys.store.summaries() { await self?.keysChanged() }
            }
        }
        await load()
    }

    public func stop() {
        following?.cancel()
        following = nil
        followingKeys?.cancel()
        followingKeys = nil
        delivering?.cancel()
        delivering = nil
        checks.values.forEach { $0.cancel() }
        checks = [:]
    }

    /// Sends what's still waiting in case the user takes it back, and returns once it's gone or `limit`
    /// is over. Whatever is left goes out the next time.
    public func sendWaiting(for limit: Duration) async {
        let held = items.keys.filter { remainingHold(of: $0) != nil }
        guard !held.isEmpty else { return }
        for id in held { items[id]!.sendAfter = nil }
        for id in held where items[id] != nil { await persist(id) }
        deliver()
        let end = ContinuousClock.now + limit
        while ContinuousClock.now < end, !isOffline, held.contains(where: { items[$0]?.stage.isActive == true }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// How much longer a message waits before it's sent, or `nil` if it doesn't.
    private func remainingHold(of id: UUID) -> TimeInterval? {
        guard let item = items[id], case .queued = item.stage, let time = item.sendAfter?.timeIntervalSinceNow, time > 0 else { return nil }
        // The clock may have been set back since.
        return min(time, undoPeriod)
    }

    /// Saves everything that's open. Call before the app quits.
    public func flush() async {
        for id in editors.keys where items[id] != nil { await persist(id) }
    }

    /// Deletes everything here, sent or not. Nothing is kept after this.
    public func erase() async {
        isClosed = true
        stop()
        items = [:]
        order = []
        editors.values.forEach { $0.output.finish() }
        editors = [:]
        await storage.erase()
        publish()
    }

    private func connected() async {
        await load()
        isOffline = false
        if let features = try? await backend.features() { maxMessageBytes = features.maxMessageBytes }
        if let found = try? await backend.identities(), found != listedIdentities, !isClosed {
            listedIdentities = found
            updateIdentities()
            await storage.write([("identities", found)])
        }
        deliver()
    }

    private func load() async {
        if let loading { return await loading.value }
        let task = Task {
            listedIdentities = await storage.value("identities") ?? []
            updateIdentities()
            let saved: [UUID] = await storage.value("index") ?? []
            for id in saved where items[id] == nil {
                guard var item: Item = await storage.value("item \(id)") else { continue }
                // The app quit while this was open. It belongs with the other drafts now.
                if item.stage == .editing { item.stage = .savingDraft(attempt: UUID()) }
                items[id] = item
                order.append(id)
            }
            publish()
        }
        loading = task
        await task.value
        if !items.isEmpty { deliver() }
    }

    // MARK: - Editing

    private func open(_ draft: Draft) -> Draft {
        items[draft.id] = Item(draft: draft, stage: .editing, date: .now)
        order.append(draft.id)
        editors[draft.id] = Editor(original: draft)
        updateStatus(draft.id)
        checkEncryption(draft.id, after: .zero)
        return draft
    }

    private func close(_ id: UUID, _ stage: Stage) {
        editors[id]?.saving?.cancel()
        editors[id]?.checking?.cancel()
        editors.removeValue(forKey: id)?.output.finish()
        items[id]?.stage = stage
        items[id]?.date = .now
        publish()
    }

    private func saveSoon(_ id: UUID) {
        guard editors[id]!.saving == nil else { return }
        editors[id]!.saving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.saveNow(id)
        }
    }

    private func saveNow(_ id: UUID) async {
        guard editors[id] != nil else { return }
        editors[id]!.saving = nil
        await persist(id)
    }

    private func updateStatus(_ id: UUID, _ problem: DraftStatus.Problem? = nil) {
        guard let editor = editors[id], let draft = items[id]?.draft else { return }
        var status = DraftStatus(
            attachments: draft.attachments, isAddingFiles: editor.adding > 0, problem: problem, encryption: editor.encryption,
            needsEncryption: draft.needsEncryption, recipientKeys: editor.recipientKeys)
        let domain = draft.from?.email.split(separator: "@").last.map(String.init)
        status.relayed = Relay.describeRecipients([draft.to, draft.cc, draft.bcc].joined(separator: ", "), ownDomain: domain)
        editors[id]!.output.send(status)
    }

    // MARK: - Encryption

    private func keysChanged() { for id in editors.keys { checkEncryption(id, after: .zero) } }

    /// Finds out in the background whether the message can be encrypted. Until then, nothing is claimed.
    private func checkEncryption(_ id: UUID, after delay: Duration) {
        guard editors[id] != nil else { return }
        editors[id]!.checking?.cancel()
        if editors[id]!.recipientKeys != nil {
            editors[id]!.recipientKeys = nil
            updateStatus(id, editors[id]!.output.value.problem)
        }
        show(.undecided, id)
        editors[id]!.checking = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await self?.decideEncryption(id)
            await self?.findRecipientKeys(id)
        }
    }

    private func findRecipientKeys(_ id: UUID) async {
        guard let keys, let draft = items[id]?.draft else { return }
        let found = await keys.recipientKeys(for: draft, waitingUpTo: .seconds(5))
        guard !Task.isCancelled, editors[id] != nil, items[id]?.draft.hasSameRecipients(as: draft) == true else { return }
        editors[id]!.recipientKeys = found
        updateStatus(id, editors[id]!.output.value.problem)
        // A slow answer may have come in the meantime, and the window shouldn't show two different things.
        if case .notEncrypted(.noKey) = editors[id]!.encryption { await decideEncryption(id) }
    }

    @discardableResult
    private func decideEncryption(_ id: UUID) async -> EncryptionStatus {
        while let draft = items[id]?.draft, editors[id] != nil {
            let plan = await keys?.plan(for: draft, waitingUpTo: .seconds(5)) ?? .none(.noOwnKey)
            guard !Task.isCancelled, editors[id] != nil, let current = items[id]?.draft else { break }
            // Someone else was added in the meantime.
            guard current.hasSameRecipients(as: draft) else { continue }
            let status = plan.status(of: draft)
            show(status, id)
            return status
        }
        return .undecided
    }

    private func show(_ encryption: EncryptionStatus, _ id: UUID) {
        guard let editor = editors[id], editor.encryption != encryption else { return }
        editors[id]!.encryption = encryption
        updateStatus(id, editor.output.value.problem)
    }

    /// How this message has to be uploaded. Fails rather than giving up on encryption that was promised.
    private func protection(of item: Item) async throws -> OutgoingMessage.Protection {
        let isPromised = item.draft.needsEncryption || item.isEncrypted == true
        if item.isEncrypted == false, !isPromised { return .none }
        let plan = await keys?.plan(for: item.draft, waitingUpTo: .seconds(5)) ?? .none(.noOwnKey)
        if case .savingDraft = item.stage {
            guard isPromised || plan.isEncrypted else { return .none }
            // Only the user needs to read a draft, so this works without recipients too.
            guard let keys, let from = item.draft.from else { throw BackendError.rejected("cantEncrypt") }
            let own = await keys.store.own(for: from.email)
            if let key = own.openPGP { return .openPGP(recipients: [key.key], hidden: [], signer: nil) }
            if let identity = own.smime { return .smime(recipients: [identity.certificate], signer: nil) }
            throw BackendError.rejected("cantEncrypt")
        }
        switch plan {
        case .openPGP(let recipients, let hidden, let own): return .openPGP(recipients: recipients, hidden: hidden, signer: own.openPGPSigner)
        case .smime(let recipients, let own): return .smime(recipients: recipients, signer: own.smimeSigner)
        case .undecided, .none:
            guard !isPromised else { throw BackendError.rejected("cantEncrypt") }
            return .none
        }
    }

    private func problem(with draft: Draft) -> DraftStatus.Problem? {
        let lists = [draft.to, draft.cc, draft.bcc].map(AddressList.parse)
        let invalid = lists.flatMap(\.invalid)
        if !invalid.isEmpty { return .invalidRecipients(Array(invalid.prefix(3))) }
        if lists.allSatisfy(\.addresses.isEmpty) { return .noRecipients }
        if draft.from.flatMap({ AddressList.normalized($0.email) }) == nil { return .noIdentity }
        let files = draft.attachments.reduce(0) { $0 + $1.size }
        return files > maxFileBytes || draft.text.utf8.count > Self.maxTextBytes ? .tooLarge : nil
    }

    /// Files grow by over a third when they're put in a message.
    private var maxFileBytes: Int { max(0, (maxMessageBytes - (1 << 20)) / 100 * 73) }
    private func totalBytes(_ id: UUID) -> Int { items[id]?.draft.attachments.reduce(0) { $0 + $1.size } ?? 0 }

    private struct IsFolder: Error {}

    /// `nil` if the file is over the limit.
    @concurrent
    private static func read(_ file: URL, limit: Int) async throws -> (Data, String)? {
        let isScoped = file.startAccessingSecurityScopedResource()
        defer { if isScoped { file.stopAccessingSecurityScopedResource() } }
        let values = try file.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentTypeKey])
        if values.isDirectory == true { throw IsFolder() }
        guard values.fileSize ?? 0 <= limit else { return nil }
        let data = try Data(contentsOf: file)
        guard data.count <= limit else { return nil }
        return (data, values.contentType?.preferredMIMEType ?? "application/octet-stream")
    }

    private func add(_ data: Data, name: String, type: String, to id: UUID) async -> Draft.Attachment? {
        let attachment = Draft.Attachment(id: UUID(), name: name, type: type, size: data.count)
        await storage.write(["file \(attachment.id)": data])
        guard editors[id] != nil else {
            await storage.remove(["file \(attachment.id)"])
            return nil
        }
        items[id]!.draft.attachments.append(attachment)
        await persist(id)
        return attachment
    }

    private func copyFiles(of message: ReadableMessage, to id: UUID) {
        let files = message.content.attachments
        guard !files.isEmpty else { return }
        editors[id]!.adding += 1
        updateStatus(id)
        Task {
            var problem: DraftStatus.Problem?
            for file in files {
                guard totalBytes(id) + file.size <= maxFileBytes else { problem = .tooLarge; break }
                var data = await message.localData(of: file)
                if data == nil { data = try? await backend.download(file.id) }
                guard let data else { problem = .missingFiles; continue }
                // The user didn't add these, so they don't count as a change.
                if let copy = await add(data, name: file.name ?? "Attachment", type: file.type, to: id) {
                    editors[id]?.original.attachments.append(copy)
                }
            }
            guard editors[id] != nil else { return }
            editors[id]!.adding -= 1
            if problem != nil {
                items[id]!.draft.keepsServerVersion = true
                editors[id]!.original.keepsServerVersion = true
            }
            updateStatus(id, problem)
        }
    }

    // MARK: - Delivering

    private func deliver() {
        publish()
        // Don't wait any longer before the next try, or start to.
        hasNews = true
        pause?.cancel()
        guard delivering == nil, !isClosed, following != nil else { return }
        delivering = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled, let delay = await self?.deliverNext(&failures) {
                if delay > .zero { await self?.wait(delay) }
            }
        }
    }

    private func wait(_ delay: Duration) async {
        guard !hasNews else { return }
        let pause = Task { try await Task.sleep(for: delay) }
        self.pause = pause
        try? await withTaskCancellationHandler { try await pause.value } onCancel: { pause.cancel() }
        self.pause = nil
    }

    private func newAttempt() -> UUID {
        let attempt = UUID()
        untried.insert(attempt)
        return attempt
    }

    /// Moves one message one step further. Returns how long to wait, or `nil` when there's nothing left.
    private func deliverNext(_ failures: inout Int) async -> Duration? {
        guard !Task.isCancelled else { return nil }
        hasNews = false
        guard let id = order.first(where: { items[$0]?.stage.isActive ?? false && remainingHold(of: $0) == nil }) else {
            publish()
            if let next = order.compactMap(remainingHold).min() { return .seconds(next) }
            delivering = nil
            isOffline = false
            publish()
            return nil
        }
        working = id
        publish()
        defer { working = nil }
        do {
            try await step(id)
            failures = 0
            isOffline = false
            publish()
            return .zero
        } catch BackendError.rejected(let reason) {
            guard items[id] != nil else { return .zero }
            if case .savingDraft = items[id]!.stage {
                items[id]!.stage = .failed(reason, wasSending: false)
            } else {
                items[id]!.stage = .failed(reason, wasSending: true)
            }
            await persist(id)
            publish()
            return .zero
        } catch {
            guard !Task.isCancelled else { return nil }
            failures += 1
            isOffline = true
            // If the trouble is with this one, it mustn't hold up the rest.
            if order.contains(id) {
                order.removeAll { $0 == id }
                order.append(id)
            }
            publish()
            // Something sent in the meantime still gets its first try on time.
            return .seconds(min(300, 2 * pow(2, Double(min(failures, 8))), order.compactMap(remainingHold).min() ?? 300))
        }
    }

    private func step(_ id: UUID) async throws {
        guard let item = items[id] else { return }
        var old: [MessageID] { item.draft.keepsServerVersion ? [] : item.draft.saved.map { [$0] } ?? [] }
        switch item.stage {
        case .savingDraft(let attempt):
            _ = try await upload(item, attempt)
            // If this fails, an old version stays behind, which is better than losing the new one.
            if !old.isEmpty { try? await backend.delete(old) }
            await forget(id)
        case .queued(let attempt):
            // Not in one line: `items` would stay open for writing during the upload, and any other
            // change to it in that time would corrupt memory.
            let uploaded = try await upload(item, attempt)
            items[id]?.stage = .submitting(uploaded)
            await persist(id)
        case .submitting(let uploaded):
            if try await backend.delivery(of: uploaded) == nil {
                guard let identity = item.draft.from?.id else { throw BackendError.rejected("noIdentity") }
                do {
                    try await backend.send(uploaded, as: identity)
                } catch BackendError.rejected(let reason) {
                    // Don't leave a second copy among the drafts. This one is still in the outbox.
                    try? await backend.delete([uploaded])
                    throw BackendError.rejected(reason)
                }
            }
            items[id]?.stage = .sent(uploaded)
            await persist(id)
        case .sent(let sent):
            if let origin = item.draft.origin { try? await account.apply([.setKeyword(origin.keyword, true)], to: [origin.id]) }
            if !old.isEmpty {
                // A draft left over from this could be sent again by mistake, so wait for the connection.
                do { try await backend.delete(old) } catch let error as URLError { throw error } catch {}
            }
            checkDelivery(of: sent, item)
            await forget(id)
        case .editing, .failed, .undelivered: break
        }
    }

    private func upload(_ item: Item, _ attempt: UUID) async throws -> MessageID {
        let messageID = OutgoingMessage.messageID(for: attempt, from: item.draft.from)
        // An earlier upload may have arrived although its answer was lost.
        if untried.remove(attempt) == nil, let found = try await backend.draft(withMessageID: messageID) { return found }
        return try await backend.saveDraft(try await message(item, messageID))
    }

    private func message(_ item: Item, _ messageID: String) async throws -> Data {
        var files: [OutgoingMessage.File] = []
        for attachment in item.draft.attachments {
            guard let data = await storage.data("file \(attachment.id)") else { throw BackendError.rejected("missingFile") }
            files.append(.init(name: attachment.name, type: attachment.type, data: data))
        }
        let protection = try await protection(of: item)
        var senderKey: Data?
        if case .queued = item.stage, let keys, let from = item.draft.from, let own = await keys.store.own(for: from.email).openPGPSigner {
            senderKey = try? OpenPGP.minimal(own.key, for: from.email)
        }
        do {
            return try await OutgoingMessage.make(
                item.draft, files: files, messageID: messageID, date: item.date, protection: protection, senderKey: senderKey)
        } catch {
            throw BackendError.rejected("cantEncrypt")
        }
    }

    /// Some servers only note a refused address, and send no message about it.
    private func checkDelivery(of sent: MessageID, _ item: Item) {
        checks[item.draft.id] = Task { [weak self, backend, deliveryChecks] in
            for delay in deliveryChecks {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                guard let refused = try? await backend.delivery(of: sent)?.refused, !refused.isEmpty else { continue }
                await self?.report(refused, item)
                return
            }
            await self?.finishCheck(item.draft.id)
        }
    }

    private func finishCheck(_ id: UUID) { checks[id] = nil }

    private func report(_ refused: [String], _ item: Item) async {
        let id = item.draft.id
        checks[id] = nil
        guard !isClosed else { return }
        items[id] = Item(draft: item.draft, stage: .undelivered(refused), date: item.date)
        order.append(id)
        await persist(id)
        publish()
    }

    private func trash(_ id: MessageID) async {
        var labels = await account.labels().makeAsyncIterator()
        guard let current = await labels.next(), let trash = current.id(of: .trash), let drafts = current.id(of: .drafts) else { return }
        try? await account.apply([.addLabel(trash), .removeLabel(drafts), .setKeyword(Keyword.draft, false)], to: [id])
    }

    // MARK: - Storage

    private func persist(_ id: UUID) async {
        guard let item = items[id], !isClosed else { return }
        await storage.write([("item \(id)", item), ("index", order)])
    }

    private func forget(_ id: UUID) async {
        guard let item = items.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        await storage.write([("index", order)])
        await storage.remove(["item \(id)"] + item.draft.attachments.map { "file \($0.id)" })
        publish()
    }

    private func publish() {
        let shown = order.compactMap { id -> OutgoingItem? in
            guard let item = items[id] else { return nil }
            let state: OutgoingItem.State
            switch item.stage {
            case .editing: return nil
            case .failed(let reason, let wasSending): state = .failed(reason, wasSending: wasSending)
            case .undelivered(let addresses): state = .undelivered(Array(addresses.prefix(5)))
            case .sent: return nil
            case .savingDraft: state = isOffline ? .waiting : .savingDraft
            case .queued where remainingHold(of: id) != nil: state = .held(until: item.sendAfter!)
            case .queued, .submitting: state = isOffline ? .waiting : .sending
            }
            return OutgoingItem(id: id, subject: String(item.draft.subject.prefix(200)), state: state)
        }
        let sorted = shown.filter(\.needsAttention) + shown.filter { !$0.needsAttention }
        guard sorted.count != output.value.total || Array(sorted.prefix(Self.maxShown)) != output.value.items else { return }
        output.send(OutboxSnapshot(items: Array(sorted.prefix(Self.maxShown)), total: sorted.count))
    }
}

extension Outbox.Stage {
    fileprivate var isActive: Bool {
        switch self {
        case .savingDraft, .queued, .submitting, .sent: true
        case .editing, .failed, .undelivered: false
        }
    }
}

extension EncryptionStatus {
    public var isEncrypted: Bool { if case .encrypted = self { true } else { false } }
}

extension Draft {
    fileprivate func hasSameRecipients(as other: Draft) -> Bool {
        to == other.to && cc == other.cc && bcc == other.bcc && from == other.from
    }

    /// Nothing worth keeping. A signature or quote alone doesn't count, as the user didn't write it.
    fileprivate var isEmpty: Bool {
        [to, cc, bcc, subject].allSatisfy { $0.allSatisfy(\.isWhitespace) } && text.allSatisfy(\.isWhitespace) && attachments.isEmpty
    }
}

extension Outbox {
    /// Unsent mail on disk, encrypted like the cache but never thrown out. Separate from the outbox
    /// so that slow writes don't hold it up.
    actor Storage {
        private let file: URL?
        private let key: Data?
        private var store: EncryptedStore?
        private var isOpen = false
        /// Used when there's no file or it can't be opened.
        private var memory: [String: Data] = [:]

        init(file: URL?, key: Data?) { self.file = file; self.key = key }

        private func open() -> EncryptedStore? {
            if !isOpen, let file, let key {
                store = try? EncryptedStore.open(file, key: key, limit: .max, isDurable: true)
            }
            isOpen = true
            return store
        }

        func data(_ name: String) -> Data? { memory[name] ?? open()?.read(name) }
        func value<T: Decodable>(_ name: String) -> T? { data(name).flatMap { try? PropertyListDecoder().decode(T.self, from: $0) } }

        func write(_ entries: [String: Data]) {
            do {
                guard let store = open() else { throw CancellationError() }
                try store.write(entries.map { ($0.key, $0.value) }, pinned: true)
                entries.keys.forEach { memory[$0] = nil }
            } catch {
                // A full disk, say. At least it's safe until the app quits.
                memory.merge(entries) { $1 }
            }
        }

        func write(_ values: [(String, any Encodable & Sendable)]) {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            var entries: [String: Data] = [:]
            for (name, value) in values { entries[name] = try? encoder.encode(value) }
            write(entries)
        }

        func remove(_ names: [String]) {
            names.forEach { memory[$0] = nil }
            try? open()?.remove(names)
        }

        func erase() {
            memory = [:]
            store = nil
            isOpen = true
            if let file { try? EncryptedStore.delete(file) }
        }
    }
}
