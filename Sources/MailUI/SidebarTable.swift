#if os(macOS)
import AppKit
import MailEngine
import MailPresentation
import SwiftUI

/// The sidebar. It's a table for the same reason as the message list: a SwiftUI `List` compares all
/// its items on every change.
struct SidebarTable: NSViewRepresentable {
    let snapshot: SidebarSnapshot
    let selection: MailPlace?
    let session: SessionModel
    let onEmpty: (EmptyRequest) -> Void
    let onSelect: (MailPlace) -> Void

    func makeCoordinator() -> Controller { Controller() }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }
    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.onSelect = onSelect
        context.coordinator.onEmpty = onEmpty
        context.coordinator.session = session
        context.coordinator.update(snapshot, selection: selection)
    }

    @MainActor
    final class Controller: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        let scrollView = NSScrollView()
        let table = NSTableView()
        private(set) var snapshot = SidebarSnapshot.empty
        private var isUpdating = false
        var onSelect: (MailPlace) -> Void = { _ in }
        var onEmpty: (EmptyRequest) -> Void = { _ in }
        weak var session: SessionModel?

        override init() {
            super.init()
            table.addTableColumn(NSTableColumn(identifier: .init("label")))
            table.headerView = nil
            table.style = .sourceList
            table.rowHeight = 28
            table.usesAutomaticRowHeights = false
            table.allowsEmptySelection = true
            table.dataSource = self
            table.delegate = self
            table.setAccessibilityLabel("Accounts and labels")
            table.target = self
            table.action = #selector(clicked)
            table.registerForDraggedTypes([MessageTableController.dragType])
            table.draggingDestinationFeedbackStyle = .sourceList
            let menu = NSMenu()
            menu.delegate = self
            table.menu = menu
            scrollView.documentView = table
            scrollView.drawsBackground = false
            scrollView.hasVerticalScroller = true
        }

        func update(_ new: SidebarSnapshot, selection: MailPlace?) {
            isUpdating = true
            if new.version != snapshot.version {
                snapshot = new
                table.reloadData()  // Asks only for the rows on screen.
            }
            let index = selection.flatMap(new.index(of:)) ?? -1
            if index != table.selectedRow {
                if index >= 0 { table.selectRowIndexes([index], byExtendingSelection: false) } else { table.deselectAll(nil) }
            }
            isUpdating = false
        }

        func numberOfRows(in tableView: NSTableView) -> Int { snapshot.rows.count }

        /// An account's name shows or hides its labels. A label is chosen instead, and folds with its arrow.
        @objc func clicked() {
            guard snapshot.rows.indices.contains(table.clickedRow), case .account = snapshot.rows[table.clickedRow] else { return }
            toggle(at: table.clickedRow)
        }

        func toggle(at row: Int) {
            guard snapshot.rows.indices.contains(row) else { return }
            switch snapshot.rows[row] {
            case .account(let account, _): session?.toggleCollapsed(account.id)
            case .label(let account, let label, .some): session?.toggleCollapsed(account.id, label: label.id)
            case .label, .allInboxes, .allMail: break
            }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let cell = tableView.makeView(withIdentifier: Cell.identifier, owner: nil) as? Cell ?? Cell()
            cell.show(snapshot.rows[row])
            cell.onToggle = { [weak self, weak cell] in
                guard let self, let cell else { return }
                toggle(at: table.row(for: cell))
            }
            return cell
        }

        private func place(at row: Int) -> MailPlace? {
            guard snapshot.rows.indices.contains(row) else { return nil }
            return switch snapshot.rows[row] {
            case .allInboxes: .allInboxes
            case .allMail: .allMail
            case .label(let account, let label, _): .label(account.id, label.id)
            case .account: nil
            }
        }

        func menuNeedsUpdate(_ menu: NSMenu) { menu.items = menuItems(at: table.clickedRow) }

        func menuItems(at row: Int) -> [NSMenuItem] {
            guard let request = place(at: row).flatMap({ session?.emptyRequest(for: $0) }) else { return [] }
            return [ActionItem("Delete Everything in \(request.name)…", symbol: "trash.slash") { [onEmpty] in onEmpty(request) }]
        }

        // MARK: - Dropping messages

        func tableView(
            _ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation
        ) -> NSDragOperation {
            guard operation == .on, info.draggingPasteboard.types?.contains(MessageTableController.dragType) == true else { return [] }
            return self.operation(at: row, allowed: info.draggingSourceOperationMask)
        }

        /// With the Option key, only copying is allowed. Then the label is added, and nothing is taken off.
        func operation(at row: Int, allowed: NSDragOperation) -> NSDragOperation {
            switch place(at: row).flatMap({ session?.drop(on: $0, adding: allowed == .copy) }) {
            case .move: allowed.contains(.move) ? .move : .copy
            case .add: .copy
            case nil: []
            }
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            accept(at: row, allowed: info.draggingSourceOperationMask)
        }

        func accept(at row: Int, allowed: NSDragOperation) -> Bool {
            guard let session, let place = place(at: row), let drop = session.drop(on: place, adding: allowed == .copy) else { return false }
            session.accept(drop, on: place)
            return true
        }

        /// Account names only separate what's below them.
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            if case .account = snapshot.rows[row] { false } else { true }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, table.selectedRow >= 0 else { return }
            if let place = place(at: table.selectedRow) { onSelect(place) }
        }
    }

    @MainActor
    final class Cell: NSTableCellView {
        static let identifier = NSUserInterfaceItemIdentifier("LabelCell")
        private let icon = NSImageView()
        private let name = NSTextField(labelWithString: "")
        private let unread = NSTextField(labelWithString: "")
        /// Whether an account's labels, or those inside a label, are shown.
        let chevron = NSButton()
        var onToggle: () -> Void = {}
        private var indent: NSLayoutConstraint!
        /// The count moves left when there's an arrow.
        private var countAtEdge: NSLayoutConstraint!
        private var countBeforeArrow: NSLayoutConstraint!

        init() {
            super.init(frame: .zero)
            identifier = Self.identifier
            imageView = icon
            textField = name
            name.lineBreakMode = .byTruncatingTail
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            unread.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            unread.textColor = .secondaryLabelColor
            unread.setContentHuggingPriority(.required, for: .horizontal)
            chevron.isBordered = false
            chevron.imagePosition = .imageOnly
            chevron.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
            chevron.contentTintColor = .tertiaryLabelColor
            chevron.target = self
            chevron.action = #selector(toggled)
            for view in [icon, name, unread, chevron] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
                view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
            }
            indent = icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)
            countAtEdge = unread.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4)
            countBeforeArrow = unread.trailingAnchor.constraint(equalTo: chevron.leadingAnchor, constant: -2)
            countAtEdge.isActive = true
            NSLayoutConstraint.activate([
                indent, icon.widthAnchor.constraint(equalToConstant: 20),
                name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                unread.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 6),
                chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
                chevron.widthAnchor.constraint(equalToConstant: 16),
            ])
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        @objc private func toggled() { onToggle() }

        private func showChevron(folded: Bool) {
            chevron.isHidden = false
            countAtEdge.isActive = false
            countBeforeArrow.isActive = true
            let text = folded ? "Show folders" : "Hide folders"
            chevron.image = NSImage(systemSymbolName: folded ? "chevron.right" : "chevron.down", accessibilityDescription: text)
            chevron.toolTip = text
            chevron.setAccessibilityLabel(text)
        }

        func show(_ row: SidebarSnapshot.Row) {
            switch row {
            case .allInboxes(let count): show("All Inboxes", symbol: "tray.2", color: nil, unread: count)
            case .allMail: show("All Mail", symbol: "tray.full", color: nil, unread: 0)
            case .account(let account, let isCollapsed):
                show(account.name, symbol: "circle.fill", color: account.color.nsColor, unread: 0)
                name.font = .systemFont(ofSize: 11, weight: .semibold)
                name.textColor = .secondaryLabelColor
                icon.symbolConfiguration = .init(pointSize: 8, weight: .regular)
                showChevron(folded: isCollapsed)
                toolTip = isCollapsed ? "Show folders" : "Hide folders"
            case .label(let account, let label, let folding):
                show(label, color: account.color.nsColor)
                if let folding { showChevron(folded: folding) }
            }
        }

        private func show(_ text: String, symbol: String, color: NSColor?, unread count: Int, depth: Int = 0) {
            chevron.isHidden = true
            countBeforeArrow.isActive = false
            countAtEdge.isActive = true
            toolTip = nil
            name.stringValue = text
            name.font = .systemFont(ofSize: 13)
            name.textColor = .labelColor
            unread.stringValue = count > 0 ? count.formatted() : ""
            unread.setAccessibilityLabel(count > 0 ? "\(count) unread" : nil)
            indent.constant = 2 + CGFloat(min(depth, 6)) * 14
            icon.symbolConfiguration = nil
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.contentTintColor = color
        }

        private func show(_ label: MailLabel, color: NSColor) {
            let symbol = switch label.role {
            case .inbox: "tray"
            case .archive: "archivebox"
            case .drafts: "doc"
            case .sent: "paperplane"
            case .trash: "trash"
            case .junk: "xmark.bin"
            case .flagged: "flag"
            case .all: "tray.full"
            case .important, nil: "tag"
            }
            show(label.name, symbol: symbol, color: color, unread: label.unread, depth: label.depth)
        }
    }
}
#endif
