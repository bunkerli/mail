#if os(iOS)
import MailEngine
import MailPresentation
import SwiftUI
import UIKit

/// Tells when it has been laid out, which is also on every step of scrolling.
final class LayoutTable: UITableView {
    var onLayout: () -> Void = {}

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout()
    }
}

/// Marks a drag of messages. The model knows which.
final class DraggedMessages {}

/// Something to do with a message by swiping its row.
struct SwipeAction {
    let title: String, symbol: String
    let color: UIColor
    let run: () -> Void
}

/// The message list. Like the one on macOS, it knows only how many rows there are and looks up those on
/// screen. All rows are equally high, so nothing depends on how many there are.
///
/// `UITableView` does a little work for every row when it reloads, 4 ms for a million. So it never has more than
/// `maxRows`, around those on screen. The others are empty space above and below, so scrolling is the same.
struct TouchMessageTable: UIViewRepresentable {
    /// Another one starts at the top.
    let list: ObjectIdentifier
    let snapshot: MessageListSnapshot
    let selection: [MessageKey]
    /// Rows have a circle to tick, and don't open.
    var isChoosing = false
    var styles: [AccountStyle] = []
    let onVisibleRows: (Range<Int>) -> Void
    let onSelect: (MessageRow) -> Void
    var onRefresh: () async -> Void = {}
    var leading: (MessageRow) -> [SwipeAction] = { _ in [] }
    var trailing: (MessageRow) -> [SwipeAction] = { _ in [] }
    var menu: (MessageRow) -> UIMenu? = { _ in nil }
    var onTick: (MessageRow, Bool) -> Void = { _, _ in }
    var onStartChoosing: () -> Void = {}
    /// The rows being dragged, which are none at the end.
    var onDrag: ([MessageRow]) -> Void = { _ in }

    func makeCoordinator() -> TouchMessageTableController { TouchMessageTableController() }
    func makeUIView(context: Context) -> UITableView { context.coordinator.table }
    func updateUIView(_ view: UITableView, context: Context) {
        let controller = context.coordinator
        controller.onVisibleRows = onVisibleRows
        controller.onSelect = onSelect
        controller.onRefresh = onRefresh
        (controller.leading, controller.trailing, controller.menu) = (leading, trailing, menu)
        (controller.onTick, controller.onStartChoosing, controller.onDrag) = (onTick, onStartChoosing, onDrag)
        controller.open(list)
        controller.update(snapshot, selection: selection, isChoosing: isChoosing, styles: styles)
    }
}

@MainActor
final class TouchMessageTableController: NSObject, UITableViewDataSource, UITableViewDelegate, UITableViewDragDelegate {
    let table = LayoutTable(frame: .zero, style: .plain)
    var onVisibleRows: (Range<Int>) -> Void = { _ in }
    var onSelect: (MessageRow) -> Void = { _ in }
    var onRefresh: () async -> Void = {}
    var leading: (MessageRow) -> [SwipeAction] = { _ in [] }
    var trailing: (MessageRow) -> [SwipeAction] = { _ in [] }
    var menu: (MessageRow) -> UIMenu? = { _ in nil }
    var onTick: (MessageRow, Bool) -> Void = { _, _ in }
    var onStartChoosing: () -> Void = {}
    var onDrag: ([MessageRow]) -> Void = { _ in }

    static let maxRows = 10_000

    private(set) var snapshot = MessageListSnapshot.empty
    /// The messages that the table has rows for.
    private(set) var window = 0..<0
    /// At most `MessageSelection.limit`.
    private var selection: [MessageKey] = []
    private var styles: [AccountID: AccountStyle] = [:]
    private var reportedRows: Range<Int> = 0..<0
    /// Reloading would close the buttons next to a row, so newer rows wait until the user is done with them.
    private var isSwiping = false
    private var isTicking = false
    private var waiting: MessageListSnapshot?
    /// The user tapped a row that hadn't loaded. It opens once it has, unless they do something else first.
    private var tapped: Int?

