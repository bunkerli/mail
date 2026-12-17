#if os(macOS)
import AppKit
#endif
import MailEngine
import MailPresentation
import SwiftUI

#if os(macOS)
public struct MailWindow: View {
    let app: AppModel
    public init(app: AppModel) { self.app = app }

    public var body: some View {
        switch (app.state, app.session) {
        case (.ready, let session?): SessionView(session: session).environment(app)
        case (.settingUp, _): AccountsView(app: app, isFirstScreen: true)
        default: ProgressView().frame(minWidth: 500, minHeight: 360)
        }
    }
}

struct SessionView: View {
    @Bindable var session: SessionModel
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        NavigationSplitView {
            SidebarPane(session: session)
                .navigationSplitViewColumnWidth(min: 170, ideal: 210, max: 320)
        } content: {
            ListPane(session: session)
                .navigationSplitViewColumnWidth(min: 280, ideal: 360, max: 560)
        } detail: {
            ReaderPane(session: session)
                .toolbar { MessageToolbar(session: session) }
        }
        .searchable(text: $session.searchText, placement: .toolbar, prompt: "Search")
        .searchFocused($isSearchFocused)
        .frame(minWidth: 860, minHeight: 480)
        .overlay(alignment: .bottom) { UndoSendBar(session: session) }
        .focusedSceneValue(\.startSearch, StartSearchAction { isSearchFocused = true })
        .focusedSceneValue(\.mailSession, session)
    }
}

private struct SidebarPane: View {
    let session: SessionModel
    @State private var emptying: EmptyRequest?

    var body: some View {
        SidebarTable(snapshot: session.sidebar, selection: session.sidebarPlace, session: session, onEmpty: { emptying = $0 }) { session.select($0) }
            .modifier(EmptyDialog(session: session, emptying: $emptying))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    if let notice = session.notice { Text(notice.text).fixedSize(horizontal: false, vertical: true) }
                    if session.accounts.contains(where: { $0.outgoing.total > 0 }) { OutboxButton(session: session) }
                    ConnectionLabel(accounts: session.accounts)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
    }
}
#endif

/// The trash or junk of an account, to delete everything in it.
struct EmptyRequest: Equatable {
    let account: AccountID
    let label: LabelID
    let name: String
    let count: Int
}

/// Asks first, as this can't be undone.
struct EmptyDialog: ViewModifier {
    let session: SessionModel
    @Binding var emptying: EmptyRequest?

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete everything in \(emptying?.name ?? "") for good?", isPresented: .init(get: { emptying != nil }, set: { if !$0 { emptying = nil } }),
            presenting: emptying
        ) { request in
            Button("Delete", role: .destructive) { session.empty(request.label, in: request.account) }
        } message: { request in
            Text("This deletes \(request.count == 1 ? "1 conversation" : "\(request.count.formatted()) conversations") from the server. You can't undo this.")
        }
    }
}

extension SessionModel {
    /// For the trash or junk on screen, if there's anything in it.
    var emptyRequest: EmptyRequest? { place.flatMap(emptyRequest(for:)) }

    func emptyRequest(for place: MailPlace) -> EmptyRequest? {
        guard case .label(let id, let label) = place, let label = account(id)?.sidebar.labels.label(label), [.trash, .junk].contains(label.role), label.total > 0
        else { return nil }
        return EmptyRequest(account: id, label: label.id, name: label.name, count: label.total)
    }
}

/// Mentions the accounts that have trouble, or else that everything is fine.
struct ConnectionLabel: View {
    let accounts: [AccountSession]

    var body: some View {
        let troubled = accounts.filter { $0.sidebar.status != .live }
        if troubled.isEmpty || accounts.count == 1 {
            let status = accounts.first?.sidebar.status ?? .stopped
            Label(status.text, systemImage: status.symbol)
        } else {
            ForEach(troubled.prefix(3)) { account in
                Label("\(account.style.name): \(account.sidebar.status.text)", systemImage: account.sidebar.status.symbol).lineLimit(2)
            }
        }
    }
}

