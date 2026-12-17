import Foundation
import MailEngine
import Observation

/// One account while it's in use.
@MainActor @Observable
public final class AccountSession: Identifiable {
    public nonisolated let id: AccountID
    public let email: String
    public internal(set) var style: AccountStyle
    public private(set) var aliases: AliasSettings
    /// Which labels the sidebar shows, and in what order.
    public internal(set) var sidebarSettings = SidebarSettings()
    public let sidebar: AccountModel
    /// Mail on its way out.
    public private(set) var outgoing = OutboxSnapshot.empty
    /// The addresses that the server lists, and those to write from.
    public private(set) var serverIdentities: [MailIdentity] = []
    public private(set) var identities: [MailIdentity] = []

    @ObservationIgnored let account: MailAccount
    @ObservationIgnored let outbox: Outbox
    @ObservationIgnored let opener: MessageOpener
    @ObservationIgnored let addressBook: AddressBook
    @ObservationIgnored private let arrivals: Arrivals
    @ObservationIgnored fileprivate var supportsLabels = true
    @ObservationIgnored var onIdentities: () -> Void = {}
    @ObservationIgnored var onArrivals: ([MessageRow]) -> Void = { _ in }
    /// To keep what the user changed in the sidebar.
    @ObservationIgnored var onSidebarSettings: (SidebarSettings) -> Void = { _ in }
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    /// `account` and `outbox` have to belong to the same server account.
    public init(account: MailAccount, outbox: Outbox, keys: KeyStore, email: String, style: AccountStyle? = nil, aliases: AliasSettings = .init()) {
        id = account.id
        self.account = account
        self.outbox = outbox
        self.email = email
        self.aliases = aliases
        self.style = style ?? AccountStyle(id: account.id, name: StoredAccount.defaultName(for: email), color: .blue)
        sidebar = AccountModel(account: account)
        addressBook = AddressBook(account: account, outbox: outbox)
        #if os(iOS)
        arrivals = Arrivals(account: account, remembers: true)
        #else
        arrivals = Arrivals(account: account)
        #endif
        opener = MessageOpener(account: account, keys: keys, finder: outbox.keys)
        tasks = [
            Task {
                await outbox.setAliases(aliases, main: email)
                await account.start()
                await outbox.start()
            },
            Task(priority: .utility) { [addressBook] in await addressBook.follow() },
            Task { [weak self, arrivals] in
                await arrivals.follow { [weak self] rows in await self?.arrived(rows) }
            },
            Task { [weak self] in
                for await snapshot in await outbox.snapshots() { self?.outgoing = snapshot }
            },
            Task { [weak self] in
                for await identities in await outbox.identities() {
                    self?.identities = identities
                    self?.onIdentities()
                }
            },
            Task { [weak self] in
                for await identities in await outbox.serverIdentities() {
                    self?.serverIdentities = identities
                    await self?.passOnAliases()
                }
            },
            Task { [weak self] in
                for await status in await account.status() where status == .live {
                    guard let features = try? await account.features() else { continue }
                    self?.supportsLabels = features.supportsLabels
                    return
                }
            },
        ]
    }

    /// The aliases from the server come first, then those the user added.
    public var serverAliases: [MailIdentity] {
        serverIdentities.filter { $0.email.caseInsensitiveCompare(email) != .orderedSame }
    }

    func setAliases(_ settings: AliasSettings) {
        aliases = settings
        Task {
            await outbox.setAliases(settings, main: email)
            await passOnAliases()
        }
    }

    private func arrived(_ rows: [MessageRow]) { onArrivals(rows) }

    private func passOnAliases() async { await account.setAliases(aliases, main: email, identities: serverIdentities) }

    /// Asks the server once, and reports what's new.
    func checkForNews() async {
        await account.wake()
        guard (try? await account.sync()) != nil else { return }
        let rows = await arrivals.check()
        if !rows.isEmpty { arrived(rows) }
    }

