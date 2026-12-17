#if os(macOS)
import AppKit
import MailEngine
import MailPresentation
import SwiftUI

/// The message list. `NSTableView` asks only for the rows on screen, and with a fixed row height its
/// own layout doesn't depend on the number of rows. Nothing here loops over messages, except for the
/// selected ones, and `MessageSelection` limits how many those are.
struct MessageTable: NSViewRepresentable {
    /// Another one starts at the top.
    let list: ObjectIdentifier
    let snapshot: MessageListSnapshot
    let selection: [MessageKey]
    /// Some of the selected rows are still loading.
    var isSelecting = false
    var styles: [AccountStyle] = []
    let onVisibleRows: (Range<Int>) -> Void
    let onSelect: (MessageTableController.Choice) -> Void
    /// For the given rows, or for all selected ones if it's `nil`.
    var menu: ([MessageRow]?) -> [NSMenuItem] = { _ in [] }
    var onDrag: ([MessageRow]?) -> Void = { _ in }

    func makeCoordinator() -> MessageTableController { MessageTableController() }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }
    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.onVisibleRows = onVisibleRows
        context.coordinator.onSelect = onSelect
        context.coordinator.menu = menu
        context.coordinator.onDrag = onDrag
        context.coordinator.open(list)
        context.coordinator.update(snapshot, selection: selection, isSelecting: isSelecting, styles: styles)
    }
}