    override init() {
        super.init()
        table.register(TouchMessageCell.self, forCellReuseIdentifier: TouchMessageCell.identifier)
        table.estimatedRowHeight = 0
        table.estimatedSectionHeaderHeight = 0
        table.estimatedSectionFooterHeight = 0
        table.sectionHeaderTopPadding = 0
        table.rowHeight = TouchMessageCell.height(for: table.traitCollection)
        table.separatorInset = .init(top: 0, left: TouchMessageCell.indent, bottom: 0, right: 0)
        table.dataSource = self
        table.delegate = self
        table.accessibilityLabel = "Messages"
        table.accessibilityIdentifier = "messages"
        table.keyboardDismissMode = .onDrag
        table.allowsMultipleSelectionDuringEditing = true
        table.dragDelegate = self
        table.dragInteractionEnabled = true
        table.onLayout = { [weak self] in self?.reportVisibleRows() }
        table.refreshControl = UIRefreshControl(frame: .zero, primaryAction: UIAction { [weak self] _ in
            Task {
                await self?.onRefresh()
                self?.table.refreshControl?.endRefreshing()
            }
        })
        table.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (table: LayoutTable, _) in
            table.rowHeight = TouchMessageCell.height(for: table.traitCollection)
            table.reloadData()
        }
    }

    private var list: ObjectIdentifier?

    /// Forgets the rows of another list. The table stays, so it doesn't flash.
    func open(_ new: ObjectIdentifier) {
        guard new != list else { return }
        defer { list = new }
        guard list != nil else { return }
        let wasSwiping = isSwiping
        (snapshot, window, selection, reportedRows, isSwiping, waiting, tapped) = (.empty, 0..<0, [], 0..<0, false, nil, nil)
        if wasSwiping { table.setEditing(false, animated: false) }
        table.reloadData()
        table.setContentOffset(.init(x: 0, y: -table.adjustedContentInset.top), animated: false)
    }

    func update(_ new: MessageListSnapshot, selection newSelection: [MessageKey], isChoosing: Bool = false, styles newStyles: [AccountStyle] = []) {
        // One per account, so there are only ever a few.
        styles = Dictionary(newStyles.map { ($0.id, $0) }) { first, _ in first }
        selection = newSelection
        if isChoosing != isTicking {
            isTicking = isChoosing
            isSwiping = false
            tapped = nil
            table.setEditing(isChoosing, animated: table.window != nil)
        }
        if isSwiping { waiting = new } else { show(new) }
    }

    private func show(_ new: MessageListSnapshot) {
        let old = snapshot, height = table.rowHeight
        // While scrolled down, keep the same message at the top when rows come or go above it.
        let offset = table.contentOffset.y + table.adjustedContentInset.top
        let top = Int(max(0, offset) / height)
        let anchor = offset > 1 ? old.row(at: top)?.key : nil
        let newTop = anchor.flatMap(new.index(of:)) ?? top
        snapshot = new
        let newWindow = Self.window(around: newTop, of: new.count, now: window)
        if old.count != new.count || newWindow != window {
            window = newWindow
            table.reloadData()
            // There's no telling where it went.
            tapped = nil
        }
        if newTop != top {
            table.layoutIfNeeded()
            table.contentOffset.y += CGFloat(newTop - top) * height
        }
        for cell in table.visibleCells { if let path = table.indexPath(for: cell) { fill(cell, index(path)) } }
        select()
        reportVisibleRows()
        if let row = tapped.flatMap(new.row(at:)) {
            tapped = nil
            // Not while SwiftUI is updating.
            Task { onSelect(row) }
        }
    }

    /// Stays as it is until the rows on screen come close to its end.
    private static func window(around row: Int, of count: Int, now: Range<Int>) -> Range<Int> {
        guard count > maxRows else { return 0..<count }
        let margin = maxRows / 10
        let isFine = now.count == maxRows && now.upperBound <= count && (now.lowerBound == 0 || row >= now.lowerBound + margin)
            && (now.upperBound == count || row < now.upperBound - margin)
        guard !isFine else { return now }
        let start = min(max(0, row - maxRows / 2), count - maxRows)
        return start..<start + maxRows
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let new = Self.window(around: Int(max(0, table.contentOffset.y) / table.rowHeight), of: snapshot.count, now: window)
        guard new != window else { return }
        window = new
        table.reloadData()
        select()
    }

    private func index(_ path: IndexPath) -> Int { window.lowerBound + path.row }

    private func select() {
        let wanted = Set((tapped.map { [$0] } ?? selection.compactMap(snapshot.index(of:))).filter(window.contains).map { IndexPath(row: $0 - window.lowerBound, section: 0) })
        let current = Set(table.indexPathsForSelectedRows ?? [])
        for path in current.subtracting(wanted) { table.deselectRow(at: path, animated: wanted.isEmpty) }
        for path in wanted.subtracting(current) { table.selectRow(at: path, animated: false, scrollPosition: .none) }
    }

    private func reportVisibleRows() {
        guard table.bounds.height > 0, snapshot.count > 0 else { return }
        let first = max(0, Int(table.contentOffset.y / table.rowHeight))
        let last = min(snapshot.count, Int((table.contentOffset.y + table.bounds.height) / table.rowHeight) + 1)
        guard first < last, first..<last != reportedRows else { return }
        reportedRows = first..<last
        onVisibleRows(reportedRows)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { window.count }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat { CGFloat(window.lowerBound) * table.rowHeight }

    func tableView(_ tableView: UITableView, heightForFooterInSection section: Int) -> CGFloat {
        CGFloat(snapshot.count - window.upperBound) * table.rowHeight
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? { nil }
    func tableView(_ tableView: UITableView, viewForFooterInSection section: Int) -> UIView? { nil }

    func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: TouchMessageCell.identifier, for: path)
        fill(cell, index(path))
        return cell
    }

    private func fill(_ cell: UITableViewCell, _ row: Int) {
        let message = snapshot.row(at: row)
        (cell as? TouchMessageCell)?.show(message, version: snapshot.version(at: row), at: row, style: message.flatMap { styles[$0.account] })
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard tapped != nil else { return }
        tapped = nil
        select()
    }

    /// Placeholders can't be ticked yet.
    func tableView(_ tableView: UITableView, willSelectRowAt path: IndexPath) -> IndexPath? {
        guard let row = snapshot.row(at: index(path)) else { return isTicking ? nil : path }
        return isTicking && selection.count >= MessageSelection.limit && !selection.contains(row.key) ? nil : path
    }

    func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        guard let row = snapshot.row(at: index(path)) else { return tapped = isTicking ? nil : index(path) }
        tapped = nil
        if isTicking { onTick(row, true) } else { onSelect(row) }
    }

    func tableView(_ tableView: UITableView, didDeselectRowAt path: IndexPath) {
        if isTicking, let row = snapshot.row(at: index(path)) { onTick(row, false) }
    }

    /// Arrow keys open the next message, as on the Mac.
    func tableView(_ tableView: UITableView, selectionFollowsFocusForRowAt path: IndexPath) -> Bool { !isTicking }

    /// Two fingers tick one row after another.
    func tableView(_ tableView: UITableView, shouldBeginMultipleSelectionInteractionAt path: IndexPath) -> Bool { snapshot.row(at: index(path)) != nil }
    func tableView(_ tableView: UITableView, didBeginMultipleSelectionInteractionAt path: IndexPath) {
        guard !isTicking else { return }
        // At once, because the first rows follow before the view updates.
        isTicking = true
        table.setEditing(true, animated: true)
        onStartChoosing()
    }

    // MARK: - Dragging

    /// Says nothing about the message, and can't leave the app.
    func tableView(_ tableView: UITableView, itemsForBeginning session: any UIDragSession, at path: IndexPath) -> [UIDragItem] {
        guard let row = snapshot.row(at: index(path)) else { return [] }
        session.localContext = DraggedMessages()
        onDrag([row])
        return [UIDragItem(itemProvider: NSItemProvider())]
    }

    func tableView(_ tableView: UITableView, dragSessionIsRestrictedToDraggingApplication session: any UIDragSession) -> Bool { true }
    func tableView(_ tableView: UITableView, dragSessionDidEnd session: any UIDragSession) { onDrag([]) }

    // MARK: - Swiping and holding

    func tableView(_ tableView: UITableView, leadingSwipeActionsConfigurationForRowAt path: IndexPath) -> UISwipeActionsConfiguration? {
        configuration(snapshot.row(at: index(path)).map(leading) ?? [])
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt path: IndexPath) -> UISwipeActionsConfiguration? {
        configuration(snapshot.row(at: index(path)).map(trailing) ?? [])
    }

    private func configuration(_ actions: [SwipeAction]) -> UISwipeActionsConfiguration {
        UISwipeActionsConfiguration(actions: actions.map { action in
            let button = UIContextualAction(style: .normal, title: action.title) { _, _, done in
                action.run()
                done(true)
            }
            button.image = UIImage(systemName: action.symbol)
            button.backgroundColor = action.color
            return button
        })
    }

    func tableView(_ tableView: UITableView, willBeginEditingRowAt path: IndexPath) { isSwiping = true }

    func tableView(_ tableView: UITableView, didEndEditingRowAt path: IndexPath?) {
        isSwiping = false
        guard let waiting else { return }
        self.waiting = nil
        show(waiting)
    }

    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt path: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard let row = snapshot.row(at: index(path)), let menu = menu(row) else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in menu })
    }
}