    /// Returns once the server can be reached again, or after `limit`.
    func reconnection(within limit: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await Task.sleep(for: limit) }
            group.addTask { [account] in
                var wasAway = false
                for await status in await account.status() {
                    if status != .live { wasAway = true } else if wasAway { return }
                }
                try? await Task.sleep(for: limit)
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// Connects again after the server had refused the password.
    func reconnect() async { await account.start() }

    func stop() async {
        tasks.forEach { $0.cancel() }
        await account.stop()
        await outbox.stop()
    }
}

/// Everything the mail window shows and does, for all accounts together. Going through the accounts
/// is fine here: there are only ever a few.
@MainActor @Observable
public final class SessionModel {
    public private(set) var accounts: [AccountSession] = []
    public private(set) var sidebar = SidebarSnapshot.empty
    public let reader = ReaderModel()
    /// The search results if there are any, or else the selected place's messages.
    public var list: MessageListModel? { results ?? placeList }
    /// What the user chose in the sidebar.
    public private(set) var place: MailPlace?
    /// Where the search on screen, or the one on its way, looks.
    public private(set) var searchPlace: MailPlace?
    /// What the sidebar has selected. It shows where a search looks, and choosing another place searches there.
    public var sidebarPlace: MailPlace? { searchPlace ?? place }
    /// Where the list on screen is from. It follows `place` once the new list is ready, together with the
    /// selection and the message being read, so that nothing flashes in between.
    public private(set) var listPlace: MailPlace?
    /// How long something old stays on screen while something new is loading.
    public static let patience = Duration.seconds(1)
    public private(set) var selection = MessageSelection.empty
    /// More rows were selected than have loaded. Nothing can be done with them until they have.
    public private(set) var isSelecting = false
    /// What can be done with the selection.
    private var possible: Set<MessageAction> = []
    /// The message being read, which is the selected one if there's only one.
    public var selectedMessage: MessageKey? { selection.keys.count == 1 && !isSelecting && !isChoosing ? selection.keys[0] : nil }
    /// On a touch screen, the user ticks rows to do something with, which doesn't open them.
    public var isChoosing = false {
        didSet {
            guard isChoosing != oldValue else { return }
            select([])
            if !isChoosing { reader.close() }
        }
    }
    /// Rows on their way to a label.
    @ObservationIgnored public var dragged: [MessageRow] = []
    /// Something that didn't work, to mention without interrupting.
    public enum Notice: Sendable, Equatable {
        case failed(MessageAction), someFailed, notEmptied, notOpened, labelNotChanged, labelNotCreated, draftNotEditable, alreadySent
    }
    public private(set) var notice: Notice?
    /// Messages being written, by window.
    public private(set) var composers: [UUID: ComposeModel] = [:]

    /// The attachment on screen in its own window.
    public private(set) var preview: PreviewModel?
    public func showPreview(of attachment: MessageContent.Attachment, in message: MessageModel) {
        preview?.close()
        preview = PreviewModel(attachment, of: message)
    }
    public func closePreview() {
        preview?.close()
        preview = nil
    }

    /// Every header of open messages, as they were sent.
    public var showsAllHeaders = false
    /// Changed through `AppModel`, which remembers it.
    public internal(set) var messageColors = MessageColors.adjusted
    /// What's in the search field. Results follow shortly after typing stops.
    public var searchText = "" {
        didSet {
            guard searchText != oldValue else { return }
            if searchText.isEmpty { searchesAllMail = true }
            search(after: .milliseconds(250))
        }
    }
    /// A search starts everywhere, and looks only in `place` once the user has chosen one.
    public var searchesAllMail = true { didSet { if searchesAllMail != oldValue { search() } } }
    public private(set) var isSearching = false
    public var showsResults: Bool { results != nil }

    /// Shows a conversation as one row, except among the drafts and in search results, where it matters
    /// which message it is.
    public var groupsConversations: Bool {
        didSet {
            guard groupsConversations != oldValue, let place else { return }
            select(message: nil)
            show(place)
        }
    }

    private var placeList: MessageListModel? { didSet { listChanged(placeList) } }
    private var results: MessageListModel? { didSet { listChanged(results) } }
    @ObservationIgnored private var selecting: Task<Void, Never>?
    @ObservationIgnored private var keyTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var listTask: Task<Void, Never>?
    @ObservationIgnored private var sidebarTask: Task<Void, Never>?
    @ObservationIgnored private var sidebarVersion: UInt64 = 0
    /// The user is on the way to another place, so what's selected in this one will be let go.
    @ObservationIgnored private var isLeaving = false
    /// What `placeList` shows, or will as soon as it's ready.
    @ObservationIgnored private var placeQueries: [AccountID: ListQuery] = [:]
    /// The user chose the current place, so it isn't replaced by a better one.
    @ObservationIgnored private var hasChosenPlace = false