@MainActor
final class MessageTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    static let rowHeight: CGFloat = 66

    let scrollView = NSScrollView()
    let table: NSTableView = RowGridTable()
    static let dragType = NSPasteboard.PasteboardType("bunkerli-mail.messages")
    var onVisibleRows: (Range<Int>) -> Void = { _ in }
    /// What the user selected. `kept` was selected before and is far from the viewport, and `missing`
    /// hasn't loaded yet.
    struct Choice { var rows: [MessageRow] = [], kept: [MessageKey] = [], missing: [RowSpan] = [] }
    var onSelect: (Choice) -> Void = { _ in }
    /// For the given rows, or for all selected ones if it's `nil`.
    var menu: ([MessageRow]?) -> [NSMenuItem] = { _ in [] }
    var onDrag: ([MessageRow]?) -> Void = { _ in }

    private(set) var snapshot = MessageListSnapshot.empty
    private var selection: [MessageKey] = []
    private var styles: [AccountID: AccountStyle] = [:]
    private var reportedRows: Range<Int> = 0..<0
    private var isUpdating = false

    override init() {
        super.init()
        let column = NSTableColumn(identifier: .init("message"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = Self.rowHeight
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = .zero
        table.style = .fullWidth
        table.gridStyleMask = .solidHorizontalGridLineMask
        table.allowsMultipleSelection = true
        table.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Messages")
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        table.menu = menu
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(viewportChanged), name: name, object: scrollView.contentView)
        }
    }

    private var list: ObjectIdentifier?

    /// Forgets the rows of another list. The table stays, so it doesn't flash and keeps the keyboard.
    func open(_ new: ObjectIdentifier) {
        guard new != list else { return }
        defer { list = new }
        guard list != nil else { return }
        isUpdating = true
        (snapshot, selection, reportedRows, isWaitingForSelectedRow) = (.empty, [], 0..<0, false)
        table.deselectAll(nil)
        table.reloadData()
        scrollView.contentView.scroll(to: .init(x: 0, y: -scrollView.contentView.contentInsets.top))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        isUpdating = false
    }

    func update(_ new: MessageListSnapshot, selection newSelection: [MessageKey], isSelecting: Bool = false, styles newStyles: [AccountStyle] = []) {
        isUpdating = true
        // One per account, so there are only ever a few.
        styles = Dictionary(newStyles.map { ($0.id, $0) }) { first, _ in first }
        let old = snapshot
        // While scrolled down, keep the same message at the top when rows come or go above it.
        let top = table.rows(in: table.visibleRect).location
        let isScrolled = scrollView.contentView.bounds.minY > 1
        let anchor = isScrolled ? old.row(at: top)?.key : nil

        snapshot = new
        selection = newSelection
        if old.count != new.count {
            // AppKit fades new rows in, and in a window that isn't visible they'd stay transparent.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                table.noteNumberOfRowsChanged()
            }
        }
        if let anchor, let moved = new.index(of: anchor), moved != top {
            var origin = scrollView.contentView.bounds.origin
            origin.y += CGFloat(moved - top) * Self.rowHeight
            scrollView.contentView.scroll(to: origin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        // Covers the rows on screen and the few AppKit keeps ready around them.
        table.enumerateAvailableRowViews { rowView, row in
            (rowView.view(atColumn: 0) as? MessageCell).map { fill($0, row) }
        }
        var wanted = IndexSet(newSelection.compactMap(new.index(of:)))
        if newSelection.count > 1 || isSelecting {
            // These are selected too, but there's nothing to recognize them by until they load.
            for row in table.selectedRowIndexes where row < new.count && new.row(at: row) == nil { wanted.insert(row) }
        }
        if !wanted.isEmpty {
            if wanted != table.selectedRowIndexes { table.selectRowIndexes(wanted, byExtendingSelection: false) }
        } else if newSelection.isEmpty || new.isLoaded, table.selectedRow >= 0, !isWaitingForSelectedRow {
            table.deselectAll(nil)
        }
        isUpdating = false

        // The user moved onto a row that hadn't loaded, and now it has.
        if isWaitingForSelectedRow, let row = new.row(at: table.selectedRow) {
            isWaitingForSelectedRow = false
            onSelect(Choice(rows: [row]))
        }
        viewportChanged()
    }

    private var isWaitingForSelectedRow = false

    @objc private func viewportChanged() {
        let visible = table.rows(in: table.visibleRect)
        guard visible.length > 0 else { return }
        let rows = visible.location..<visible.location + visible.length
        guard rows != reportedRows else { return }
        reportedRows = rows
        onVisibleRows(rows)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { snapshot.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: MessageCell.identifier, owner: nil) as? MessageCell ?? MessageCell()
        fill(cell, row)
        return cell
    }

    private func fill(_ cell: MessageCell, _ row: Int) {
        let message = snapshot.row(at: row)
        cell.show(message, version: snapshot.version(at: row), at: row, style: message.flatMap { styles[$0.account] })
    }

    /// Looks at the selected rows only, however many there are in the list.
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdating else { return }
        let selected = table.selectedRowIndexes
        guard selected.count > 1 else {
            let row = snapshot.row(at: table.selectedRow)
            isWaitingForSelectedRow = row == nil && table.selectedRow >= 0
            let keys = row.map { [$0.key] } ?? []
            guard keys != selection else { return }
            selection = keys
            return onSelect(Choice(rows: row.map { [$0] } ?? []))
        }
        isWaitingForSelectedRow = false
        var choice = Choice(), missing = IndexSet()
        for index in selected {
            if let row = snapshot.row(at: index) { choice.rows.append(row) } else { missing.insert(index) }
        }
        if !missing.isEmpty {
            let away = selection.filter { snapshot.index(of: $0) == nil }
            if away.count == missing.count {
                choice.kept = away
            } else {
                // Where the user started from may have gone from memory since.
                let start = selection.count == 1 ? away.first : nil
                choice.missing = selected.rangeView.filter { missing.intersects(integersIn: $0) }.map { range in
                    let first = snapshot.row(at: range.lowerBound)?.key, last = snapshot.row(at: range.upperBound - 1)?.key
                    return RowSpan(range, first: first ?? (last == nil ? nil : start), last: last ?? (first == nil ? nil : start))
                }
            }
        }
        selection = choice.rows.map(\.key) + choice.kept
        onSelect(choice)
    }

    func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        let limit = MessageSelection.limit
        guard proposed.count > limit, let first = proposed.first, let last = proposed.last else { return proposed }
        // Start from where the user did.
        let isUpwards = table.selectedRow > first && table.selectedRow == last
        return proposed.intersection(IndexSet(integersIn: isUpwards ? last - limit + 1..<last + 1 : first..<first + limit))
    }

    func menuNeedsUpdate(_ menu: NSMenu) { menu.items = menuItems(at: table.clickedRow) }

    /// About the selected rows if the one clicked on is among them, or else only about that one.
    func menuItems(at index: Int) -> [NSMenuItem] {
        if table.selectedRowIndexes.contains(index) { return menu(nil) }
        return snapshot.row(at: index).map { menu([$0]) } ?? []
    }

    // MARK: - Dragging

    /// Says nothing about the message, since other apps could look at it.
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard snapshot.row(at: row) != nil else { return nil }
        let item = NSPasteboardItem()
        item.setString("", forType: Self.dragType)
        return item
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rows: IndexSet) {
        // Some of the selected rows may be too far away to be among `rows`.
        onDrag(rows.contains(where: table.selectedRowIndexes.contains) ? nil : rows.compactMap(snapshot.row(at:)))
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDrag([])
    }
}

