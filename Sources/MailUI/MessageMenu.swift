#if os(macOS)
import AppKit
import MailEngine
import MailPresentation

/// A menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, symbol: String? = nil, isEnabled: Bool = true, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(choose), keyEquivalent: "")
        target = self
        self.isEnabled = isEnabled
        image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
    @objc func choose() { run() }
}

/// What a right click on messages offers.
@MainActor
enum MessageMenu {
    /// `rows` is `nil` for the selected ones. `open` opens a window to write in.
    static func items(for rows: [MessageRow]?, in session: SessionModel, open: @escaping (@escaping () async -> UUID?) -> Void) -> [NSMenuItem] {
        if rows == nil, session.isSelecting { return [] }
        let shown = rows ?? session.selection.rows
        guard let first = shown.first else { return [] }
        var items: [NSMenuItem] = []
        if shown.count == 1 {
            if first.isDraft {
                items.append(ActionItem("Edit Draft", symbol: "pencil") { open { await session.editDraft(first) } })
            } else {
                for (kind, title, symbol) in [(Draft.Kind.reply, "Reply", "arrowshape.turn.up.left"), (.replyAll, "Reply All", "arrowshape.turn.up.left.2"), (.forward, "Forward", "arrowshape.turn.up.right")] {
                    items.append(ActionItem(title, symbol: symbol) { open { await session.compose(kind, to: first) } })
                }
            }
            items.append(.separator())
        }
        for action in MessageAction.menu {
            guard let edit = session.edit(action, on: shown) else { continue }
            items.append(ActionItem(action.title(turningOn: edit.turnsOn), symbol: action.symbol(turningOn: edit.turnsOn)) { session.perform(action, on: rows) })
        }
        if let item = labelItem(rows, shown, session) { items += [.separator(), item] }
        return items
    }

    private static func labelItem(_ rows: [MessageRow]?, _ shown: [MessageRow], _ session: SessionModel) -> NSMenuItem? {
        let labels = session.menuLabels(for: shown)
        guard !labels.isEmpty else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for label in labels {
            let count = shown.count { $0.shownFlags.labels.contains(label.id) }
            let item = ActionItem(label.name) { session.toggle(label.id, on: rows) }
            item.state = count == 0 ? .off : count == shown.count ? .on : .mixed
            item.indentationLevel = min(label.depth, 6)
            menu.addItem(item)
        }
        let item = NSMenuItem(title: "Labels", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "tag", accessibilityDescription: nil)
        item.submenu = menu
        return item
    }
}
#endif