    public init(keys: KeyStore, groupsConversations: Bool = true) {
        self.groupsConversations = groupsConversations
        keyTask = Task { [reader] in
            for await _ in await keys.summaries().dropFirst() { reader.keysChanged() }
        }
    }

    // MARK: - Accounts

    public func add(_ session: AccountSession) {
        session.sidebar.onLabels = { [weak self] in self?.labelsChanged() }
        accounts.append(session)
        labelsChanged()
    }

    /// Shows or hides an account's labels in the sidebar, or those inside one label.
    public func toggleCollapsed(_ id: AccountID, label: LabelID? = nil) {
        guard let account = account(id) else { return }
        if let label {
            if account.sidebarSettings.folded.remove(label) == nil { account.sidebarSettings.folded.insert(label) }
        } else {
            account.sidebarSettings.isCollapsed.toggle()
        }
        account.onSidebarSettings(account.sidebarSettings)
        labelsChanged()
    }

    /// Puts the accounts in this order, as Settings has them.
    func arrange(_ ids: [AccountID]) {
        let order = Dictionary(ids.enumerated().map { ($1, $0) }) { first, _ in first }
        let arranged = accounts.enumerated().sorted { (order[$0.element.id] ?? .max, $0.offset) < (order[$1.element.id] ?? .max, $1.offset) }.map(\.element)
        guard arranged.map(\.id) != accounts.map(\.id) else { return }
        accounts = arranged
        labelsChanged()
    }

    /// Takes an account off the screen and disconnects it, with the windows for writing from it.
    func remove(_ id: AccountID) async {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        let session = accounts.remove(at: index)
        if selection.keys.contains(where: { $0.account == id }) { select(message: nil) }
        if preview?.message.id.account == id { closePreview() }
        for (window, composer) in composers where composer.account.id == id {
            await composer.catchUp()
            composers[window] = nil
        }
        results = nil
        searchText = ""
        let isGone = switch place {
        case .label(let account, _): account == id
        case .allInboxes: accounts.count < 2
        case .allMail: accounts.isEmpty || everywhere != .allMail
        case nil: false
        }
        if isGone {
            listTask?.cancel()
            (place, listPlace, placeList, hasChosenPlace, isLeaving) = (nil, nil, nil, false, false)
        }
        labelsChanged()
        await session.stop()
    }

    public func account(_ id: AccountID) -> AccountSession? { accounts.first { $0.id == id } }
    public var styles: [AccountStyle] { accounts.map(\.style) }
    /// `nil` if the selected messages are from several.
    public var selectedAccount: AccountSession? {
        guard let first = selection.keys.first?.account, !selection.keys.contains(where: { $0.account != first }) else { return nil }
        return account(first)
    }

    /// Where a new message starts: the account on screen, or else the first one.
    private var writingAccount: AccountSession? {
        if case .label(let id, _) = place { account(id) } else { accounts.first }
    }

    func labelsChanged() {
        // Show the first inbox there is, and all of them together once there are several.
        if !hasChosenPlace {
            let inboxes = inboxes
            if accounts.count > 1, !inboxes.isEmpty {
                show(.allInboxes)
            } else if let (account, query) = inboxes.first, case .label(let label) = query.filter {
                show(.label(account.id, label))
            }
        } else if let place, place == .allInboxes || place == .allMail {
            show(place)
        }
        sidebarVersion += 1
        let parts = accounts.map { (style: $0.style, labels: $0.sidebar.labels, settings: $0.sidebarSettings) }
        sidebarTask?.cancel()
        sidebarTask = Task { [sidebarVersion] in
            let snapshot = await SidebarSnapshot.make(parts, version: sidebarVersion)
            if !Task.isCancelled { sidebar = snapshot }
        }
    }

    private var inboxes: [(AccountSession, ListQuery)] {
        accounts.compactMap { account in
            account.sidebar.labels.id(of: .inbox).map { (account, query($0, in: account)) }
        }
    }