/// Draws lines only between rows, not through the empty space below them.
private final class RowGridTable: NSTableView {
    override func drawGrid(inClipRect clipRect: NSRect) {
        let rows = NSRect(x: 0, y: 0, width: bounds.width, height: CGFloat(numberOfRows) * rowHeight)
        let visible = clipRect.intersection(rows)
        if !visible.isEmpty { super.drawGrid(inClipRect: visible) }
    }
}

/// A small number on a rounded background.
final class CountBadge: NSView {
    var number = 0 {
        didSet {
            guard number != oldValue else { return }
            setAccessibilityLabel("\(number) messages")
            toolTip = "\(number) messages in this conversation"
            needsDisplay = true
        }
    }
    var isOnAccent = false { didSet { if isOnAccent != oldValue { needsDisplay = true } } }

    private var text: NSAttributedString {
        let color = isOnAccent ? NSColor.white : .secondaryLabelColor
        return NSAttributedString(
            string: number > 999 ? "999+" : String(number),
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold), .foregroundColor: color])
    }

    var fittingWidth: CGFloat { max(17, text.size().width.rounded(.up) + 9) }

    override func draw(_ dirtyRect: NSRect) {
        (isOnAccent ? NSColor.white.withAlphaComponent(0.25) : .quaternaryLabelColor).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        let text = text, size = text.size()
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}