extension SessionModel {
    /// What a menu offers for these rows. There can be thousands of labels, and the toolbar can search them.
    func menuLabels(for rows: [MessageRow]) -> [MailLabel] {
        guard let id = rows.first?.account, !rows.contains(where: { $0.account != id }), let account = account(id) else { return [] }
        // The first ones that can be chosen, without looking at all of them.
        return Array(account.sidebar.labels.labels.prefix(160).filter { [nil, .inbox, .archive, .important].contains($0.role) }.prefix(40))
    }

    var placeName: String? { name(of: listPlace) }

    /// Where the search looks, with the account if there are several.
    var searchName: String? {
        guard accounts.count > 1, case .label(let id, _) = searchPlace, let account = account(id), let name = name(of: searchPlace) else { return name(of: searchPlace) }
        return "\(name), \(account.style.name)"
    }

    func name(of place: MailPlace?) -> String? {
        switch place {
        case .allInboxes: "All Inboxes"
        case .allMail: "All Mail"
        case .label(let id, let label): account(id)?.sidebar.labels.label(label)?.name
        case nil: nil
        }
    }
}

#if os(macOS)
private struct ListPane: View {
    let session: SessionModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let list = session.list {
                MessageTable(
                    list: ObjectIdentifier(list), snapshot: list.snapshot, selection: session.selection.keys, isSelecting: session.isSelecting, styles: session.styles,
                    onVisibleRows: { list.visibleRowsChanged(to: $0) }, onSelect: { session.select($0.rows, keeping: $0.kept, loading: $0.missing) },
                    menu: { rows in
                        MessageMenu.items(for: rows, in: session) { make in Task { if let id = await make() { openWindow(id: ComposeWindow.id, value: id) } } }
                    },
                    onDrag: { session.dragged = $0 ?? (session.isSelecting ? [] : session.selection.rows) }
                )
                .overlay { ListPlaceholder(snapshot: list.snapshot, isSearch: session.showsResults) }
            } else {
                Color.clear
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .toolbar {
            ComposeButton(title: "New Message", symbol: "square.and.pencil") { await session.compose() }
        }
    }

    private var title: String {
        if session.showsResults { return "Search Results" }
        return session.placeName ?? "Bunkerli Mail"
    }

    private var subtitle: String {
        if session.isSearching { return "Searching…" }
        guard let snapshot = session.list?.snapshot, snapshot.isLoaded else { return "" }
        let isGrouped = session.list?.queries.values.contains(where: \.groupsConversations) == true
        let noun = isGrouped ? "conversation" : "message"
        let count = snapshot.count == 1 ? "1 \(noun)" : "\(snapshot.count.formatted()) \(noun)s"
        if session.showsResults { return [session.searchName, count].compactMap(\.self).joined(separator: " – ") }
        guard case .label(let id, _) = session.listPlace, let account = session.account(id) else { return count }
        return "\(account.style.name) – \(count)"
    }
}
#endif

struct ListPlaceholder: View {
    let snapshot: MessageListSnapshot
    let isSearch: Bool

    var body: some View {
        if !snapshot.isLoaded {
            if snapshot.problem == nil { ProgressView() } else {
                ContentUnavailableView(
                    isSearch ? "Can't search right now" : "Can't load messages", systemImage: "wifi.slash", description: Text("Bunkerli Mail will try again when the server can be reached."))
            }
        } else if snapshot.count == 0 {
            if isSearch {
                ContentUnavailableView("No results", systemImage: "magnifyingglass", description: Text("Nothing matches this search."))
            } else {
                ContentUnavailableView("No messages", systemImage: "tray")
            }
        }
    }
}

#if os(macOS)
private struct MessageToolbar: ToolbarContent {
    let session: SessionModel