    /// Where a search looks first. Gmail has a label for it.
    public var everywhere: MailPlace {
        if accounts.count == 1, let label = accounts[0].sidebar.labels.id(of: .all) { .label(accounts[0].id, label) } else { .allMail }
    }

    private func hiddenLabels(in account: AccountSession) -> [LabelID] { [MailLabel.Role.trash, .junk].compactMap(account.sidebar.labels.id(of:)) }

    private func query(_ label: LabelID, in account: AccountSession) -> ListQuery {
        ListQuery(.label(label), groupsConversations: groupsConversations && account.sidebar.labels.label(label)?.role != .drafts)
    }

    private func show(_ new: MailPlace, patience: Duration = patience) {
        let sources: [(AccountSession, ListQuery)]
        switch new {
        case .allInboxes: sources = inboxes
        case .allMail:
            sources = accounts.filter { !$0.sidebar.labels.labels.isEmpty }.map { ($0, .everything(hiding: hiddenLabels(in: $0), groupsConversations: groupsConversations)) }
        case .label(let id, let label): sources = account(id).map { [($0, query(label, in: $0))] } ?? []
        }
        let isSamePlace = place == new, queries = Dictionary(uniqueKeysWithValues: sources.map { ($0.0.id, $0.1) })
        if isSamePlace, queries == placeQueries { return }
        place = new
        placeQueries = queries
        let next = MessageListModel(sources.map { .init(account: $0.0.account, query: $0.1) })
        listTask?.cancel()
        guard placeList != nil else { return arrive(new, next) }
        // Keep the old list up until there's something to show.
        listTask = Task {
            await next.waitForAnswer(atMost: patience)
            if !Task.isCancelled { arrive(new, next) }
        }
    }

    /// Changes everything at once.
    private func arrive(_ new: MailPlace, _ next: MessageListModel) {
        if isLeaving { select(message: nil) }
        isLeaving = false
        (placeList, listPlace) = (next, new)
        if searchText.isEmpty, results != nil { results = nil }
    }

    public func stop() {
        keyTask?.cancel()
        searchTask?.cancel()
        listTask?.cancel()
        composers = [:]
        reader.close()
        let sessions = accounts
        Task { for session in sessions { await session.stop() } }
    }

    // MARK: - Writing

    private var openMessage: ReadableMessage? {
        guard reader.shown == selectedMessage else { return nil }
        return reader.newest?.contents
    }

    public var canReply: Bool { openMessage != nil }
    /// Without its contents, there's nothing to pass on.
    public var canForward: Bool { openMessage?.isReadable ?? false }
    public var canEditDraft: Bool { openMessage != nil && reader.newest?.row.isDraft == true }

    /// These four return the window to open. The first starts in the account on screen unless told otherwise.
    public func compose(in id: AccountID? = nil) async -> UUID? {
        guard let account = id.flatMap(account) ?? writingAccount else { return nil }
        return show(await account.outbox.compose(), account)
    }

    /// Answers the newest message of the conversation on screen, or another one in it.
    public func compose(_ kind: Draft.Kind, to other: MessageModel? = nil) async -> UUID? {
        guard let message = other.map(\.contents) ?? openMessage, let account = account(message.key.account), kind != .forward || message.isReadable
        else { return nil }
        return show(await account.outbox.compose(kind, message), account)
    }

    /// Answers a message that isn't open, as from its menu.
    public func compose(_ kind: Draft.Kind, to row: MessageRow) async -> UUID? {
        if row.key == selectedMessage, openMessage != nil { return await compose(kind) }
        notice = nil
        guard let account = account(row.account), let message = try? await account.opener.open(row), kind != .forward || message.isReadable else {
            notice = .notOpened
            return nil
        }
        return show(await account.outbox.compose(kind, message), account)
    }

    public func editDraft(_ row: MessageRow) async -> UUID? {
        notice = nil
        guard let account = account(row.account), let message = try? await account.opener.open(row), let draft = await account.outbox.edit(message) else {
            notice = .draftNotEditable
            return nil
        }
        return show(draft, account)
    }

