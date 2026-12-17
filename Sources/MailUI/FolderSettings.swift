#if os(macOS)
import AppKit
#endif
import MailEngine
import MailPresentation
import SwiftUI

/// One label in Settings, in the order the sidebar has them, hidden ones included.
struct FolderRow: Sendable {
    let label: MailLabel
    let isShown: Bool
    /// A label above it is hidden, which hides this one too.
    let isUnderHidden: Bool

    /// Takes as long as there are labels, so never on the main actor.
    @concurrent
    static func make(_ labels: [MailLabel], _ settings: SidebarSettings) async -> [FolderRow] {
        var rows: [FolderRow] = [], above: [(depth: Int, hides: Bool)] = []
        for label in settings.arranged(labels, includingHidden: true) {
            while let last = above.last, last.depth >= label.depth { above.removeLast() }
            let isUnderHidden = above.last?.hides ?? false, isShown = !settings.hidden.contains(label.id)
            rows.append(FolderRow(label: label, isShown: isShown, isUnderHidden: isUnderHidden))
            above.append((label.depth, isUnderHidden || !isShown))
        }
        return rows
    }

    /// The order after `id` was dropped above the row at `position`.
    @concurrent
    static func order(_ rows: [FolderRow], moving id: LabelID, to position: Int) async -> [LabelID] {
        var ids = rows.map(\.label.id)
        guard let from = ids.firstIndex(of: id) else { return ids }
        ids.remove(at: from)
        ids.insert(id, at: max(0, min(from < position ? position - 1 : position, ids.count)))
        return ids
    }
}

/// Which of an account's labels the sidebar shows, and in what order.
struct FolderSettings: View {
    let app: AppModel
    let account: StoredAccount
    @State private var rows: [FolderRow]?

    #if os(macOS)
    private let explanation = "Drag folders to change their order. Unchecked ones stay out of the sidebar, with the folders inside them."
    #else
    private let explanation = "Drag folders to change their order. Tap one to hide or show it, with the folders inside it."
    #endif

    private var labels: LabelSnapshot? { app.session?.account(account.id)?.sidebar.labels }
    private struct Shown: Hashable { let version: UInt64?, settings: SidebarSettings }

    var body: some View {
        content.task(id: Shown(version: labels?.version, settings: account.sidebar)) {
            guard let labels else { return }
            rows = await FolderRow.make(labels.labels, account.sidebar)
        }
    }

    #if os(macOS)
    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Folders of \(account.style.name)").font(.title2.weight(.semibold)).lineLimit(1)
                Text(explanation)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let rows, !rows.isEmpty {
                FolderTable(rows: rows, onToggle: toggle, onMove: move)
                    .clipShape(.rect(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            } else {
                ContentUnavailableView("No folders yet", systemImage: "folder", description: Text("They appear once Bunkerli Mail has loaded them from the server."))
            }
            HStack {
                Text("Click an account's name in the sidebar to hide or show all its folders.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Use the Server's Order") { app.update(account.id) { $0.sidebar.order = [] } }.disabled(account.sidebar.order.isEmpty)
            }
        }
        .padding(20)
    }
    #else
    private var content: some View {
        VStack(spacing: 0) {
            if let rows, !rows.isEmpty {
                FolderTable(rows: rows, onToggle: toggle, onMove: move)
            } else {
                ContentUnavailableView("No folders yet", systemImage: "folder", description: Text("They appear once Bunkerli Mail has loaded them from the server."))
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text(explanation).foregroundStyle(.secondary)
                Button("Use the Server's Order") { app.update(account.id) { $0.sidebar.order = [] } }.disabled(account.sidebar.order.isEmpty)
            }
            .font(.footnote).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 10)
        }
        // Nothing is typed here, and the space for a keyboard can stay behind on iPad.
        .ignoresSafeArea(.keyboard)
    }
    #endif

    private func toggle(_ id: LabelID) {
        app.update(account.id) { if $0.sidebar.hidden.remove(id) == nil { $0.sidebar.hidden.insert(id) } }
    }

    private func move(_ id: LabelID, _ position: Int) {
        guard let rows else { return }
        Task {
            let order = await FolderRow.order(rows, moving: id, to: position)
            app.update(account.id) { $0.sidebar.order = order }
        }
    }
}

#if os(macOS)
/// A table, like the sidebar, so that many labels cost nothing extra.
struct FolderTable: NSViewRepresentable {
    let rows: [FolderRow]
    let onToggle: (LabelID) -> Void
    let onMove: (LabelID, Int) -> Void