    var body: some ToolbarContent {
        ToolbarItemGroup {
            if session.canEditDraft {
                ComposeButton(title: "Edit Draft", symbol: "pencil") { await session.editDraft() }
            } else {
                ComposeButton(title: "Reply", symbol: "arrowshape.turn.up.left") { await session.compose(.reply) }
                    .disabled(!session.canReply)
                ComposeButton(title: "Reply All", symbol: "arrowshape.turn.up.left.2") { await session.compose(.replyAll) }
                    .disabled(!session.canReply)
                ComposeButton(title: "Forward", symbol: "arrowshape.turn.up.right") { await session.compose(.forward) }
                    .disabled(!session.canForward)
            }
        }
        ToolbarItemGroup {
            LabelButton(session: session)
            ForEach(MessageAction.menu, id: \.self) { action in
                Button { session.perform(action) } label: {
                    Label(action.title(for: session), systemImage: action.symbol(for: session))
                }
                .help(action.title(for: session))
                .disabled(!session.canPerform(action))
            }
        }
    }
}

/// Asks in an alert of its own, because a menu has no window to show one in.
private struct EmptyCommand: View {
    let session: SessionModel?

    var body: some View {
        let request = session?.emptyRequest
        Button("Delete Everything in \(request?.name ?? "Trash")…") {
            guard let session, let request else { return }
            let alert = NSAlert()
            alert.messageText = "Delete everything in \(request.name) for good?"
            alert.informativeText = "This deletes \(request.count == 1 ? "1 conversation" : "\(request.count.formatted()) conversations") from the server. You can't undo this."
            alert.addButton(withTitle: "Delete").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { session.empty(request.label, in: request.account) }
        }
        .disabled(request == nil)
    }
}

#endif

// MARK: - Menus

struct StartSearchAction { let run: () -> Void }

extension FocusedValues {
    @Entry var mailSession: SessionModel?
    @Entry var startSearch: StartSearchAction?
    #if os(iOS)
    @Entry var openComposer: OpenComposer?
    #endif
}

/// The menu bar, which an iPad has too, and the keyboard shortcuts.
public struct MailCommands: Commands {
    @Bindable var app: AppModel
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    private var canWrite: Bool { !app.accounts.isEmpty }
    private func show(_ id: UUID) { openWindow(id: ComposeWindow.id, value: id) }
    #else
    @FocusedValue(\.openComposer) private var openComposer
    private var canWrite: Bool { openComposer != nil }
    private func show(_ id: UUID) { openComposer?(id) }
    #endif
    @FocusedValue(\.mailSession) private var session
    @FocusedValue(\.startSearch) private var startSearch

    public init(app: AppModel) { self.app = app }

    /// `session` is missing while a window for writing is in front, so these can't change a message
    /// behind it.
    private func open(_ make: @escaping (SessionModel) async -> UUID?) {
        guard let session else { return }
        Task { if let id = await make(session) { show(id) } }
    }

    public var body: some Commands {
        CommandMenu("Message") {
            Button("Undo Send") {
                guard let session = app.session else { return }
                Task { if let id = await session.undoSend() { show(id) } }
            }
            .keyboardShortcut("z", modifiers: [.command, .control]).disabled(!canWrite || app.session?.undoable == nil)
            Divider()
            Button("Reply") { open { await $0.compose(.reply) } }.keyboardShortcut("r").disabled(session?.canReply != true)
            Button("Reply All") { open { await $0.compose(.replyAll) } }
                .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(session?.canReply != true)
            Button("Forward") { open { await $0.compose(.forward) } }
                .keyboardShortcut("f", modifiers: [.command, .shift]).disabled(session?.canForward != true)
            Button("Edit Draft") { open { await $0.editDraft() } }.keyboardShortcut("e", modifiers: [.command, .shift]).disabled(session?.canEditDraft != true)
            Divider()
            ForEach(MessageAction.menu, id: \.self) { action in
                Button(action.title(for: session)) { session?.perform(action) }
                    .keyboardShortcut(action.shortcut)
                    .disabled(session?.canPerform(action) != true)
            }
            #if os(macOS)
            Divider()
            EmptyCommand(session: session)
            #endif
        }
        CommandGroup(after: .textEditing) {
            Button("Search Mail") { startSearch?.run() }.keyboardShortcut("f").disabled(startSearch == nil)
        }
        CommandGroup(before: .sidebar) {
            Toggle("Group by Conversation", isOn: $app.groupsConversations).disabled(app.accounts.isEmpty)
            Toggle("Show All Headers", isOn: Binding { session?.showsAllHeaders ?? false } set: { session?.showsAllHeaders = $0 })
                .keyboardShortcut("h", modifiers: [.command, .shift]).disabled(session == nil)
            MessageColorsPicker(colors: $app.messageColors).disabled(app.accounts.isEmpty)
            Divider()
        }
        // A second mail window would mean a second connection.
        CommandGroup(replacing: .newItem) {
            Button("New Message") {
                guard let session = app.session else { return }
                Task { if let id = await session.compose() { show(id) } }
            }
            .keyboardShortcut("n").disabled(!canWrite)
        }
    }
}