    public func editDraft(_ other: MessageModel? = nil) async -> UUID? {
        guard let model = other ?? (canEditDraft ? reader.newest : nil), model.row.isDraft, let message = model.contents,
            let account = account(message.key.account)
        else { return nil }
        notice = nil
        guard let draft = await account.outbox.edit(message) else {
            notice = .draftNotEditable
            return nil
        }
        return show(draft, account)
    }

    public func reopen(_ item: OutgoingItem, in account: AccountSession) async -> UUID? {
        notice = nil
        guard let draft = await account.outbox.reopen(item.id) else {
            notice = .alreadySent
            return nil
        }
        return show(draft, account)
    }

    private func show(_ draft: Draft, _ account: AccountSession) -> UUID {
        if composers[draft.id] == nil { composers[draft.id] = ComposeModel(draft, in: account) { [weak self] in self?.accounts ?? [] } }
        return draft.id
    }

    /// Call when a window for writing has closed.
    public func closed(_ id: UUID) {
        guard let composer = composers.removeValue(forKey: id) else { return }
        Task { await composer.close() }
    }

    /// The message that was sent last, while it can still be taken back.
    public var undoable: (item: OutgoingItem, account: AccountSession, until: Date)? {
        accounts.compactMap { account in
            account.outgoing.items.compactMap { item in if case .held(let date) = item.state { (item, account, date) } else { nil } }.max { $0.2 < $1.2 }
        }
        .max { $0.2 < $1.2 }
    }

    /// Takes the last message back, and returns the window to go on writing in.
    public func undoSend() async -> UUID? {
        guard let undoable else { return nil }
        return await reopen(undoable.item, in: undoable.account)
    }

    public func retry(_ item: OutgoingItem, in account: AccountSession) { Task { await account.outbox.retry(item.id) } }
    public func dismiss(_ item: OutgoingItem, in account: AccountSession) { Task { await account.outbox.dismiss(item.id) } }
    public func discard(_ item: OutgoingItem, in account: AccountSession) { Task { await account.outbox.discard(item.id) } }

    /// Messages that removing the account would lose, including those still being written.
    public func unsentCount(in id: AccountID) async -> Int { await account(id)?.outbox.unsentCount() ?? 0 }

    /// Saves what's being written. Call before the app quits.
    public func prepareToQuit() async {
        for composer in composers.values { await composer.catchUp() }
        for account in accounts { await account.outbox.flush() }
        // The user has sent these, so don't leave them here until the next start.
        await withTaskGroup(of: Void.self) { group in
            for account in accounts { group.addTask { [outbox = account.outbox] in await outbox.sendWaiting(for: .seconds(8)) } }
        }
    }

    func checkForNews() async {
        await withTaskGroup(of: Void.self) { group in for account in accounts { group.addTask { await account.checkForNews() } } }
    }

    /// Connects again after the app was suspended.
    func wake() { for account in accounts { Task { await account.account.wake() } } }

    /// Asks every server for news, for when the user pulls the list down. Returns once they've answered.
    public func refresh() async {
        await withTaskGroup(of: Void.self) { group in
            for account in accounts {
                let isLive = account.sidebar.status == .live
                group.addTask { [mail = account.account] in
                    if !isLive { await mail.wake() }
                    try? await mail.sync()
                }
            }
        }
    }

    /// Goes to a place, or looks there for what's being searched.
    public func select(_ new: MailPlace, patience: Duration = patience) {
        guard let searchPlace else { return go(to: new, patience: patience) }
        guard new != searchPlace else { return }
        hasChosenPlace = true
        if new != place {
            // The results stay up, and this is what's there after the search.
            isLeaving = results == nil
            show(new, patience: patience)
        }
        if searchesAllMail { searchesAllMail = false } else { search() }
    }

    private func go(to new: MailPlace, patience: Duration = patience) {
        hasChosenPlace = true
        guard new != place else { return }
        isLeaving = true
        show(new, patience: patience)
        searchText = ""
    }

    /// Returns once the list of the chosen place is on screen.
    public func arrival() async { await listTask?.value }