/// A small number on a rounded background.
private final class CountLabel: UILabel {
    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: max(size.width + 10, size.height + 2), height: size.height + 2)
    }
}

/// One row. `show` does nothing if the row hasn't changed since it was last drawn.
final class TouchMessageCell: UITableViewCell {
    static let identifier = "Message"
    static let indent: CGFloat = 28
    private static let padding: CGFloat = 10, gap: CGFloat = 2

    private let sender = UILabel(), date = UILabel(), subject = UILabel(), preview = UILabel(), count = CountLabel()
    private let unread = UIImageView(), flag = UIImageView(), attachment = UIImageView()
    private let tagText = CountLabel()
    private var shown: (row: Int, version: UInt64?, style: AccountStyle?)?
    private(set) var message: MessageRow?

    /// Fits a line with the sender, one with the subject and two of the text.
    static func height(for traits: UITraitCollection) -> CGFloat {
        let sender = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traits).lineHeight
        let text = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traits).lineHeight
        return (sender + 3 * text + 2 * gap + 2 * padding + 1).rounded(.up)
    }

    override init(style: CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        for (label, font) in [(sender, UIFont.TextStyle.headline), (date, .subheadline), (subject, .subheadline), (preview, .subheadline), (count, .caption2), (tagText, .caption2)] {
            label.font = .preferredFont(forTextStyle: font)
            label.adjustsFontForContentSizeCategory = true
        }
        for label in [date, preview, count] { label.textColor = .secondaryLabel }
        preview.numberOfLines = 2
        // Light, because the text keeps its colors.
        let background = UIView()
        background.backgroundColor = .tintColor.withAlphaComponent(0.15)
        selectedBackgroundView = background
        for label in [count, tagText] {
            label.textAlignment = .center
            label.layer.cornerRadius = 5
            label.layer.masksToBounds = true
            label.setContentHuggingPriority(.required, for: .horizontal)
        }
        count.backgroundColor = .quaternarySystemFill
        date.setContentCompressionResistancePriority(.required, for: .horizontal)
        date.setContentHuggingPriority(.required, for: .horizontal)
        sender.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subject.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for (view, symbol, color, size) in [(unread, "circle.fill", UIColor.tintColor, 10.0), (flag, "flag.fill", .systemOrange, 12), (attachment, "paperclip", .secondaryLabel, 12)] {
            view.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: size))
            view.tintColor = color
        }
        for view in [unread, flag, attachment] {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
            view.contentMode = .center
        }

        // Hidden icons leave no gap in a stack.
        func line(_ views: [UIView]) -> UIStackView {
            let stack = UIStackView(arrangedSubviews: views)
            stack.spacing = 6
            stack.alignment = .center
            return stack
        }
        func space() -> UIView {
            let view = UIView()
            view.setContentHuggingPriority(.init(1), for: .horizontal)
            view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            return view
        }
        let lines = UIStackView(arrangedSubviews: [line([sender, count, space(), date]), line([subject, space(), attachment, flag, tagText]), preview])
        lines.axis = .vertical
        lines.spacing = Self.gap
        for view in [lines, unread] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        NSLayoutConstraint.activate([
            lines.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Self.indent),
            lines.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            lines.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Self.padding),
            unread.centerXAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Self.indent / 2),
            unread.centerYAnchor.constraint(equalTo: sender.centerYAnchor),
            tagText.widthAnchor.constraint(lessThanOrEqualToConstant: 120),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ message: MessageRow?, version: UInt64?, at row: Int, style: AccountStyle? = nil) {
        if let shown, shown.row == row, shown.version == version, shown.style == style, version != nil, self.message?.key == message?.key { return }
        shown = (row, version, style)
        self.message = message
        sender.text = message.map { $0.conversation?.senders ?? $0.sender?.displayName ?? "No sender" } ?? "Loading…"
        sender.textColor = message == nil ? .tertiaryLabel : .label
        subject.text = message.map { $0.subject.isEmpty ? "No subject" : $0.subject } ?? " "
        preview.text = message?.preview ?? ""
        date.text = message.map { Self.text(for: $0.receivedAt) } ?? ""
        unread.isHidden = message?.isUnread != true
        flag.isHidden = message?.isFlagged != true
        attachment.isHidden = message?.showsAttachment != true
        let number = message?.conversation?.count ?? 0
        count.isHidden = number == 0
        count.text = number > 999 ? "999+" : String(number)
        tagText.isHidden = style == nil || message == nil
        if let style {
            tagText.text = String(style.name.prefix(40))
            tagText.textColor = style.color.platformColor
            tagText.backgroundColor = style.color.platformColor.withAlphaComponent(0.18)
        }
        describe(number)
    }

    /// Read out as one thing.
    private func describe(_ number: Int) {
        isAccessibilityElement = true
        accessibilityTraits = .button
        var parts: [String] = []
        if !unread.isHidden { parts.append("Unread") }
        if !flag.isHidden { parts.append("Flagged") }
        parts += [sender.text, number > 0 ? "\(number) messages" : nil, subject.text, date.text, preview.text].compactMap { $0 }
        if !attachment.isHidden { parts.append("Has attachment") }
        if !tagText.isHidden, let account = tagText.text { parts.append("Account \(account)") }
        accessibilityLabel = parts.joined(separator: ", ")
    }

    private static func text(for date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .numeric, time: .omitted)
    }
}