/// One row. `show` does nothing if the row hasn't changed since it was last drawn.
@MainActor
final class MessageCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("MessageCell")

    private let sender = NSTextField(labelWithString: "")
    private let date = NSTextField(labelWithString: "")
    private let subject = NSTextField(labelWithString: "")
    private let preview = NSTextField(labelWithString: "")
    private let unread = NSImageView()
    private let flag = NSImageView()
    private let attachment = NSImageView()
    /// How many messages the conversation has.
    let count = CountBadge()
    let accountTag = AccountTagView()
    private var countWidth = NSLayoutConstraint()
    private var shown: (row: Int, version: UInt64?, style: AccountStyle?)?
    private(set) var message: MessageRow?

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        unread.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Unread")
        unread.contentTintColor = .controlAccentColor
        unread.symbolConfiguration = .init(pointSize: 8, weight: .regular)
        flag.image = NSImage(systemSymbolName: "flag.fill", accessibilityDescription: "Flagged")
        flag.contentTintColor = .systemOrange
        flag.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        attachment.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: "Has attachment")
        attachment.contentTintColor = .secondaryLabelColor
        attachment.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        subject.font = .systemFont(ofSize: 12)
        preview.font = .systemFont(ofSize: 12)
        preview.textColor = .secondaryLabelColor
        date.font = .systemFont(ofSize: 11)
        date.textColor = .secondaryLabelColor
        for label in [sender, subject, preview, date] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        date.setContentCompressionResistancePriority(.required, for: .horizontal)
        date.setContentHuggingPriority(.required, for: .horizontal)
        for view in [unread, flag, attachment, sender, count, date, subject, preview, accountTag] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        // Without a number, its place closes up.
        countWidth = count.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            countWidth,
            unread.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            unread.widthAnchor.constraint(equalToConstant: 10),
            unread.centerYAnchor.constraint(equalTo: sender.centerYAnchor),
            sender.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            sender.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            count.leadingAnchor.constraint(equalTo: sender.trailingAnchor, constant: 4),
            count.centerYAnchor.constraint(equalTo: sender.centerYAnchor),
            count.heightAnchor.constraint(equalToConstant: 15),
            date.leadingAnchor.constraint(greaterThanOrEqualTo: count.trailingAnchor, constant: 8),
            date.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            date.firstBaselineAnchor.constraint(equalTo: sender.firstBaselineAnchor),
            subject.leadingAnchor.constraint(equalTo: sender.leadingAnchor),
            subject.topAnchor.constraint(equalTo: sender.bottomAnchor, constant: 2),
            subject.trailingAnchor.constraint(lessThanOrEqualTo: attachment.leadingAnchor, constant: -6),
            flag.trailingAnchor.constraint(equalTo: date.trailingAnchor),
            flag.centerYAnchor.constraint(equalTo: subject.centerYAnchor),
            flag.widthAnchor.constraint(equalToConstant: 14),
            attachment.trailingAnchor.constraint(equalTo: flag.leadingAnchor, constant: -2),
            attachment.centerYAnchor.constraint(equalTo: subject.centerYAnchor),
            attachment.widthAnchor.constraint(equalToConstant: 14),
            preview.leadingAnchor.constraint(equalTo: sender.leadingAnchor),
            preview.topAnchor.constraint(equalTo: subject.bottomAnchor, constant: 2),
            preview.trailingAnchor.constraint(lessThanOrEqualTo: accountTag.leadingAnchor, constant: -8),
            accountTag.trailingAnchor.constraint(equalTo: date.trailingAnchor),
            accountTag.centerYAnchor.constraint(equalTo: preview.centerYAnchor, constant: 1),
            accountTag.widthAnchor.constraint(lessThanOrEqualToConstant: 120),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            accountTag.isOnAccent = backgroundStyle == .emphasized
            count.isOnAccent = backgroundStyle == .emphasized
        }
    }

    func show(_ message: MessageRow?, version: UInt64?, at row: Int, style: AccountStyle? = nil) {
        if let shown, shown.row == row, shown.version == version, shown.style == style, version != nil, self.message?.key == message?.key { return }
        shown = (row, version, style)
        self.message = message
        sender.font = .systemFont(ofSize: 13, weight: message?.isUnread == true ? .semibold : .regular)
        sender.stringValue = message.map { $0.conversation?.senders ?? $0.sender?.displayName ?? "No sender" } ?? "Loading…"
        sender.textColor = message == nil ? .tertiaryLabelColor : .labelColor
        subject.stringValue = message.map { $0.subject.isEmpty ? "No subject" : $0.subject } ?? ""
        preview.stringValue = message?.preview ?? ""
        date.stringValue = message.map { Self.text(for: $0.receivedAt) } ?? ""
        unread.isHidden = message?.isUnread != true
        flag.isHidden = message?.isFlagged != true
        attachment.isHidden = message?.showsAttachment != true
        count.number = message?.conversation?.count ?? 0
        count.isHidden = message?.conversation == nil
        countWidth.constant = count.isHidden ? 0 : count.fittingWidth
        accountTag.isHidden = style == nil || message == nil
        if let style, message != nil { accountTag.show(style) }
    }

    private static func text(for date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .numeric, time: .omitted)
    }
}
#endif