    /// Opens a message from outside the list, such as from a notification. Right after the app has started,
    /// its account may not have connected yet.
    public func reveal(_ key: MessageKey) async {
        for _ in 0..<100 where account(key.account)?.sidebar.labels.id(of: .inbox) == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let session = account(key.account), let inbox = session.sidebar.labels.id(of: .inbox) else { return }
        go(to: place == .allInboxes ? .allInboxes : .label(key.account, inbox))
        searchText = ""
        await arrival()
        if let row = try? await session.account.row(of: key.id) { select(message: row) }
    }

    /// Unread conversations in all inboxes.
    public var unreadCount: Int {
        accounts.reduce(0) { $0 + ($1.sidebar.labels.id(of: .inbox).flatMap($1.sidebar.labels.label)?.unread ?? 0) }
    }

    public func select(message: MessageRow?) { select(message.map { [$0] } ?? []) }

    /// Selects rows of the current list. `kept` are already selected, but far from the viewport. `spans`
    /// are rows that have to load first.
    public func select(_ rows: [MessageRow], keeping kept: [MessageKey] = [], loading spans: [RowSpan] = []) {
        selecting?.cancel()
        let keeps = Set(kept)
        let others = zip(selection.keys, selection.rows).filter { keeps.contains($0.0) }
        let keys = rows.map(\.key) + others.map(\.0)
        guard keys != selection.keys || isSelecting || !spans.isEmpty else { return }
        let old = selectedMessage
        isSelecting = !spans.isEmpty
        setSelection(keys, rows + others.map(\.1))
        if selectedMessage != old || selection.keys.count != 1 || isSelecting { read(selectedMessage == nil ? nil : selection.rows[0]) }
        guard isSelecting, let list else { return }
        selecting = Task {
            var all = rows + others.map(\.1), seen = Set(keys), hasFailed = false
            for span in spans {
                let found = await list.rows(in: span)
                if found == nil { hasFailed = true }
                for row in found ?? [] where seen.insert(row.key).inserted { all.append(row) }
            }
            guard !Task.isCancelled, list === self.list else { return }
            isSelecting = false
            // Acting on only some of them isn't what the user asked for.
            let chosen = hasFailed ? [] : all.prefix(MessageSelection.limit)
            setSelection(chosen.map(\.key), Array(chosen))
            if selectedMessage != nil { read(selection.rows[0]) }
        }
    }

    private func setSelection(_ keys: [MessageKey], _ rows: [MessageRow]) {
        selection = MessageSelection(keys, rows)
        possible = Set(MessageAction.allCases.filter { action in
            guard let flags = selection.flags, let first = rows.first else { return false }
            let edit = ListEdit(.action(action), for: flags, labels: account(first.account)?.sidebar.labels ?? .empty)
            return rows.contains { row in account(row.account).map { edit.changes(for: row.shownFlags, labels: $0.sidebar.labels) != nil } ?? false }
        })
    }

    private func listChanged(_ list: MessageListModel?) {
        list?.onSnapshot = { [weak self, weak list] in if let self, list === self.list { self.refreshSelection() } }
        refreshSelection()
    }

    /// Selected rows show what they are now. Those far from the viewport stay as they were.
    private func refreshSelection() {
        guard !selection.keys.isEmpty, let snapshot = list?.snapshot else { return }
        let rows = zip(selection.keys, selection.rows).map { key, row in snapshot.index(of: key).flatMap(snapshot.row(at:)) ?? row }
        if rows != selection.rows { setSelection(selection.keys, rows) }
    }

    private func read(_ row: MessageRow?) {
        if let row, let account = account(row.account), let query = list?.queries[row.account] {
            reader.open(row, in: account, query)
        } else {
            reader.close()
        }
    }

    /// The current list stays up until the results are ready, so it doesn't flash while typing.
    private func search(after delay: Duration = .zero) {
        searchTask?.cancel()
        let scope = searchesAllMail ? everywhere : place
        let places: [(AccountSession, LabelID?)] = switch scope {
        case .allMail: accounts.map { ($0, nil) }
        case .allInboxes: accounts.compactMap { account in account.sidebar.labels.id(of: .inbox).map { (account, $0) } }
        case .label(let id, let label): account(id).map { [($0, label)] } ?? []
        case nil: []
        }
        let sources = places.compactMap { account, label in
            ListQuery.search(searchText, in: label, hiding: hiddenLabels(in: account)).map { CombinedList.Source(account: account.account, query: $0) }
        }
        let shown = sources.isEmpty ? nil : scope
        if searchPlace != shown { searchPlace = shown }
        guard !sources.isEmpty else {
            isSearching = false
            // On the way to another place, the results stay up until its list is ready.
            if place == listPlace { show(results: nil) } else { isLeaving = true }
            return
        }
        guard Dictionary(uniqueKeysWithValues: sources.map { ($0.account.id, $0.query) }) != results?.queries else {
            isSearching = false
            return
        }
        isSearching = true
        searchTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let next = MessageListModel(sources)
            await next.waitForAnswer()
            guard !Task.isCancelled else { return }
            isSearching = false
            show(results: next)
        }
    }