// MARK: - Sidebar

/// The accounts with their labels, of which there can be thousands.
struct TouchSidebarTable: UIViewRepresentable {
    let snapshot: SidebarSnapshot
    let selection: MailPlace?
    let onToggle: (AccountID, LabelID?) -> Void
    let onEmpty: (MailPlace) -> UIMenu?
    let session: SessionModel
    let onSelect: (MailPlace) -> Void

    func makeCoordinator() -> Controller { Controller() }
    func makeUIView(context: Context) -> UITableView { context.coordinator.table }
    func updateUIView(_ view: UITableView, context: Context) {
        let controller = context.coordinator
        (controller.onToggle, controller.onEmpty, controller.onSelect, controller.session) = (onToggle, onEmpty, onSelect, session)
        controller.update(snapshot, selection: selection)
    }

    @MainActor
    final class Controller: NSObject, UITableViewDataSource, UITableViewDelegate, UITableViewDropDelegate {
        let table = UITableView(frame: .zero, style: .plain)
        private(set) var snapshot = SidebarSnapshot.empty
        weak var session: SessionModel?
        var onToggle: (AccountID, LabelID?) -> Void = { _, _ in }
        var onEmpty: (MailPlace) -> UIMenu? = { _ in nil }
        var onSelect: (MailPlace) -> Void = { _ in }