    func makeCoordinator() -> Controller { Controller() }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }
    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.onToggle = onToggle
        context.coordinator.onMove = onMove
        context.coordinator.show(rows)
    }

    @MainActor
    final class Controller: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        static let dragType = NSPasteboard.PasteboardType("bunkerli-mail.label")
        let scrollView = NSScrollView()
        let table = NSTableView()
        private(set) var rows: [FolderRow] = []
        var onToggle: (LabelID) -> Void = { _ in }
        var onMove: (LabelID, Int) -> Void = { _, _ in }

        override init() {
            super.init()
            table.addTableColumn(NSTableColumn(identifier: .init("folder")))
            table.headerView = nil
            table.style = .inset
            table.rowHeight = 26
            table.usesAlternatingRowBackgroundColors = true
            table.dataSource = self
            table.delegate = self
            table.setAccessibilityLabel("Folders")
            table.registerForDraggedTypes([Self.dragType])
            table.setDraggingSourceOperationMask(.move, forLocal: true)
            scrollView.documentView = table
            scrollView.hasVerticalScroller = true
        }

        func show(_ new: [FolderRow]) {
            rows = new
            table.reloadData()  // Asks only for the rows on screen.
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let cell = tableView.makeView(withIdentifier: Cell.identifier, owner: nil) as? Cell ?? Cell()
            cell.show(rows[row]) { [weak self] id in self?.onToggle(id) }
            return cell
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            let item = NSPasteboardItem()
            item.setString(rows[row].label.id.rawValue, forType: Self.dragType)
            return item
        }

        func tableView(
            _ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation
        ) -> NSDragOperation {
            guard info.draggingSource as? NSTableView === table else { return [] }
            if operation == .on { tableView.setDropRow(row, dropOperation: .above) }
            return .move
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard let raw = info.draggingPasteboard.string(forType: Self.dragType) else { return false }
            onMove(LabelID(rawValue: raw), row)
            return true
        }
    }

    @MainActor
    final class Cell: NSTableCellView {
        static let identifier = NSUserInterfaceItemIdentifier("FolderCell")
        let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        private let handle = NSImageView()
        private var indent: NSLayoutConstraint!
        private var id: LabelID?
        private var toggle: (LabelID) -> Void = { _ in }

        init() {
            super.init(frame: .zero)
            identifier = Self.identifier
            checkbox.target = self
            checkbox.action = #selector(changed)
            checkbox.lineBreakMode = .byTruncatingTail
            handle.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)
            handle.contentTintColor = .tertiaryLabelColor
            for view in [checkbox, handle] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
                view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
            }
            indent = checkbox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4)
            NSLayoutConstraint.activate([
                indent, checkbox.trailingAnchor.constraint(lessThanOrEqualTo: handle.leadingAnchor, constant: -8),
                handle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            ])
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        func show(_ row: FolderRow, toggle: @escaping (LabelID) -> Void) {
            id = row.label.id
            self.toggle = toggle
            checkbox.title = row.label.name
            checkbox.state = row.isShown && !row.isUnderHidden ? .on : .off
            checkbox.isEnabled = !row.isUnderHidden
            checkbox.toolTip = row.isUnderHidden ? "Hidden with the folder it's in" : nil
            indent.constant = 4 + CGFloat(min(row.label.depth, 6)) * 18
        }

        @objc private func changed() { if let id { toggle(id) } }
    }
}
#endif

#if os(iOS)
/// A table, like the sidebar, so that many labels cost nothing extra.
struct FolderTable: UIViewRepresentable {
    let rows: [FolderRow]
    let onToggle: (LabelID) -> Void
    let onMove: (LabelID, Int) -> Void

    func makeCoordinator() -> Controller { Controller() }
    func makeUIView(context: Context) -> UITableView { context.coordinator.table }
    func updateUIView(_ view: UITableView, context: Context) {
        (context.coordinator.onToggle, context.coordinator.onMove) = (onToggle, onMove)
        context.coordinator.show(rows)
    }

    @MainActor
    final class Controller: NSObject, UITableViewDataSource, UITableViewDelegate {
        let table = UITableView(frame: .zero, style: .plain)
        private(set) var rows: [FolderRow] = []
        var onToggle: (LabelID) -> Void = { _ in }
        var onMove: (LabelID, Int) -> Void = { _, _ in }

        override init() {
            super.init()
            table.register(UITableViewCell.self, forCellReuseIdentifier: "Folder")
            table.estimatedRowHeight = 0
            table.rowHeight = max(44, UIFont.preferredFont(forTextStyle: .body).lineHeight + 20)
            table.dataSource = self
            table.delegate = self
            table.isEditing = true
            table.allowsSelectionDuringEditing = true
            table.accessibilityLabel = "Folders"
            table.accessibilityIdentifier = "folders"
        }

        func show(_ new: [FolderRow]) {
            rows = new
            table.reloadData()  // Asks only for the rows on screen.
        }

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

        func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: "Folder", for: path), row = rows[path.row], isOn = row.isShown && !row.isUnderHidden
            var content = cell.defaultContentConfiguration()
            content.text = row.label.name
            content.textProperties.numberOfLines = 1
            content.textProperties.color = isOn ? .label : .tertiaryLabel
            content.image = UIImage(systemName: isOn ? "checkmark.circle.fill" : "circle")
            content.imageProperties.tintColor = row.isUnderHidden ? .tertiaryLabel : .tintColor
            content.directionalLayoutMargins.leading = 16 + CGFloat(min(row.label.depth, 6)) * 18
            cell.contentConfiguration = content
            cell.accessibilityValue = isOn ? "Shown" : "Hidden"
            return cell
        }

        func tableView(_ tableView: UITableView, editingStyleForRowAt path: IndexPath) -> UITableViewCell.EditingStyle { .none }
        func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt path: IndexPath) -> Bool { false }
        /// One inside a hidden folder is hidden with it.
        func tableView(_ tableView: UITableView, willSelectRowAt path: IndexPath) -> IndexPath? { rows[path.row].isUnderHidden ? nil : path }

        func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
            tableView.deselectRow(at: path, animated: true)
            onToggle(rows[path.row].label.id)
        }

        func tableView(_ tableView: UITableView, moveRowAt from: IndexPath, to: IndexPath) {
            // The row is taken out first here, but `onMove` wants the row that it goes above.
            let id = rows[from.row].label.id
            rows.insert(rows.remove(at: from.row), at: to.row)
            onMove(id, to.row > from.row ? to.row + 1 : to.row)
        }
    }
}
#endif
