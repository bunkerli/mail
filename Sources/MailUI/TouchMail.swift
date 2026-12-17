#if os(iOS)
import MailEngine
import MailPresentation
import SwiftUI
import UIKit

/// The whole app on iPhone and iPad.
public struct MailScreen: View {
    let app: AppModel
    @Environment(\.scenePhase) private var phase
    @State private var cover = PrivacyCover()

    public init(app: AppModel) { self.app = app }

    public var body: some View {
        Group {
            switch (app.state, app.session) {
            case (.ready, let session?): TouchSession(app: app, session: session)
            case (.settingUp, _):
                NavigationStack {
                    NewAccountForm(app: app) { _ in app.finishSetup() }.navigationTitle("Bunkerli Mail").navigationBarTitleDisplayMode(.inline)
                }
            default: ProgressView()
            }
        }
        .environment(app)
        .onChange(of: phase) {
            switch phase {
            case .background:
                let time = BackgroundTime()
                Task {
                    await app.enterBackground()
                    time.end()
                }
            case .active: app.enterForeground()
            default: break
            }
        }
    }
}

/// Asks iOS to let the app finish something before it's suspended.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() { id = UIApplication.shared.beginBackgroundTask { [weak self] in self?.end() } }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// iOS takes a picture of every app that the user leaves, and keeps it on disk. Decrypted mail must not be
/// in it, so this covers everything in time, also sheets.
@MainActor
final class PrivacyCover: NSObject {
    private(set) var window: UIWindow?

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(hide), name: UIScene.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(show), name: UIScene.willEnterForegroundNotification, object: nil)
    }

    @objc private func hide(_ notification: Notification) {
        guard window == nil, let scene = notification.object as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        let controller = UIViewController()
        controller.view.backgroundColor = .systemBackground
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        self.window = window
    }

    @objc private func show(_ notification: Notification) {
        window?.isHidden = true
        window = nil
    }
}

struct TouchSession: View {
    let app: AppModel
    @Bindable var session: SessionModel
    @Environment(\.horizontalSizeClass) private var width
    /// What an iPhone shows, where there's room for only one.
    @State private var column = NavigationSplitViewColumn.content
    @State private var composing: Composing?
    @State private var settings: SettingsPage?

    struct Composing: Identifiable { let id: UUID }

    private var isCompact: Bool { width == .compact }
    private var isCovered: Bool { composing != nil || settings != nil || session.preview != nil }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $column) {
            // Nothing in these columns is typed into but the search, which iOS moves itself. Otherwise the space
            // for the keyboard can stay behind after signing in.
            TouchSidebar(session: session, openSettings: { settings = .all }) { place in
                session.isChoosing = false
                // An iPhone shows the list only once it's there, or after a moment. iPads show the old one until then.
                session.select(place, patience: isCompact ? .milliseconds(200) : SessionModel.patience)
                guard isCompact else { return column = .content }
                Task {
                    await session.arrival()
                    if session.sidebarPlace == place { column = .content }
                }
            }
            .ignoresSafeArea(.keyboard)
        } content: {
            TouchListPane(app: app, session: session, isCompact: isCompact) { row in
                session.select(message: row)
                column = .detail
            }
            .ignoresSafeArea(.keyboard)
            .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 480)
        } detail: {
            TouchReader(session: session, isCompact: isCompact) { column = .content }.ignoresSafeArea(.keyboard)
        }
        // Back in the list, no message is open any more.
        .onChange(of: column) { if isCompact, column != .detail { session.select(message: nil) } }
        // Opened from a notification.
        .onChange(of: session.selectedMessage) { if isCompact, session.selectedMessage != nil { column = .detail } }
        .onChange(of: session.selection.keys.isEmpty) { if isCompact, column == .detail, session.selection.keys.isEmpty { column = .content } }
        .overlay(alignment: .bottom) { UndoSendBar(session: session).padding(.bottom, 56) }
        .environment(\.openComposer, OpenComposer { composing = Composing(id: $0) })
        .environment(\.openKeySettings, OpenKeySettings { settings = .keys })
        // Shortcuts mustn't change a message behind a sheet. Where only one column fits, the buttons are enough.
        .focusedSceneValue(\.mailSession, isCovered || isCompact ? nil : session)
        .focusedSceneValue(\.openComposer, isCovered ? nil : OpenComposer { composing = Composing(id: $0) })
        .sheet(item: $composing) { composing in
            if let model = session.composers[composing.id] {
                TouchCompose(app: app, model: model).onDisappear { session.closed(composing.id) }
            }
        }
        .sheet(item: $settings) { TouchSettings(app: app, page: $0) }
        .sheet(isPresented: .init(get: { session.preview != nil }, set: { if !$0 { session.closePreview() } })) {
            if let preview = session.preview { TouchPreview(model: preview) }
        }
    }
}

