#if os(macOS)
import AppKit
#endif
import MailEngine
import MailPresentation
import SwiftUI

/// Starts a message and opens its window.
struct ComposeButton: View {
    let title: String
    let symbol: String
    let start: () async -> UUID?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #else
    @Environment(\.openComposer) private var openComposer
    #endif

    var body: some View {
        Button(title, systemImage: symbol) {
            Task {
                guard let id = await start() else { return }
                #if os(macOS)
                openWindow(id: ComposeWindow.id, value: id)
                #else
                openComposer(id)
                #endif
            }
        }
        .help(title)
    }
}

/// Says what's still on its way, with the details on a click.
struct OutboxButton: View {
    let session: SessionModel
    @State private var isOpen = false
    #if os(iOS)
    @Environment(\.openComposer) private var openComposer
    /// A message to go on writing, once this sheet has made room for it.
    @State private var next: UUID?
    #endif

    var body: some View {
        let button = Button { isOpen.toggle() } label: { Label(title, systemImage: symbol) }.buttonStyle(.plain)
        #if os(macOS)
        button.popover(isPresented: $isOpen) { OutboxList(session: session) }
        #else
        button.sheet(isPresented: $isOpen, onDismiss: {
            if let next { openComposer(next) }
            next = nil
        }) {
            NavigationStack {
                OutboxList(session: session).navigationTitle("Outbox").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done", systemImage: "checkmark") { isOpen = false } }
            }
            .environment(\.openComposer, OpenComposer { (next, isOpen) = ($0, false) })
            .presentationDetents([.medium, .large])
        }
        #endif
    }

    /// The most pressing one of all accounts. Each has put its own in that order.
    private var first: OutgoingItem? {
        let items = session.accounts.compactMap(\.outgoing.items.first)
        return items.first(where: \.needsAttention) ?? items.first { $0.state == .waiting } ?? items.first { !$0.isHeld } ?? items.first
    }

    private var title: String {
        let total = session.accounts.reduce(0) { $0 + $1.outgoing.total }
        if first?.needsAttention == true { return "Some mail needs attention" }
        if first?.state == .waiting { return total == 1 ? "1 message waiting" : "\(total) messages waiting" }
        if first?.isHeld == true { return "Sending in a moment…" }
        return first?.state == .savingDraft ? "Saving draft…" : "Sending…"
    }

    private var symbol: String {
        switch first {
        case .some(let item) where item.needsAttention: "exclamationmark.circle"
        case .some(let item) where item.state == .waiting: "clock"
        default: "paperplane"
        }
    }
}

extension OutgoingItem {
    fileprivate var isHeld: Bool { if case .held = state { true } else { false } }
}

/// Counts down until a sent message really goes out, and takes it back on a click.
struct UndoSendBar: View {
    let session: SessionModel

    var body: some View {
        if let undoable = session.undoable {
            HStack(spacing: 12) {
                // Drawn again every second, and only while there's something to count.
                TimelineView(.periodic(from: undoable.until.addingTimeInterval(-60), by: 1)) { context in
                    let seconds = max(1, Int(undoable.until.timeIntervalSince(context.date).rounded(.up)))
                    Text("Sending in \(min(seconds, 10)) s").monospacedDigit()
                }
                ComposeButton(title: "Undo", symbol: "arrow.uturn.backward") { await session.undoSend() }.labelStyle(.titleOnly)
            }
            .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 8)
            .background(.regularMaterial, in: .capsule)
            .overlay { Capsule().strokeBorder(.separator) }
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(16)
            .accessibilityElement(children: .contain)
        }
    }
}

struct OutboxList: View {
    let session: SessionModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                let busy = session.accounts.filter { $0.outgoing.total > 0 }
                ForEach(busy) { account in
                    if session.accounts.count > 1 { AccountTag(style: account.style) }
                    let outgoing = account.outgoing  // The engine limits how many there are.
                    ForEach(outgoing.items) { OutboxRow(item: $0, session: session, account: account) }
                    if outgoing.total > outgoing.items.count { Text("and \(outgoing.total - outgoing.items.count) more").foregroundStyle(.secondary) }
                }
                if busy.isEmpty { Text("Everything has been sent.").foregroundStyle(.secondary) }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheetSize(width: 340, maxHeight: 400)
    }
}

private struct OutboxRow: View {
    let item: OutgoingItem
    let session: SessionModel
    let account: AccountSession
    @State private var isDeleting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.subject.isEmpty ? "No subject" : item.subject).fontWeight(.semibold).lineLimit(1)
            Text(item.state.text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                switch item.state {
                case .undelivered: Button("Dismiss") { session.dismiss(item, in: account) }
                case .failed:
                    ComposeButton(title: "Edit", symbol: "pencil") { await session.reopen(item, in: account) }.labelStyle(.titleOnly)
                    Button("Try Again") { session.retry(item, in: account) }
                    delete
                case .waiting:
                    ComposeButton(title: "Edit", symbol: "pencil") { await session.reopen(item, in: account) }.labelStyle(.titleOnly)
                    delete
                case .held: ComposeButton(title: "Undo", symbol: "arrow.uturn.backward") { await session.reopen(item, in: account) }.labelStyle(.titleOnly)
                case .sending, .savingDraft: EmptyView()
                }
            }
            .controlSize(.small)
        }
    }

    private var delete: some View {
        Button("Delete", role: .destructive) { isDeleting = true }
            .confirmationDialog("Delete this message?", isPresented: $isDeleting) {
                Button("Delete", role: .destructive) { session.discard(item, in: account) }
                Button("Cancel", role: .cancel) {}
            }
    }
}