        override init() {
            super.init()
            table.register(TouchSidebarCell.self, forCellReuseIdentifier: "Place")
            table.estimatedRowHeight = 0
            table.rowHeight = Self.height(for: table.traitCollection)
            table.separatorStyle = .none
            table.backgroundColor = .clear
            table.dataSource = self
            table.delegate = self
            table.accessibilityLabel = "Accounts and labels"
            table.accessibilityIdentifier = "places"
            table.dropDelegate = self
            table.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (table: UITableView, _) in
                table.rowHeight = Self.height(for: table.traitCollection)
                table.reloadData()
            }
        }

        private static func height(for traits: UITraitCollection) -> CGFloat {
            max(44, UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).lineHeight + 20)
        }

        func update(_ new: SidebarSnapshot, selection: MailPlace?) {
            if new.version != snapshot.version {
                snapshot = new
                table.reloadData()  // Asks only for the rows on screen.
            }
            let row = selection.flatMap(new.index(of:)), current = table.indexPathForSelectedRow
            guard row != current?.row else { return }
            if let current { table.deselectRow(at: current, animated: false) }
            if let row { table.selectRow(at: IndexPath(row: row, section: 0), animated: false, scrollPosition: .none) }
        }

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { snapshot.rows.count }

        func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: "Place", for: path)
            guard let cell = cell as? TouchSidebarCell else { return cell }
            cell.show(snapshot.rows[path.row])
            cell.onToggle = { [weak self, weak cell] in
                if let self, let cell, let row = table.indexPath(for: cell)?.row { toggle(at: row) }
            }
            return cell
        }

        private func toggle(at row: Int) {
            switch snapshot.rows[row] {
            case .account(let account, _): onToggle(account.id, nil)
            case .label(let account, let label, .some): onToggle(account.id, label.id)
            case .label, .allInboxes, .allMail: break
            }
        }

        private func place(at row: Int) -> MailPlace? {
            switch snapshot.rows[row] {
            case .allInboxes: .allInboxes
            case .allMail: .allMail
            case .label(let account, let label, _): .label(account.id, label.id)
            case .account: nil
            }
        }

        /// An account's name shows or hides its labels.
        func tableView(_ tableView: UITableView, willSelectRowAt path: IndexPath) -> IndexPath? {
            if place(at: path.row) != nil { return path }
            toggle(at: path.row)
            return nil
        }

        func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
            if let place = place(at: path.row) { onSelect(place) }
        }

        // MARK: - Dropping messages

        func tableView(_ tableView: UITableView, canHandle session: any UIDropSession) -> Bool { session.localDragSession?.localContext is DraggedMessages }

        private func drop(at path: IndexPath?) -> (MailPlace, SessionModel.Drop)? {
            guard let path, snapshot.rows.indices.contains(path.row), let place = place(at: path.row), let drop = session?.drop(on: place, adding: false) else { return nil }
            return (place, drop)
        }

        func tableView(_ tableView: UITableView, dropSessionDidUpdate session: any UIDropSession, withDestinationIndexPath path: IndexPath?) -> UITableViewDropProposal {
            drop(at: path) == nil ? .init(operation: .forbidden) : .init(operation: .move, intent: .insertIntoDestinationIndexPath)
        }

        func tableView(_ tableView: UITableView, performDropWith coordinator: any UITableViewDropCoordinator) {
            if let (place, drop) = drop(at: coordinator.destinationIndexPath) { session?.accept(drop, on: place) }
        }

        func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt path: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
            guard let menu = place(at: path.row).flatMap(onEmpty) else { return nil }
            return UIContextMenuConfiguration(actionProvider: { _ in menu })
        }
    }
}