extension MessageAction {
    static let menu: [MessageAction] = [.archive, .trash, .junk, .toggleFlag, .toggleRead]

    /// What it would do to the selected messages.
    @MainActor private func turnsOn(in session: SessionModel?) -> Bool { session?.edit(selected: self)?.turnsOn ?? true }
    @MainActor func title(for session: SessionModel?) -> String { title(turningOn: turnsOn(in: session)) }
    @MainActor func symbol(for session: SessionModel?) -> String { symbol(turningOn: turnsOn(in: session)) }

    func title(turningOn: Bool) -> String {
        switch self {
        case .archive: "Archive"
        case .trash: "Move to Trash"
        case .junk: turningOn ? "Move to Junk" : "Not Junk"
        case .toggleFlag: turningOn ? "Flag" : "Remove Flag"
        case .toggleRead: turningOn ? "Mark as Read" : "Mark as Unread"
        }
    }

    func symbol(turningOn: Bool) -> String {
        switch self {
        case .archive: "archivebox"
        case .trash: "trash"
        case .junk: turningOn ? "xmark.bin" : "tray.and.arrow.down"
        case .toggleFlag: turningOn ? "flag" : "flag.slash"
        case .toggleRead: turningOn ? "envelope.open" : "envelope.badge"
        }
    }

    var shortcut: KeyboardShortcut {
        switch self {
        case .archive: .init("a", modifiers: [.command, .control])
        case .trash: .init(.delete, modifiers: .command)
        case .junk: .init("j", modifiers: [.command, .shift])
        case .toggleFlag: .init("l", modifiers: [.command, .shift])
        case .toggleRead: .init("u", modifiers: [.command, .shift])
        }
    }

    fileprivate var failureText: String {
        switch self {
        case .archive: "Couldn't archive the message. It's back in the list."
        case .trash: "Couldn't move the message to Trash. It's back in the list."
        case .junk: "Couldn't move the message. It's back in the list."
        case .toggleFlag: "Couldn't change the flag."
        case .toggleRead: "Couldn't change the read status."
        }
    }
}

extension SessionModel.Notice {
    var text: String {
        switch self {
        case .failed(let action): action.failureText
        case .someFailed: "Couldn't change some of the messages. They're back in the list."
        case .notEmptied: "Couldn't delete everything. Try again later."
        case .notOpened: "Couldn't open the message. Check your connection."
        case .labelNotChanged: "Couldn't change the label."
        case .labelNotCreated: "Couldn't add the new label."
        case .draftNotEditable: "Bunkerli Mail can't edit this draft, because it's encrypted, too long or already being saved."
        case .alreadySent: "This message is already on its way."
        }
    }
}

extension ConnectionStatus {
    var text: String {
        switch self {
        case .live: "Up to date"
        case .connecting: "Connecting…"
        case .offline: "Offline. Trying again soon."
        case .needsSignIn: "Password not accepted. Change it in Settings."
        case .stopped: "Not connected"
        }
    }

    var symbol: String {
        switch self {
        case .live: "checkmark.circle"
        case .connecting: "arrow.triangle.2.circlepath"
        case .offline, .stopped: "wifi.slash"
        case .needsSignIn: "person.crop.circle.badge.exclamationmark"
        }
    }
}