extension OutgoingItem.State {
    var text: String {
        switch self {
        case .savingDraft: "Saving to your drafts…"
        case .sending: "Sending…"
        case .held: "Sending in a few seconds"
        case .waiting: "Waiting for a connection. Bunkerli Mail keeps trying."
        case .undelivered(let addresses): "Sent, but not accepted for \(addresses.map { $0.prefix(100) }.joined(separator: ", "))."
        case .failed(let reason, let wasSending): (wasSending ? "Not sent. " : "Draft not saved. ") + Self.explain(reason)
        }
    }

    private static func explain(_ reason: String) -> String {
        switch reason {
        case "tooLarge": "It's larger than the server accepts."
        case "forbiddenFrom", "forbiddenMailFrom": "The server doesn't let you send from this address."
        case "forbiddenToSend": "The server doesn't let you send mail at the moment."
        case "tooManyRecipients": "It has more recipients than the server allows."
        case "invalidRecipients", "noRecipients": "The server didn't accept the recipients."
        case "overQuota": "Your mailbox is full."
        case "noDrafts": "Your mailbox has no place for drafts."
        case "cantEncrypt": "It was going to be encrypted, and that isn't possible any more. Edit it to see why."
        case "missingFile": "One of its files is missing. Edit it to attach the file again."
        default: "The server didn't accept it (\(reason.prefix(60)))."
        }
    }
}

// MARK: - Labels

#if os(macOS)
struct LabelButton: View {
    let session: SessionModel
    @State private var picker: LabelPickerModel?

    var body: some View {
        Button("Labels", systemImage: "tag") { picker = picker == nil ? LabelPickerModel(labels: session.labels) : nil }
            .help("Add or remove labels")
            .disabled(session.selectedFlags == nil)
            .popover(isPresented: .init(get: { picker != nil }, set: { if !$0 { picker = nil } }), arrowEdge: .bottom) {
                if let picker { LabelPicker(session: session, model: picker) { self.picker = nil } }
            }
    }
}

struct LabelPicker: View {
    let session: SessionModel
    @Bindable var model: LabelPickerModel
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            TextField("Find or add a label", text: $model.text).textFieldStyle(.roundedBorder).padding(10)
            if let choices = model.choices {
                LabelChoiceTable(
                    labels: choices.labels, chosen: session.selectedFlags?.labels ?? [], canToggle: { session.canToggle($0) },
                    onToggle: { session.toggle($0) })
                if let name = choices.newName {
                    Divider()
                    Button("Add “\(name.prefix(60))”", systemImage: "plus") { session.addNewLabel(name); onDone() }
                        .buttonStyle(.link).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Spacer()
            }
        }
        .frame(width: 260, height: 320)
    }
}

/// A table, because there can be thousands of labels.
struct LabelChoiceTable: NSViewRepresentable {
    let labels: LabelSnapshot
    let chosen: Set<LabelID>
    let canToggle: (LabelID) -> Bool
    let onToggle: (LabelID) -> Void

    func makeCoordinator() -> Controller { Controller() }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }
    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.update(self) }

    @MainActor
    final class Controller: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let scrollView = NSScrollView()
        private let table = NSTableView()
        private var current: LabelChoiceTable?

        override init() {
            super.init()
            table.addTableColumn(NSTableColumn(identifier: .init("label")))
            table.headerView = nil
            table.rowHeight = 24
            table.selectionHighlightStyle = .none
            table.backgroundColor = .clear
            table.dataSource = self
            table.delegate = self
            table.setAccessibilityLabel("Labels")
            scrollView.documentView = table
            scrollView.drawsBackground = false
            scrollView.hasVerticalScroller = true
        }

        func update(_ new: LabelChoiceTable) {
            let old = current
            current = new
            // Asks only for the rows on screen.
            if old?.labels.version != new.labels.version || old?.chosen != new.chosen { table.reloadData() }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { current?.labels.labels.count ?? 0 }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let current else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("Choice")
            let box = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSButton
                ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggle))
            let label = current.labels.labels[row]
            box.identifier = identifier
            box.title = label.name
            box.lineBreakMode = .byTruncatingTail
            box.state = current.chosen.contains(label.id) ? .on : .off
            box.isEnabled = current.canToggle(label.id)
            return box
        }

        @objc private func toggle(_ box: NSButton) {
            let row = table.row(for: box)
            guard let current, row >= 0, row < current.labels.labels.count else { return }
            current.onToggle(current.labels.labels[row].id)
        }
    }
}
#endif