final class TouchSidebarCell: UITableViewCell {
    private let icon = UIImageView(), name = UILabel(), unread = UILabel()
    private let chevron = UIButton(type: .system)
    private var indent: NSLayoutConstraint!
    var onToggle: () -> Void = {}

    override init(style: CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        let background = UIView()
        background.backgroundColor = .tintColor.withAlphaComponent(0.15)
        background.layer.cornerRadius = 10
        selectedBackgroundView = background
        unread.font = .preferredFont(forTextStyle: .subheadline)
        unread.textColor = .secondaryLabel
        unread.adjustsFontForContentSizeCategory = true
        name.adjustsFontForContentSizeCategory = true
        name.setContentHuggingPriority(.init(1), for: .horizontal)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        icon.contentMode = .center
        chevron.addAction(UIAction { [weak self] _ in self?.onToggle() }, for: .primaryActionTriggered)
        let stack = UIStackView(arrangedSubviews: [icon, name, unread, chevron])
        stack.spacing = 10
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        indent = stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16)
        NSLayoutConstraint.activate([
            indent, icon.widthAnchor.constraint(equalToConstant: 26),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor), stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 44), chevron.heightAnchor.constraint(equalTo: stack.heightAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ row: SidebarSnapshot.Row) {
        switch row {
        case .allInboxes(let count): show("All Inboxes", symbol: "tray.2", color: .tintColor, unread: count, folded: nil)
        case .allMail: show("All Mail", symbol: "tray.full", color: .tintColor, unread: 0, folded: nil)
        case .account(let account, let isCollapsed):
            show(account.name, symbol: "circle.fill", color: account.color.platformColor, unread: 0, folded: isCollapsed)
            name.font = .preferredFont(forTextStyle: .headline)
            icon.preferredSymbolConfiguration = .init(pointSize: 10)
        case .label(let account, let label, let folding):
            show(label.name, symbol: label.symbol, color: account.color.platformColor, unread: label.unread, depth: label.depth, folded: folding)
        }
    }

