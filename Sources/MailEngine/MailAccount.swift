import Foundation

/// The single owner of one account's cached state. Everything the UI shows comes out of here as
/// immutable snapshots, and everything the user does goes in as a method call.
public actor MailAccount {
    public struct ListID: Hashable, Sendable { let value: Int }

    public struct OpenList: Sendable {
        public let id: ListID
        public let snapshots: AsyncStream<MessageListSnapshot>
    }

    /// Limits on what stays in memory, whatever the size of the mailbox.
    public struct Limits: Sendable {
        public var cachedRows = 10_000
        /// How many of a conversation's newest messages its row in a list is made from.
        public var messagesPerRow = 25
        /// How many messages of a conversation the reading pane shows at first, and adds each time.
        public var messagesPerConversation = 50
        public var pagesPerList = 20
        public var contentBytes = 32 << 20
        public var concurrentPageLoads = 2
        /// How many pages at the start of a list are kept on disk.
        public var savedPages = 2
        /// Larger encrypted messages are downloaded again each time they're opened.
        public var savedOriginalBytes = 10 << 20
        /// After missing more changes than fit in this many answers, reloading is quicker.
        public var changeRounds = 20
        public init() {}
    }

    private struct Page {
        var ids: [MessageID]
        var rendered: MessageListSnapshot.Page
    }

    private struct List {
        let query: ListQuery
        var output = LatestValue(MessageListSnapshot.empty)
        var visible = 0..<MessageListSnapshot.pageSize
        var pages: [Int: Page] = [:]
        /// What was last sent, to reuse the version numbers of unchanged pages.
        var emitted: [Int: MessageListSnapshot.Page] = [:]
        var loading: Set<Int> = []
        var version: String?
        var total = 0
        var problem: MailProblem?
        /// What's on disk, to skip writing the same thing again.
        var saved: (list: MailCache.SavedList, rows: [MessageRow])?
    }

    private struct Members {
        /// Oldest first.
        let ids: [MessageID]
        /// How often new or deleted mail had been noticed when this was read. If it has happened again,
        /// it may be out of date.
        let epoch: Int
    }

    private struct OpenedConversation {
        let query: ListQuery
        /// The message that it was opened from.
        let row: MessageRow
        var limit: Int
        /// Messages deleted while this is open.
        var removed: Set<MessageID> = []
        /// Messages that the server named, but didn't have when asked for them.
        var missing: Set<MessageID> = []
        var output = LatestValue(ConversationSnapshot.empty)
        var problem: MailProblem?
    }

    public nonisolated let id: AccountID
    private let backend: any MailBackend
    let cache: MailCache?
    private let limits: Limits
    private var restoring: Task<Void, Never>?
    private var savedAccount: MailCache.SavedAccount?

    private var rows: LRUCache<MessageID, MessageRow>
    private var contents: LRUCache<MessageID, MessageContent>
    private var loadingContent: [MessageID: Task<MessageContent, any Error>] = [:]
    private var lists: [ListID: List] = [:]
    private var conversations: LRUCache<ConversationID, Members>
    private var opened: [Int: OpenedConversation] = [:]
    /// Goes up with every new or deleted message.
    private var epoch = 0
    private var reportedEpoch = 0
    /// User changes the server hasn't confirmed, oldest first, shown on top of `rows`.
    private var pending: [(id: Int, changes: [MessageID: [MessageChange]])] = []
    /// Changes the server has confirmed, but that an answer still on its way may be too old to have. They go
    /// on top of every answer until a sync that began after them has read the flags.
    private var confirmed: [(id: Int, changes: [MessageID: [MessageChange]])] = []
    private var token: SyncToken?
    /// Rows read at a different point in history than `token`. Tokens can't be ordered, so these
    /// may be older than what's already been synced, and the next sync re-reads their flags.
    private var uncertain: Set<MessageID> = []
    private var aliases = AliasRules()
    private var nextNumber = 0
    private var nextPageVersion: UInt64 = 0

    private var labelOutput = LatestValue(LabelSnapshot.empty)
    private var statusOutput = LatestValue(ConnectionStatus.stopped)
    private var moveOutput = LatestValue(0)
    private var pushTask: Task<Void, Never>?
    private var syncTask: Task<Void, any Error>?
    private var needsAnotherSync = false

    /// Without a `cache`, nothing is kept on disk.
    public init(id: AccountID = .first, backend: any MailBackend, cache: MailCache? = nil, limits: Limits = Limits()) {
        self.id = id
        self.backend = backend
        self.cache = cache
        self.limits = limits
        rows = LRUCache(costLimit: limits.cachedRows)
        conversations = LRUCache(costLimit: limits.cachedRows)
        contents = LRUCache(costLimit: limits.contentBytes)
    }

    deinit {
        pushTask?.cancel()
        labelOutput.finish()
        statusOutput.finish()
        moveOutput.finish()
        lists.values.forEach { $0.output.finish() }
        opened.values.forEach { $0.output.finish() }
    }

    // MARK: - Reading

    public func labels() -> AsyncStream<LabelSnapshot> { labelOutput.subscribe() }
    public func status() -> AsyncStream<ConnectionStatus> { statusOutput.subscribe() }
    /// Yields once connected, and after that when mail has come or gone. It doesn't say which.
    func moves() -> AsyncStream<Int> { moveOutput.subscribe() }
    private func reportMove() { moveOutput.send(moveOutput.value + 1) }

    public func openList(_ query: ListQuery) -> OpenList {
        let id = ListID(value: takeNumber())
        var list = List(query: query)
        let snapshots = list.output.subscribe()
        lists[id] = list
        if cache == nil {
            loadMissingPages(of: id)
        } else {
            Task {
                // Show what's on disk first, then bring it up to date.
                if await restoreList(id) { requestSync() }
                loadMissingPages(of: id)
            }
        }
        return OpenList(id: id, snapshots: snapshots)
    }

    public func closeList(_ id: ListID) {
        lists.removeValue(forKey: id)?.output.finish()
    }

    /// Tells the engine which rows are on screen, so it loads those and drops distant ones.
    public func setVisible(_ range: Range<Int>, in id: ListID) {
        guard lists[id] != nil, !range.isEmpty else { return }
        lists[id]?.visible = range
        loadMissingPages(of: id)
    }

    /// Loads a message body on demand. Concurrent calls for the same message share one download.
    public func content(of id: MessageID) async throws -> MessageContent {
        if let cached = contents.value(for: id) { return cached }
        if let loading = loadingContent[id] { return try await loading.value }
        let task = Task { [backend, cache] in
            if let saved = await cache?.content(of: id) { return saved }
            let content = try await backend.content(of: id)
            await cache?.save(content)
            return content
        }
        loadingContent[id] = task
        defer { loadingContent[id] = nil }
        let content = try await task.value
        contents.insert(content, for: id, cost: content.text.utf8.count + (content.html?.utf8.count ?? 0) + 1024)
        return content
    }

    /// Says which addresses are aliases, so that mail through them can be marked. `identities` are
    /// the addresses that the server lists.
    public func setAliases(_ settings: AliasSettings, main: String, identities: [MailIdentity]) {
        aliases = AliasRules(main: main, identities: identities, settings: settings)
        renderEverything()
    }

    var aliasRules: AliasRules { aliases }
    var currentLabels: LabelSnapshot { labelOutput.value }

    /// How many messages of a list arrived at `date` or later.
    func count(of query: ListQuery, since date: Date) async throws -> Int {
        let newer = ListQuery(.all([query.filter, .since(date)]), groupsConversations: query.groupsConversations)
        return try await backend.window(of: newer, offset: 0, limit: 1).total
    }

    /// When the message at one position arrived.
    func date(at position: Int, of query: ListQuery) async throws -> Date? {
        try await backend.page(of: query, offset: position, limit: 1).1.rows.first?.receivedAt
    }

    public func download(_ id: AttachmentID) async throws -> Data { try await backend.download(id) }

    /// Only when the user asks to see them, so they're neither cached nor saved.
    public func headers(of id: MessageID) async throws -> String { try await backend.headers(of: id) }

    /// The complete message as it was sent, to decrypt it or check its signature.
    func original(of content: MessageContent) async throws -> Data {
        if let saved = await cache?.original(of: content.id) { return saved }
        guard let raw = content.raw else { throw BackendError.notFound }
        let original = try await backend.download(raw)
        if original.count <= limits.savedOriginalBytes { await cache?.save(original: original, of: content.id) }
        return original
    }

    // MARK: - Changing

    /// Shows the change at once, then sends it. If the server refuses, the change disappears again
    /// and the error is thrown.
    public func apply(_ changes: [MessageChange], to ids: [MessageID]) async throws {
        try await apply(Dictionary(ids.map { ($0, changes) }) { first, _ in first })
    }

    /// The same with different changes for each message, as for the parts of a conversation.
    public func apply(_ changes: [MessageID: [MessageChange]]) async throws {
        let changes = changes.filter { !$1.isEmpty }
        guard !changes.isEmpty else { return }
        let number = takeNumber()
        pending.append((number, changes))
        render(containing: Set(changes.keys))

        var succeeded: Set<MessageID> = [], failed: [MessageID: String] = [:], problem: (any Error)?
        for (changes, entries) in Dictionary(grouping: changes, by: \.value) where problem == nil {
            let ids = entries.map(\.key)
            do {
                try await backend.apply(changes, to: ids)
                succeeded.formUnion(ids)
            } catch let failure as PartialFailure {
                succeeded.formUnion(Set(ids).subtracting(failure.failed.keys))
                failed.merge(failure.failed) { $1 }
            } catch {
                problem = error
            }
        }
        settle(number, succeeded: succeeded)
        if problem == nil || !succeeded.isEmpty || !failed.isEmpty { requestSync() }
        if let problem { throw problem }
        if !failed.isEmpty { throw PartialFailure(failed: failed) }
    }

    /// The next sync reads these again, in case someone else has changed them since.
    private func withConfirmed(_ flags: MessageFlags, of id: MessageID) -> MessageFlags {
        var flags = flags
        for (_, changes) in confirmed {
            guard let changes = changes[id] else { continue }
            changes.forEach { $0.apply(to: &flags) }
            uncertain.insert(id)
        }
        return flags
    }

    private func settle(_ number: Int, succeeded: Set<MessageID>) {
        guard let index = pending.firstIndex(where: { $0.id == number }) else { return }
        let changes = pending.remove(at: index).changes
        let done = changes.filter { succeeded.contains($0.key) }
        if !done.isEmpty { confirmed.append((number, done)) }
        for (id, changes) in done { rows.update(id) { row in changes.forEach { $0.apply(to: &row.flags) } } }
        render(containing: Set(changes.keys))
    }

    /// Does something to rows of a list, which means all of their conversations if the list groups them.
    /// Throws if that isn't possible. Nothing happens if they're already read or flagged as wanted.
    public func perform(_ edit: ListEdit, on rows: [MessageRow], in query: ListQuery, supportsLabels: Bool = true) async throws {
        var changes: [MessageID: [MessageChange]] = [:]
        // A few at a time, so their messages are all in memory together.
        for chunk in rows.chunked(50) {
            if query.groupsConversations { try await loadConversations(chunk.map(\.conversationID), rowsPerConversation: .max) }
            for row in chunk {
                let parts = parts(of: row, in: query)
                changes.merge(edit.changes(for: parts, newest: row.id, in: query, labels: labelOutput.value, supportsLabels: supportsLabels)) { $1 }
            }
        }
        if changes.isEmpty, edit.kind != .action(.toggleRead), edit.kind != .action(.toggleFlag) { throw BackendError.notFound }
        try await apply(changes)
    }

    /// Every message that a row of a list stands for. Its conversation has to be loaded.
    private func parts(of row: MessageRow, in query: ListQuery) -> [MessageRow] {
        guard query.groupsConversations else { return [current(row.id) ?? row] }
        let known = (conversations.value(for: row.conversationID)?.ids ?? []).compactMap(current)
        let shown = known.filter { isShown($0, in: query) }
        return shown.isEmpty ? [current(row.id) ?? row] : shown
    }

    public func features() async throws -> BackendFeatures { try await backend.features() }

    /// Deletes everything for good that has only this label now. What has others too just loses it, because
    /// it's still wanted elsewhere.
    public func empty(_ label: LabelID) async throws {
        // Find out what's there first, so nothing that arrives in the meantime is deleted.
        let query = ListQuery(.label(label), groupsConversations: false)
        var ids: [MessageID] = []
        while true {
            let window = try await backend.window(of: query, offset: ids.count, limit: 5_000)
            ids += window.ids
            if window.ids.isEmpty || ids.count >= window.total { break }
        }
        defer { requestSync() }
        for chunk in Array(Set(ids)).chunked(500) {
            let flags = try await backend.flags(for: chunk).filter { $1.labels.contains(label) }
            let gone = flags.filter { $1.labels.count == 1 }.map(\.key), kept = flags.filter { $1.labels.count > 1 }.map(\.key)
            if !kept.isEmpty { try await backend.apply([.removeLabel(label)], to: kept) }
            if !gone.isEmpty { try await backend.delete(gone) }
        }
    }

    /// The newest messages with a label, one by one.
    func newest(_ count: Int, in label: LabelID) async throws -> [MessageRow] {
        try await backend.page(of: ListQuery(.label(label), groupsConversations: false), offset: 0, limit: count).1.rows.map {
            var row = $0
            row.account = id
            row.origin = aliases.origin(of: row)
            return row
        }
    }

    /// One message, for opening it from outside the list.
    public func row(of id: MessageID) async throws -> MessageRow? {
        if let known = current(id) { return known }
        store(try await backend.rows(for: [id]))
        return current(id)
    }

    /// Makes a new label and waits until it's in the list of labels.
    public func createLabel(_ name: String) async throws -> LabelID {
        let id = try await backend.createLabel(name)
        try? await sync()
        return id
    }

    // MARK: - Sync

    /// Loads labels and follows server changes. Call `stop()` when done, as this keeps the account alive.
    public func start() {
        guard pushTask == nil else { return }
        pushTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let delay = await self?.followChanges(&failures) else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    /// Connects again at once. While a device sleeps, its connections end without anyone noticing.
    public func wake() {
        guard pushTask != nil else { return }
        pushTask?.cancel()
        pushTask = nil
        start()
    }

    public func stop() {
        pushTask?.cancel()
        pushTask = nil
        statusOutput.send(.stopped)
    }

    /// Runs one connection to its end. Returns how long to wait before the next, or `nil` to give up.
    private func followChanges(_ failures: inout Int) async -> Duration? {
        do {
            statusOutput.send(.connecting)
            // Don't wait for push: `URLSession` reports an event stream as open only when its first
            // data arrives, which in a quiet mailbox is the first ping. The stream yields once
            // connected, and the sync for that picks up anything that changed in between.
            let pushes = backend.pushes()
            try await sync()
            statusOutput.send(.live)
            reportMove()
            failures = 0
            for try await _ in pushes { try await sync() }
        } catch BackendError.needsSignIn {
            // Another connection may have taken over by now.
            guard !Task.isCancelled else { return nil }
            statusOutput.send(.needsSignIn)
            pushTask = nil
            return nil
        } catch {}
        guard !Task.isCancelled else { return nil }
        statusOutput.send(.offline)
        failures += 1
        let ceiling = min(60, pow(2, Double(min(failures, 6))))
        return .seconds(Double.random(in: ceiling / 2...ceiling))
    }

    /// Brings everything cached up to date. Calls made during a sync share one follow-up run.
    public func sync() async throws {
        if let syncTask {
            needsAnotherSync = true
            return try await syncTask.value
        }
        let task = Task {
            // Cleared in the same turn as the last check, so a late request starts a new sync
            // instead of joining one that has already finished.
            defer { syncTask = nil }
            await restore()
            repeat {
                needsAnotherSync = false
                try await syncOnce()
            } while needsAnotherSync
        }
        syncTask = task
        try await task.value
    }

    private func requestSync() { Task { try? await sync() } }

    private func syncOnce() async throws {
        do {
            var rounds = 0, hasMoved = false
            defer { if hasMoved { epoch += 1 } }
            while let since = token {
                rounds += 1
                guard rounds <= limits.changeRounds else { throw BackendError.cannotCalculateChanges }
                let covered = Set(confirmed.map(\.id))
                let changes = try await backend.changes(since: since)
                if !changes.added.isEmpty || !changes.removed.isEmpty { hasMoved = true }
                changes.removed.forEach { rows.remove($0); contents.remove($0) }
                for id in opened.keys { opened[id]!.removed.formUnion(changes.removed) }
                await cache?.remove(changes.removed)
                // The server reports changes to all mail. Only cached messages matter here.
                let recheck = uncertain
                uncertain = []
                let stale = recheck.union(changes.updated).filter { rows.contains($0) }
                if !stale.isEmpty {
                    do {
                        let found = try await backend.flags(for: Array(stale))
                        confirmed.removeAll { covered.contains($0.id) }
                        for (id, flags) in found {
                            let flags = withConfirmed(flags, of: id)
                            rows.update(id) { $0.flags = flags }
                        }
                    } catch {
                        uncertain.formUnion(recheck)
                        throw error
                    }
                }
                // Rows that were asked for even earlier have another token, so `store` has them read again.
                confirmed.removeAll { covered.contains($0.id) }
                token = changes.token
                if !changes.hasMore { break }
            }
        } catch BackendError.cannotCalculateChanges {
            // Flags may be wrong, and there's no telling which messages were deleted.
            rows.removeAll()
            conversations.removeAll()
            contents.removeAll()
            uncertain = []
            token = nil
            savedAccount = nil
            for id in lists.keys { lists[id]!.saved = nil }
            await cache?.removeAll()
        }
        let labels = try await backend.labels()
        if labels != labelOutput.value.labels {
            labelOutput.send(LabelSnapshot(labels: labels, version: labelOutput.value.version + 1))
            // Which labels are the trash decides what counts as part of a conversation.
            renderEverything()
        }
        for id in Array(lists.keys) {
            try await refresh(id)
            await saveList(id)
        }
        for id in Array(opened.keys) { try await refresh(id) }
        await saveAccount()
        if reportedEpoch != epoch {
            reportedEpoch = epoch
            reportMove()
        }
    }

    // MARK: - Disk

    /// Loads the labels and sync position from the last run, once.
    private func restore() async {
        guard let cache else { return }
        if let restoring { return await restoring.value }
        let task = Task {
            guard let saved = await cache.account() else { return }
            if token == nil { token = saved.token }
            if labelOutput.value.version == 0 {
                labelOutput.send(LabelSnapshot(labels: saved.labels, version: 1))
                renderEverything()
            }
        }
        restoring = task
        await task.value
    }

    /// Fills a newly opened list from disk. Returns whether there was anything to show.
    private func restoreList(_ id: ListID) async -> Bool {
        await restore()
        guard let cache, let query = lists[id]?.query, let (saved, savedRows) = await cache.list(query),
            // The server may have answered in the meantime.
            let token, let list = lists[id], list.version == nil
        else { return false }
        for saved in savedRows where !rows.contains(saved.row.id) {
            rows.insert(saved.row, for: saved.row.id)
            if saved.token != token { uncertain.insert(saved.row.id) }
        }
        if query.groupsConversations {
            let isCurrent = savedRows.allSatisfy { $0.token == token }
            for row in savedRows where !(conversations.peek(row.row.conversationID)?.epoch == epoch) {
                let id = row.row.conversationID
                conversations.insert(Members(ids: saved.conversations?[id] ?? [row.row.id], epoch: isCurrent ? epoch : -1), for: id)
            }
        }
        for (number, ids) in saved.ids.chunked(MessageListSnapshot.pageSize).enumerated() {
            guard let rendered = renderedPage(ids, of: query, replacing: nil) else { break }
            lists[id]!.pages[number] = Page(ids: ids, rendered: rendered)
        }
        guard saved.total == 0 || lists[id]!.pages[0] != nil else { return false }
        lists[id]!.version = saved.version
        lists[id]!.total = saved.total
        emit(id)
        return true
    }

    /// Saves the start of a list, unless it's already on disk or may be out of date.
    private func saveList(_ id: ListID) async {
        guard let cache, let token, let list = lists[id], let version = list.version else { return }
        let ids = (0..<limits.savedPages).prefix { list.pages[$0] != nil }.flatMap { list.pages[$0]!.ids }
        var current = ids.compactMap { rows.peek($0) }
        guard !ids.isEmpty || list.total == 0, current.count == ids.count else { return }
        var new = MailCache.SavedList(ids: ids, total: list.total, version: version)
        if list.query.groupsConversations {
            var saved: [ConversationID: [MessageID]] = [:], included = Set(ids)
            for row in current {
                guard let members = conversations.peek(row.conversationID), members.epoch == epoch else { return }
                guard members.ids.count > 1 else { continue }
                let newest = Array(members.ids.suffix(limits.messagesPerRow))
                saved[row.conversationID] = newest
                current += newest.filter { included.insert($0).inserted }.compactMap { rows.peek($0) }
            }
            new.conversations = saved
        }
        guard !current.contains(where: { uncertain.contains($0.id) }) else { return }
        if let saved = list.saved, saved.list == new, saved.rows == current { return }
        lists[id]!.saved = (new, current)
        await cache.save(new, current, at: token, for: list.query)
    }

    private func saveAccount() async {
        guard let cache, let token else { return }
        let new = MailCache.SavedAccount(token: token, labels: labelOutput.value.labels)
        guard new != savedAccount else { return }
        savedAccount = new
        await cache.save(new)
    }

    // MARK: - Lists

    /// Re-reads the order around the viewport and swaps it in whole, so the list never flashes empty.
    private func refresh(_ id: ListID) async throws {
        guard let list = lists[id] else { return }
        let wanted = wantedPages(of: list)
        let size = MessageListSnapshot.pageSize
        let window = try await backend.window(
            of: list.query, offset: wanted.lowerBound * size, limit: wanted.count * size)
        let missing = window.ids.filter { !rows.contains($0) }
        if !missing.isEmpty { store(try await backend.rows(for: missing)) }
        if list.query.groupsConversations {
            let shown = window.ids + (lists[id]?.version == window.version ? lists[id]!.pages.values.flatMap(\.ids) : [])
            try await loadConversations(shown.compactMap { rows.peek($0)?.conversationID }, rowsPerConversation: limits.messagesPerRow)
        }

        guard lists[id] != nil else { return }
        let old = lists[id]!.pages
        // If the order is unchanged, pages outside the window still line up. Only their flags may differ.
        var pages = lists[id]!.version == window.version ? old : [:]
        for (number, page) in pages {
            pages[number] = renderedPage(page.ids, of: list.query, replacing: page.rendered).map { Page(ids: page.ids, rendered: $0) }
        }
        for number in wanted {
            let start = (number - wanted.lowerBound) * size
            let ids = Array(window.ids.dropFirst(start).prefix(size))
            // A shorter page than expected means the server capped the response, so load it separately.
            let expected = min(size, max(0, window.total - number * size))
            pages[number] = ids.count < expected
                ? nil : renderedPage(ids, of: list.query, replacing: old[number]?.rendered).map { Page(ids: ids, rendered: $0) }
        }
        lists[id]!.pages = pages
        lists[id]!.version = window.version
        lists[id]!.total = window.total
        lists[id]!.problem = nil
        emit(id)
        loadMissingPages(of: id)
    }

    /// Starts loading the pages nearest the viewport, a few at a time. During a fast scroll, pages
    /// that went past before their turn are never requested.
    private func loadMissingPages(of id: ListID) {
        guard let list = lists[id] else { return }
        let center = (list.visible.lowerBound + list.visible.upperBound) / 2 / MessageListSnapshot.pageSize
        let missing = wantedPages(of: list)
            .filter { list.pages[$0] == nil && !list.loading.contains($0) }
            .sorted { abs($0 - center) < abs($1 - center) }
        for page in missing.prefix(max(0, limits.concurrentPageLoads - list.loading.count)) {
            lists[id]!.loading.insert(page)
            Task { await load(page, of: id) }
        }
    }

    private func load(_ number: Int, of id: ListID) async {
        guard let query = lists[id]?.query else { return }
        let size = MessageListSnapshot.pageSize
        do {
            let epoch = epoch
            let (window, loaded) = try await backend.page(of: query, offset: number * size, limit: size)
            store(loaded)
            if query.groupsConversations {
                for (id, ids) in loaded.conversations { remember(ids, of: id, at: epoch) }
                try await loadConversations(loaded.rows.map(\.conversationID), rowsPerConversation: limits.messagesPerRow)
            }
            guard lists[id] != nil else { return }
            lists[id]!.loading.remove(number)
            lists[id]!.problem = nil
            if let version = lists[id]!.version, version != window.version {
                // The order moved under us, so this page doesn't line up with the others.
                try await refresh(id)
                return
            }
            lists[id]!.version = window.version
            lists[id]!.total = window.total
            guard let rendered = renderedPage(window.ids, of: query, replacing: nil) else {
                // A message vanished between the list and the fetch. A sync sorts that out, and
                // retrying straight away could loop.
                emit(id)
                requestSync()
                return
            }
            lists[id]!.pages[number] = Page(ids: window.ids, rendered: rendered)
            dropDistantPages(of: id)
            emit(id)
            loadMissingPages(of: id)
            await saveList(id)
        } catch {
            guard lists[id] != nil else { return }
            // Don't retry here. The next scroll or sync will.
            lists[id]!.loading.remove(number)
            lists[id]!.problem = (error as? BackendError) == .needsSignIn ? .needsSignIn : .offline
            emit(id)
        }
    }

    /// The pages on screen plus one on each side, within the mailbox.
    private func wantedPages(of list: List) -> Range<Int> {
        let size = MessageListSnapshot.pageSize
        let end = list.version == nil ? 1 : max(1, (list.total + size - 1) / size)
        let first = min(max(0, list.visible.lowerBound / size - 1), end - 1)
        let last = min((list.visible.upperBound - 1) / size + 1, end - 1, first + limits.pagesPerList - 1)
        return first..<(max(first, last) + 1)
    }

    private func dropDistantPages(of id: ListID) {
        guard let list = lists[id], list.pages.count > limits.pagesPerList else { return }
        let center = (list.visible.lowerBound + list.visible.upperBound) / 2 / MessageListSnapshot.pageSize
        let distant = list.pages.keys.sorted { abs($0 - center) < abs($1 - center) }.dropFirst(limits.pagesPerList)
        distant.forEach { lists[id]!.pages[$0] = nil }
    }

    private func store(_ loaded: Rows) {
        for var row in loaded.rows {
            row.flags = withConfirmed(row.flags, of: row.id)
            rows.insert(row, for: row.id)
        }
        guard !loaded.rows.isEmpty else { return }
        if token == nil {
            token = loaded.token
        } else if token != loaded.token {
            uncertain.formUnion(loaded.rows.map(\.id))
            requestSync()
        }
    }

    // MARK: - Conversations

    public struct OpenConversation: Sendable {
        public let id: Int
        public let snapshots: AsyncStream<ConversationSnapshot>
    }

    /// Follows the conversation behind a row of a list, or only that message if the list doesn't group
    /// them. Starts with what's at hand.
    public func openConversation(_ row: MessageRow, in query: ListQuery) -> OpenConversation {
        let id = takeNumber()
        var conversation = OpenedConversation(query: query, row: row, limit: limits.messagesPerConversation)
        let snapshots = conversation.output.subscribe()
        opened[id] = conversation
        emit(id)
        if opened[id]?.output.value.isComplete == false { Task { try? await refresh(id) } }
        return OpenConversation(id: id, snapshots: snapshots)
    }

    public func closeConversation(_ id: Int) { opened.removeValue(forKey: id)?.output.finish() }

    public func showEarlier(in id: Int) async {
        opened[id]?.limit += limits.messagesPerConversation
        try? await refresh(id)
    }

    private func refresh(_ id: Int) async throws {
        guard let conversation = opened[id] else { return }
        do {
            if conversation.query.groupsConversations {
                // If mail came in meanwhile, the answer is already out of date.
                for _ in 0..<3 {
                    let missing = try await loadConversations([conversation.row.conversationID], rowsPerConversation: conversation.limit)
                    opened[id]?.missing = missing
                    if conversations.peek(conversation.row.conversationID)?.epoch == epoch { break }
                }
            } else if !rows.contains(conversation.row.id), !conversation.removed.contains(conversation.row.id) {
                let found = try await backend.rows(for: [conversation.row.id])
                store(found)
                if found.rows.isEmpty { opened[id]?.removed.insert(conversation.row.id) }
            }
            opened[id]?.problem = nil
        } catch {
            opened[id]?.problem = (error as? BackendError) == .needsSignIn ? .needsSignIn : .offline
            emit(id)
            throw error
        }
        emit(id)
    }

    private func emit(_ id: Int) {
        guard let conversation = opened[id] else { return }
        let row = conversation.row, old = conversation.output.value
        var ids = [row.id], isComplete = true
        if conversation.query.groupsConversations {
            let members = conversations.value(for: row.conversationID)
            // The server may not have filed a new message yet.
            if let members, !members.ids.isEmpty { ids = members.ids }
            isComplete = members?.epoch == epoch && ids.suffix(conversation.limit).allSatisfy { rows.contains($0) || conversation.missing.contains($0) }
        }
        let newest = ids.suffix(conversation.limit), earlier = ids.count - newest.count
        // Rows may have left the cache since then.
        let last = Dictionary(([row] + old.messages).map { ($0.id, $0) }) { $1 }
        var messages = newest.filter { !conversation.removed.contains($0) }.compactMap { current($0) ?? last[$0] }
        if conversation.query.groupsConversations { messages.removeAll { !isShown($0, in: conversation.query) } }
        // Until the rest is here, the row itself is better than nothing.
        if messages.isEmpty, !isComplete, !conversation.removed.contains(row.id) { messages = [current(row.id) ?? row] }
        messages.indices.forEach { messages[$0].conversation = nil }
        guard old.messages != messages || old.earlier != earlier || old.isComplete != isComplete || old.problem != conversation.problem else { return }
        opened[id]!.output.send(
            ConversationSnapshot(messages: messages, earlier: earlier, isComplete: isComplete, problem: conversation.problem))
    }

    /// An answer that took long doesn't replace a newer one.
    private func remember(_ ids: [MessageID], of id: ConversationID, at epoch: Int) {
        if let known = conversations.peek(id), known.epoch > epoch { return }
        conversations.insert(Members(ids: ids, epoch: epoch), for: id)
    }

    /// Loads who belongs to these conversations, and the rows of their newest messages, unless that's
    /// all known already. Returns the messages that the server doesn't have after all.
    @discardableResult
    private func loadConversations(_ ids: [ConversationID], rowsPerConversation: Int) async throws -> Set<MessageID> {
        let ids = Set(ids), epoch = epoch
        let unknown = ids.filter { conversations.peek($0)?.epoch != epoch }
        if !unknown.isEmpty {
            let found = try await backend.conversations(Array(unknown))
            for id in unknown { remember(found[id] ?? [], of: id, at: epoch) }
        }
        let missing = ids.flatMap { conversations.peek($0)?.ids.suffix(rowsPerConversation) ?? [] }.filter { !rows.contains($0) }
        guard !missing.isEmpty else { return [] }
        let found = try await backend.rows(for: missing)
        store(found)
        return Set(missing).subtracting(found.rows.map(\.id))
    }

    // MARK: - Rendering

    private func render(containing ids: Set<MessageID>) {
        let affected = Set(ids.compactMap { rows.peek($0)?.conversationID })
        for id in lists.keys {
            renderAgain(id) { $0.contains { ids.contains($0) || rows.peek($0).map { affected.contains($0.conversationID) } ?? false } }
        }
        for id in opened.keys { emit(id) }
    }

    private func renderEverything() {
        for id in lists.keys { renderAgain(id) { _ in true } }
        for id in opened.keys { emit(id) }
    }

    private func renderAgain(_ id: ListID, where isAffected: ([MessageID]) -> Bool) {
        var changed = false
        for (number, page) in lists[id]!.pages where isAffected(page.ids) {
            guard let rendered = renderedPage(page.ids, of: lists[id]!.query, replacing: page.rendered), rendered.version != page.rendered.version else { continue }
            lists[id]!.pages[number]!.rendered = rendered
            changed = true
        }
        if changed { emit(id) }
    }

    /// Builds a page with pending changes on top, or `nil` if any of its rows has left the cache.
    /// Keeps the old version number if nothing changed, so the UI doesn't redraw it.
    private func renderedPage(
        _ ids: [MessageID], of query: ListQuery, replacing old: MessageListSnapshot.Page?
    ) -> MessageListSnapshot.Page? {
        var result: [MessageRow] = []
        result.reserveCapacity(ids.count)
        for id in ids {
            guard var row = current(id) else { return nil }
            if query.groupsConversations { row.conversation = conversation(of: row, in: query) }
            result.append(row)
        }
        if let old, old.rows == result { return old }
        nextPageVersion += 1
        return MessageListSnapshot.Page(version: nextPageVersion, rows: result)
    }

    /// A message with the changes that the server hasn't confirmed, or `nil` if it isn't here.
    private func current(_ id: MessageID) -> MessageRow? {
        guard var row = rows.value(for: id) else { return nil }
        for (_, changes) in pending { changes[id]?.forEach { $0.apply(to: &row.flags) } }
        row.account = self.id
        row.origin = aliases.origin(of: row)
        return row
    }

    /// `nil` if it has just one message.
    private func conversation(of row: MessageRow, in query: ListQuery) -> Conversation? {
        guard let ids = conversations.value(for: row.conversationID)?.ids, ids.count > 1 else { return nil }
        // Messages whose row is missing are counted too, because a very long one isn't loaded whole.
        let known = ids.suffix(limits.messagesPerRow).compactMap(current)
        let shown = known.filter { isShown($0, in: query) }
        let unknown = ids.count - known.count
        return shown.count + unknown > 1 && !shown.isEmpty ? Conversation(shown: shown, unknown: unknown, isUser: aliases.isUser) : nil
    }

    /// Whether a message counts as part of a conversation. What's in the trash or junk is seen only there.
    private func isShown(_ row: MessageRow, in query: ListQuery) -> Bool {
        let hidden = [MailLabel.Role.trash, .junk].compactMap(labelOutput.value.id(of:))
        if case .label(let label) = query.filter, hidden.contains(label) { return row.flags.labels.contains(label) }
        return !hidden.contains(where: row.flags.labels.contains)
    }

    private func emit(_ id: ListID) {
        guard let list = lists[id] else { return }
        var pages = list.pages.mapValues(\.rendered)
        var count = list.total
        count = max(0, count - closeGaps(in: &pages, of: list.query, previous: list.emitted))
        var positions: [MessageKey: Int] = [:]
        for (number, page) in pages {
            for (offset, row) in page.rows.enumerated() {
                row?.keys.forEach { positions[$0] = number * MessageListSnapshot.pageSize + offset }
            }
        }
        lists[id]!.emitted = pages
        lists[id]!.output.send(
            MessageListSnapshot(
                count: count, pages: pages, positions: positions, isLoaded: list.version != nil,
                problem: list.problem))
    }

    /// Hides rows that were just moved out of the list, and moves later rows up. The server's order
    /// stays untouched underneath, so if the change is undone, the row comes back where it was.
    /// Returns how many rows were hidden.
    private func closeGaps(
        in pages: inout [Int: MessageListSnapshot.Page], of query: ListQuery,
        previous: [Int: MessageListSnapshot.Page]
    ) -> Int {
        func isHidden(_ row: MessageRow?) -> Bool { row.map { query.isRuledOut(by: $0.shownFlags) } ?? false }
        guard pages.values.contains(where: { $0.rows.contains(where: isHidden) }) else { return 0 }

        let size = MessageListSnapshot.pageSize
        var hidden = 0
        var shifted: [Int: [MessageRow?]] = [:]
        for number in pages.keys.sorted() {
            for (offset, row) in pages[number]!.rows.enumerated() {
                if isHidden(row) { hidden += 1; continue }
                let index = number * size + offset - hidden
                shifted[index / size, default: Array(repeating: nil, count: size)][index % size] = row
            }
        }
        pages = shifted.reduce(into: [:]) { result, page in
            if let old = previous[page.key], old.rows == page.value {
                result[page.key] = old
            } else {
                nextPageVersion += 1
                result[page.key] = MessageListSnapshot.Page(version: nextPageVersion, rows: page.value)
            }
        }
        return hidden
    }

    private func takeNumber() -> Int {
        nextNumber += 1
        return nextNumber
    }
}