private struct TouchSidebar: View {
    let session: SessionModel
    let openSettings: () -> Void
    let onSelect: (MailPlace) -> Void
    @State private var emptying: EmptyRequest?

    var body: some View {
        TouchSidebarTable(
            snapshot: session.sidebar, selection: session.sidebarPlace, onToggle: { session.toggleCollapsed($0, label: $1) },
            onEmpty: { place in
                session.emptyRequest(for: place).map { request in
                    UIMenu(children: [UIAction(title: "Delete Everything in \(request.name)…", image: UIImage(systemName: "trash.slash"), attributes: .destructive) { _ in emptying = request }])
                }
            }, session: session, onSelect: onSelect)
            .ignoresSafeArea(.container)
            .modifier(EmptyDialog(session: session, emptying: $emptying))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    if session.accounts.contains(where: { $0.outgoing.total > 0 }) { OutboxButton(session: session) }
                    ConnectionLabel(accounts: session.accounts)
                }
                .font(.footnote).foregroundStyle(.secondary)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.bar)
            }
            .navigationTitle("Mailboxes").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Settings", systemImage: "gearshape", action: openSettings) }
    }
}

private struct TouchListPane: View {
    @Bindable var app: AppModel
    @Bindable var session: SessionModel
    let isCompact: Bool
    let onSelect: (MessageRow) -> Void
    @Environment(\.openComposer) private var openComposer
    @State private var emptying: EmptyRequest?
    @State private var picker: LabelPickerModel?
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        Group {
            if let list = session.list {
                TouchMessageTable(
                    list: ObjectIdentifier(list), snapshot: list.snapshot, selection: session.selection.keys, isChoosing: session.isChoosing, styles: session.accounts.count > 1 ? session.styles : [],
                    onVisibleRows: { list.visibleRowsChanged(to: $0) }, onSelect: onSelect, onRefresh: { await session.refresh() },
                    leading: { swipes([.toggleRead, .toggleFlag], $0) }, trailing: { swipes([.archive, .trash], $0) }, menu: { menu(for: $0) },
                    onTick: { row, isOn in session.select(session.selection.rows.filter { $0.key != row.key } + (isOn ? [row] : [])) },
                    onStartChoosing: { session.isChoosing = true }, onDrag: { drag($0) })
                    .ignoresSafeArea(.container)
                    .overlay { ListPlaceholder(snapshot: list.snapshot, isSearch: session.showsResults) }
            } else {
                Color.clear
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let notice = session.notice {
                Text(notice.text).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 10).background(.bar)
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(session.isChoosing)
        .searchable(text: $session.searchText, prompt: "Search")
        .searchFocused($isSearchFocused)
        .focusedSceneValue(\.startSearch, StartSearchAction { isSearchFocused = true })
        .sheet(isPresented: .init(get: { picker != nil }, set: { if !$0 { picker = nil } })) {
            if let picker { TouchLabelPicker(session: session, model: picker) }
        }
        .searchScopes($session.searchesAllMail) {
            // An iPhone has no room for the sidebar, which is where to choose this otherwise.
            if isCompact, session.place != session.everywhere {
                Text("All Mail").tag(true)
                Text(session.placeName ?? "This Label").tag(false)
            }
        }
        .modifier(EmptyDialog(session: session, emptying: $emptying))
        .toolbar { if session.isChoosing { choosingBar } else { usualBar } }
    }

    private var title: String {
        if session.isChoosing {
            let count = session.selection.keys.count
            return session.isSelecting ? "Selecting…" : count == 0 ? "Select Messages" : "\(count.formatted()) Selected"
        }
        return session.showsResults ? "Search Results" : session.placeName ?? "Bunkerli Mail"
    }

    /// What can be done with the ticked rows.
    @ToolbarContentBuilder private var choosingBar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Select All") { selectAll() }.disabled((session.list?.snapshot.count ?? 0) == 0)
        }
        ToolbarItem(placement: .topBarTrailing) { Button("Done", systemImage: "checkmark") { session.isChoosing = false } }
        ToolbarItemGroup(placement: .bottomBar) {
            ForEach([MessageAction.archive, .trash], id: \.self) { button($0) }
            Button("Labels", systemImage: "tag") { picker = LabelPickerModel(labels: session.labels) }
                .disabled(session.selectedFlags == nil || session.selectedAccount == nil)
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Menu("More Actions", systemImage: "ellipsis") { ForEach([MessageAction.toggleRead, .toggleFlag, .junk], id: \.self) { button($0) } }
        }
    }

    private func button(_ action: MessageAction) -> some View {
        Button(action.title(for: session), systemImage: action.symbol(for: session)) {
            session.perform(action)
            session.isChoosing = false
        }
        .disabled(!session.canPerform(action))
    }

    /// The newest ones, up to the limit. They may have to load first.
    private func selectAll() {
        guard let snapshot = session.list?.snapshot, snapshot.count > 0 else { return }
        let count = min(snapshot.count, MessageSelection.limit)
        session.select([], loading: [RowSpan(0..<count, first: snapshot.row(at: 0)?.key, last: snapshot.row(at: count - 1)?.key)])
    }

    /// Takes all ticked rows along if it's one of them.
    private func drag(_ rows: [MessageRow]) {
        guard let row = rows.first, session.isChoosing, session.selection.keys.contains(row.key) else { return session.dragged = rows }
        session.dragged = session.isSelecting ? [] : session.selection.rows
    }

    @ToolbarContentBuilder private var usualBar: some ToolbarContent {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis") {
                    Button("Select Messages", systemImage: "checkmark.circle") { session.isChoosing = true }
                    Toggle("Group by Conversation", isOn: $app.groupsConversations)
                    if let request = session.emptyRequest {
                        Button("Delete Everything in \(request.name)…", systemImage: "trash.slash", role: .destructive) { emptying = request }
                    }
                }
            }
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                ComposeButton(title: "New Message", symbol: "square.and.pencil") { await session.compose() }
            }
    }

    /// Only what's out of the ordinary, or else how much there is.
    private var subtitle: String {
        if session.isSearching { return "Searching…" }
        if let account = session.accounts.first(where: { $0.sidebar.status != .live }) {
            return session.accounts.count > 1 ? "\(account.style.name): \(account.sidebar.status.text)" : account.sidebar.status.text
        }
        guard let snapshot = session.list?.snapshot, snapshot.isLoaded else { return "" }
        let isGrouped = session.list?.queries.values.contains(where: \.groupsConversations) == true
        let noun = isGrouped ? "conversation" : "message"
        let count = snapshot.count == 1 ? "1 \(noun)" : "\(snapshot.count.formatted()) \(noun)s"
        if session.showsResults { return [session.searchName, count].compactMap(\.self).joined(separator: " – ") }
        guard session.accounts.count > 1, case .label(let id, _) = session.listPlace, let account = session.account(id) else { return count }
        return "\(account.style.name) – \(count)"
    }

    private func swipes(_ actions: [MessageAction], _ row: MessageRow) -> [SwipeAction] {
        actions.compactMap { action in
            session.edit(action, on: [row]).map { edit in
                SwipeAction(title: action.title(turningOn: edit.turnsOn), symbol: action.symbol(turningOn: edit.turnsOn), color: action.color) {
                    session.perform(action, on: [row])
                }
            }
        }
    }

    /// What holding a row offers.
    private func menu(for row: MessageRow) -> UIMenu? {
        func open(_ make: @escaping () async -> UUID?) { Task { if let id = await make() { openComposer(id) } } }
        // About all ticked rows if this is one of them.
        let isTicked = session.isChoosing && session.selection.keys.contains(row.key)
        if isTicked, session.isSelecting { return nil }
        let rows = isTicked ? session.selection.rows : [row]
        var answers: [UIAction] = []
        if rows.count > 1 {
            // Only one message at a time can be answered.
        } else if row.isDraft {
            answers = [UIAction(title: "Edit Draft", image: UIImage(systemName: "pencil")) { _ in open { await session.editDraft(row) } }]
        } else {
            for (kind, title, symbol) in Draft.Kind.answers {
                answers.append(UIAction(title: title, image: UIImage(systemName: symbol)) { _ in open { await session.compose(kind, to: row) } })
            }
        }
        let actions = MessageAction.menu.compactMap { action in
            session.edit(action, on: rows).map { edit in
                UIAction(
                    title: action.title(turningOn: edit.turnsOn), image: UIImage(systemName: action.symbol(turningOn: edit.turnsOn)),
                    attributes: action == .trash ? .destructive : []) { _ in
                        session.perform(action, on: rows)
                        session.isChoosing = false
                    }
            }
        }
        let labels = session.menuLabels(for: rows).map { label in
            let count = rows.count { $0.shownFlags.labels.contains(label.id) }
            return UIAction(title: label.name, state: count == 0 ? .off : count == rows.count ? .on : .mixed) { _ in session.toggle(label.id, on: rows) }
        }
        var parts = [UIMenu(options: .displayInline, children: answers), UIMenu(options: .displayInline, children: actions)]
        if !labels.isEmpty { parts.append(UIMenu(title: "Labels", image: UIImage(systemName: "tag"), children: labels)) }
        return UIMenu(children: parts)
    }
}

extension Draft.Kind {
    static let answers: [(Draft.Kind, String, String)] = [
        (.reply, "Reply", "arrowshape.turn.up.left"), (.replyAll, "Reply All", "arrowshape.turn.up.left.2"), (.forward, "Forward", "arrowshape.turn.up.right"),
    ]
}

extension MessageAction {
    fileprivate var color: UIColor {
        switch self {
        case .archive: .systemPurple
        case .trash: .systemRed
        case .junk: .systemBrown
        case .toggleFlag: .systemOrange
        case .toggleRead: .systemBlue
        }
    }
}
#endif