    private func show(_ text: String, symbol: String, color: UIColor, unread count: Int, depth: Int = 0, folded: Bool?) {
        name.text = text
        name.font = .preferredFont(forTextStyle: .body)
        icon.image = UIImage(systemName: symbol)
        icon.tintColor = color
        icon.preferredSymbolConfiguration = .init(textStyle: .body)
        unread.text = count > 0 ? count.formatted() : ""
        unread.accessibilityLabel = count > 0 ? "\(count) unread" : nil
        indent.constant = 16 + CGFloat(min(depth, 6)) * 18
        chevron.isHidden = folded == nil
        guard let folded else { return }
        chevron.setImage(UIImage(systemName: folded ? "chevron.right" : "chevron.down", withConfiguration: UIImage.SymbolConfiguration(textStyle: .footnote)), for: .normal)
        chevron.accessibilityLabel = folded ? "Show folders" : "Hide folders"
    }
}

extension MailLabel {
    var symbol: String {
        switch role {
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
    }
}

// MARK: - Labels

/// Puts labels on the open message and takes them off.
struct TouchLabelPicker: View {
    let session: SessionModel
    @Bindable var model: LabelPickerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let choices = model.choices {
                    TouchLabelTable(
                        labels: choices.labels, chosen: session.selectedFlags?.labels ?? [], canToggle: { session.canToggle($0) }, onToggle: { session.toggle($0) })
                        .ignoresSafeArea(.container)
                        .safeAreaInset(edge: .bottom) {
                            if let name = choices.newName {
                                Button("Add “\(name.prefix(60))”", systemImage: "plus") {
                                    session.addNewLabel(name)
                                    dismiss()
                                }
                                .buttonStyle(.bordered).padding()
                            }
                        }
                } else {
                    ProgressView()
                }
            }
            .searchable(text: $model.text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find or add a label")
            .navigationTitle("Labels").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done", systemImage: "checkmark") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct TouchLabelTable: UIViewRepresentable {
    let labels: LabelSnapshot
    let chosen: Set<LabelID>
    let canToggle: (LabelID) -> Bool
    let onToggle: (LabelID) -> Void

    func makeCoordinator() -> Controller { Controller() }
    func makeUIView(context: Context) -> UITableView { context.coordinator.table }
    func updateUIView(_ view: UITableView, context: Context) { context.coordinator.update(self) }

    @MainActor
    final class Controller: NSObject, UITableViewDataSource, UITableViewDelegate {
        let table = UITableView(frame: .zero, style: .plain)
        private var current: TouchLabelTable?

        override init() {
            super.init()
            table.register(UITableViewCell.self, forCellReuseIdentifier: "Label")
            table.estimatedRowHeight = 0
            table.rowHeight = max(44, UIFont.preferredFont(forTextStyle: .body).lineHeight + 20)
            table.dataSource = self
            table.delegate = self
        }

        func update(_ new: TouchLabelTable) {
            let old = current
            current = new
            // Asks only for the rows on screen.
            if old?.labels.version != new.labels.version || old?.chosen != new.chosen { table.reloadData() }
        }

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { current?.labels.labels.count ?? 0 }

        func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: "Label", for: path)
            guard let current else { return cell }
            let label = current.labels.labels[path.row], isEnabled = current.canToggle(label.id)
            var content = cell.defaultContentConfiguration()
            content.text = label.name
            content.textProperties.numberOfLines = 1
            content.textProperties.color = isEnabled ? .label : .tertiaryLabel
            content.image = UIImage(systemName: label.symbol)
            cell.contentConfiguration = content
            cell.accessoryType = current.chosen.contains(label.id) ? .checkmark : .none
            return cell
        }

        func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
            tableView.deselectRow(at: path, animated: true)
            guard let current else { return }
            let label = current.labels.labels[path.row]
            if current.canToggle(label.id) { current.onToggle(label.id) }
        }
    }
}
#endif