    private func show(results next: MessageListModel?) {
        guard next !== results else { return }
        results = next
        guard !selection.keys.isEmpty || isSelecting else { return }
        // The same message may stand for a whole conversation in one list, and for itself in the other.
        if let selectedMessage, let snapshot = list?.snapshot, let row = snapshot.index(of: selectedMessage).flatMap(snapshot.row(at:)) {
            if groupsConversations { read(row) }
        } else {
            select(message: nil)
        }
    }

    /// What all selected rows have, each for its whole conversation if the list groups them.
    public var selectedFlags: MessageFlags? { isSelecting ? nil : selection.flags }

    /// The labels of the selected message's account.
    public var labels: LabelSnapshot { selectedAccount?.sidebar.labels ?? .empty }

    public func canPerform(_ action: MessageAction) -> Bool { !isSelecting && possible.contains(action) }

    /// What an action would do to the selected rows, also if it's nothing. Costs the same for any number.
    public func edit(selected action: MessageAction) -> ListEdit? {
        guard let flags = selectedFlags, let first = selection.rows.first?.account, let labels = account(first)?.sidebar.labels else { return nil }
        return ListEdit(.action(action), for: flags, labels: labels)
    }

    /// Acts on the selected rows, or on others. If that takes selected ones out of the list, selects
    /// what's next to them.
    public func perform(_ action: MessageAction, on rows: [MessageRow]? = nil) { change(.action(action), rows, orShow: .failed(action)) }

    /// What an action would do to rows that may not be selected, or `nil` if nothing.
    public func edit(_ action: MessageAction, on rows: [MessageRow]) -> ListEdit? {
        guard let first = rows.first, let flags = MessageSelection([], rows).flags, let labels = account(first.account)?.sidebar.labels else { return nil }
        let edit = ListEdit(.action(action), for: flags, labels: labels)
        return rows.contains { row in account(row.account).map { edit.changes(for: row.shownFlags, labels: $0.sidebar.labels) != nil } ?? false } ? edit : nil
    }

    // MARK: - Dropping on a label

    public enum Drop: Sendable { case move, add }

    /// What dropping the dragged rows on a place would do, or `nil` if nothing.
    public func drop(on place: MailPlace, adding: Bool) -> Drop? {
        guard case .label(let id, let label) = place, let session = account(id), !dragged.isEmpty, !dragged.contains(where: { $0.account != id }) else { return nil }
        if let query = list?.queries[id], query.filter == .label(label) { return nil }
        switch session.sidebar.labels.label(label)?.role {
        // Mail gets these by being written, sent or flagged.
        case .drafts, .sent, .all, .flagged: return nil
        case .trash, .junk: return .move
        case .inbox, .archive, .important, nil: return adding && session.supportsLabels ? .add : .move
        }
    }

    public func accept(_ drop: Drop, on place: MailPlace) {
        guard case .label(let id, let label) = place, let labels = account(id)?.sidebar.labels else { return }
        let rows = dragged
        dragged = []
        switch (labels.label(label)?.role, drop) {
        case (.trash, _): change(.action(.trash), rows, orShow: .failed(.trash))
        case (.junk, _): change(.action(.junk), rows, turnsOn: true, orShow: .failed(.junk))
        case (_, .move): change(.move(to: label), rows, orShow: .labelNotChanged)
        case (_, .add): change(.label(label), rows, turnsOn: true, orShow: .labelNotChanged)
        }
    }

    /// Deletes everything in the trash or junk for good.
    public func empty(_ label: LabelID, in id: AccountID) {
        guard let session = account(id), [.trash, .junk].contains(session.sidebar.labels.label(label)?.role) else { return }
        notice = nil
        Task { do { try await session.account.empty(label) } catch { notice = .notEmptied } }
    }

    /// Moves just one message of a conversation to the trash.
    public func trash(_ message: MessageModel) {
        guard let session = account(message.id.account),
            let changes = ListEdit(.action(.trash), turnsOn: true).changes(for: message.row.flags, labels: session.sidebar.labels)
        else { return }
        notice = nil
        Task {
            do { try await session.account.apply(changes, to: [message.id.id]) } catch { notice = .failed(.trash) }
        }
    }

    /// Whether `toggle` would do anything. The last label has to stay if there's no archive.
    public func canToggle(_ label: LabelID) -> Bool {
        guard let flags = selectedFlags, let session = selectedAccount else { return false }
        let edit = ListEdit(.label(label), for: flags, labels: labels)
        return selection.rows.contains { edit.changes(for: $0.shownFlags, labels: labels, supportsLabels: session.supportsLabels) != nil }
    }

    /// Puts a label on the selected rows, or takes it off if all of them have it.
    public func toggle(_ label: LabelID, on rows: [MessageRow]? = nil) { change(.label(label), rows, orShow: .labelNotChanged) }

    /// Makes a label and puts it on the rows that were selected at the time.
    public func addNewLabel(_ name: String) {
        guard !isSelecting, let session = selectedAccount, let query = list?.queries[session.id] else { return }
        let rows = selection.rows
        notice = nil
        Task {
            do {
                let label = try await session.account.createLabel(name)
                try await session.account.perform(ListEdit(.label(label), turnsOn: true), on: rows, in: query, supportsLabels: session.supportsLabels)
            } catch {
                notice = .labelNotCreated
            }
        }
    }

    private func change(_ kind: ListEdit.Kind, _ others: [MessageRow]?, turnsOn: Bool? = nil, orShow problem: Notice) {
        guard let list, others != nil || !isSelecting else { return }
        let rows = others ?? selection.rows
        guard let flags = others == nil ? selection.flags : MessageSelection([], rows).flags, let first = rows.first, let labels = account(first.account)?.sidebar.labels
        else { return }
        let edit = turnsOn.map { ListEdit(kind, turnsOn: $0) } ?? ListEdit(kind, for: flags, labels: labels)
        var jobs: [(AccountSession, ListQuery, [MessageRow])] = [], leaving: Set<MessageKey> = []
        for (id, rows) in Dictionary(grouping: rows, by: \.account) {
            guard let session = account(id), let query = list.queries[id] else { continue }
            var source: LabelID?
            if case .label(let label) = query.filter { source = label }
            let affected = rows.filter { row in
                guard let changes = edit.changes(for: row.shownFlags, labels: session.sidebar.labels, from: source, supportsLabels: session.supportsLabels) else { return false }
                if query.isRuledOut(by: row.shownFlags.applying(changes)) { leaving.insert(row.key) }
                return true
            }
            if !affected.isEmpty { jobs.append((session, query, affected)) }
        }
        guard !jobs.isEmpty else { return }
        selectNeighbor(of: leaving, in: list.snapshot)
        notice = nil
        let problem = rows.count > 1 ? Notice.someFailed : problem
        for (session, query, rows) in jobs {
            Task {
                do { try await session.account.perform(edit, on: rows, in: query, supportsLabels: session.supportsLabels) } catch { notice = problem }
            }
        }
    }

    /// Selects something else if the selected rows are about to go.
    private func selectNeighbor(of leaving: Set<MessageKey>, in snapshot: MessageListSnapshot) {
        let staying = zip(selection.keys, selection.rows).filter { !leaving.contains($0.1.key) }
        guard staying.count < selection.keys.count else { return }
        guard staying.isEmpty else { return select(staying.map(\.1)) }
        guard !isChoosing else { return select(message: nil) }
        let places = selection.keys.compactMap(snapshot.index(of:))
        guard let first = places.min(), let last = places.max() else { return select(message: nil) }
        select(message: snapshot.row(at: last + 1) ?? snapshot.row(at: first - 1))
    }
}
