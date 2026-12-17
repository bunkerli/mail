#if os(macOS)
import AppKit
#endif
import MailEngine
import MailPresentation
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
/// A window for writing one message. Closing it saves a draft.
public struct ComposeWindow: View {
    public static let id = "compose"
    let app: AppModel
    let messageID: UUID?
    @Environment(\.dismiss) private var dismiss

    public init(app: AppModel, id: UUID?) { self.app = app; messageID = id }

    public var body: some View {
        if let messageID, let session = app.session, let model = session.composers[messageID] {
            ComposeView(model: model) { session.closed(messageID) }.environment(app)
        } else {
            // Signed out, or sent already.
            Color.clear.onAppear { dismiss() }
        }
    }
}

struct ComposeView: View {
    @Bindable var model: ComposeModel
    let onClose: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showsCopies: Bool
    @State private var isChoosingFiles = false
    @State private var isDiscarding = false
    @State private var startsInCopies = false
    @State private var highlighted: Int?

    init(model: ComposeModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        _showsCopies = State(initialValue: !model.cc.isEmpty || !model.bcc.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            fields.padding(.horizontal, 16).padding(.vertical, 10).disabled(model.isSending)
            Divider()
            ComposeTextView(
                text: model.initialText, startsFocused: !model.to.isEmpty,
                onEdit: { model.textChanged(at: $0, length: $1, to: $2) }, onFiles: { model.attach($0) })
            Divider()
            footer.padding(.horizontal, 16).padding(.vertical, 8)
        }
        .overlayPreferenceValue(FieldPlace.self) { place in
            if let place, let field = model.suggestionField {
                GeometryReader { space in
                    let frame = space[place]
                    SuggestionList(
                        suggestions: model.suggestions, text: field == .to ? model.to : field == .cc ? model.cc : model.bcc, highlighted: highlighted
                    ) { model.choose($0) }
                    .offset(x: min(frame.minX - 8, max(0, space.size.width - 410)), y: frame.maxY + 6)
                }
            }
        }
        .frame(minWidth: 480, minHeight: 360)
        .background(CloseObserver(onClose: onClose))
        .navigationTitle(model.subject.isEmpty ? "New Message" : model.subject)
        .toolbar { toolbar }
        .fileImporter(isPresented: $isChoosingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            if let files = try? result.get() { model.attach(files) }
        }
        .confirmationDialog("Delete this message?", isPresented: $isDiscarding) {
            Button("Delete", role: .destructive) { Task { await model.discard() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("To keep it as a draft, close the window instead.")
        }
        .onChange(of: model.suggestions) { highlighted = nil }
        .onChange(of: model.isFinished) { if model.isFinished { dismiss() } }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button("Delete Message", systemImage: "trash") { isDiscarding = true }.help("Delete this message")
            Button("Attach Files", systemImage: "paperclip") { isChoosingFiles = true }
                .keyboardShortcut("a", modifiers: [.command, .shift]).help("Attach files")
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Send", systemImage: "paperplane.fill") { Task { await model.send() } }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .buttonStyle(.borderedProminent)
                .disabled(model.isSending || model.status.isAddingFiles)
                .help("Send")
        }
    }

    private var fields: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
            row("To") {
                HStack {
                    recipients("To", .to, model.to, startsFocused: model.to.isEmpty)
                    RecipientKeyIcon(keys: model.status.recipientKeys?.to, isEncrypted: model.status.encryption.isEncrypted)
                    if !showsCopies { Button("Cc/Bcc") { startsInCopies = true; showsCopies = true }.buttonStyle(.link) }
                }
            }
            if showsCopies {
                row("Cc") {
                    HStack {
                        recipients("Cc", .cc, model.cc, startsFocused: startsInCopies)
                        RecipientKeyIcon(keys: model.status.recipientKeys?.cc, isEncrypted: model.status.encryption.isEncrypted)
                    }
                }
                row("Bcc") {
                    HStack {
                        recipients("Bcc", .bcc, model.bcc)
                        RecipientKeyIcon(keys: model.status.recipientKeys?.bcc, isEncrypted: model.status.encryption.isEncrypted)
                    }
                }
            }
            if !model.status.relayed.isEmpty {
                row("") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(model.status.relayed, id: \.self) { Text($0).lineLimit(1).truncationMode(.middle) }
                    }
                    .font(.callout).foregroundStyle(.secondary)
                    .help("These addresses go through addy.io, which passes the message on from your alias")
                }
            }
            row("Subject") { TextField("Subject", text: $model.subject) }
            let senders = model.senders
            if senders.count > 1 {
                row("From") {
                    HStack(alignment: .firstTextBaseline) {
                        Picker("From", selection: .init(get: { model.sender }, set: { if let new = $0 { model.send(from: new) } })) {
                            ForEach(senders) { sender in
                                let identity = sender.identity
                                Text(identity.name.isEmpty ? identity.email : "\(identity.name) <\(identity.email)>").tag(Optional(sender))
                            }
                        }
                        .labelsHidden().fixedSize().disabled(model.isMoving || model.status.isAddingFiles)
                        AccountTag(style: model.account.style)
                        if let person = model.senderChosenFor {
                            HStack(spacing: 4) {
                                if person.isAlias { Image(nsImage: .incognito).renderingMode(.template) }
                                Text("The address \(person.address.displayName) knows").lineLimit(1)
                            }
                            .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .textFieldStyle(.plain)
    }

    private func recipients(_ name: String, _ field: ComposeModel.Recipients, _ text: String, startsFocused: Bool = false) -> some View {
        RecipientField(model: model, field: field, name: name, text: text, startsFocused: startsFocused, highlighted: $highlighted)
            .anchorPreference(key: FieldPlace.self, value: .bounds) { model.suggestionField == field ? $0 : nil }
    }

    private func row(_ name: String, @ViewBuilder field: () -> some View) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary).gridColumnAlignment(.trailing).accessibilityHidden(true)
            field()
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.status.attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack { ForEach(model.status.attachments) { AttachmentChip(attachment: $0) { model.remove($0) } } }
                }
                .scrollIndicators(.never)
            }
            HStack(spacing: 12) {
                if let encryption = model.encryptionText {
                    Label {
                        Text(encryption.text)
                    } icon: {
                        Image(systemName: encryption.isEncrypted ? "lock.fill" : "lock.open").foregroundStyle(encryption.isEncrypted ? .green : .secondary)
                    }
                    .help(encryption.details)
                    if model.couldEncryptWithOwnKey { KeySettingsButton(title: "Create a Key…").buttonStyle(.link) }
                }
                if model.status.isAddingFiles {
                    ProgressView().controlSize(.small)
                    Text("Adding files…")
                }
                Spacer()
                if let problem = model.status.problem { Text(problem.text).foregroundStyle(.red).lineLimit(2) }
            }
            .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Where the field with suggestions is.
private struct FieldPlace: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}
#endif

/// Shows that there are keys for the people in one field. It's green only if this message goes out
/// encrypted, so that it can't promise more than what happens.
struct RecipientKeyIcon: View {
    let keys: RecipientKeys.Field?
    let isEncrypted: Bool

    var body: some View {
        if let keys, keys.found > 0 {
            HStack(spacing: 3) {
                if keys.found < keys.total { Text("\(keys.found) of \(keys.total)") }
                Image(systemName: "lock.fill").foregroundStyle(isEncrypted ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
            }
            .font(.callout).foregroundStyle(.secondary)
            .help(keys.text)
            .accessibilityElement(children: .ignore).accessibilityLabel(keys.text)
        }
    }
}

extension RecipientKeys.Field {
    var text: String {
        func list(_ names: [String], _ total: Int) -> String {
            names.joined(separator: ", ") + (total > names.count ? " and \(total - names.count) more" : "")
        }
        let have = "\(list(names, found)) can get encrypted mail."
        return found < total ? have + " There's no key for \(list(missing, total - found))." : have
    }
}

struct AttachmentChip: View {
    let attachment: Draft.Attachment
    let onRemove: (Draft.Attachment) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "paperclip")
            Text(attachment.name).lineLimit(1).frame(maxWidth: 220)
            Text(Int64(attachment.size).formatted(.byteCount(style: .file))).foregroundStyle(.secondary)
            Button("Remove \(attachment.name)", systemImage: "xmark.circle.fill") { onRemove(attachment) }
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(.quaternary, in: .rect(cornerRadius: 6))
    }
}

extension DraftStatus.Problem {
    var text: String {
        switch self {
        case .noRecipients: "Add someone to send this to."
        case .noIdentity: "Bunkerli Mail doesn't know your address yet. Connect once, then send."
        case .tooLarge: "This is more than the server accepts in one message."
        case .invalidRecipients(let entries): "Not an email address: \(entries.map { $0.prefix(60) }.joined(separator: ", "))"
        case .unreadableFile(let name): "Couldn't read \(name)."
        case .cantAttachFolder(let name): "\(name) is a folder. Compress it first, then attach that."
        case .missingFiles: "Some of the original's files couldn't be loaded."
        case .cantEncrypt(let obstacle): "This can't be encrypted. \(obstacle.text)"
        }
    }
}

extension ComposeModel {
    /// Everyone has a key except for the user, who could make one.
    var couldEncryptWithOwnKey: Bool {
        guard status.encryption == .notEncrypted(.noOwnKey), let keys = status.recipientKeys else { return false }
        let fields = [keys.to, keys.cc, keys.bcc]
        return fields.contains { $0.total > 0 } && fields.allSatisfy { $0.found == $0.total }
    }

    /// A plain statement, never a warning. Nothing until there's something to say.
    var encryptionText: (text: String, details: String, isEncrypted: Bool)? {
        switch status.encryption {
        case .undecided: nil
        case .encrypted(let hidesSubject):
            (hidesSubject ? "Encrypted" : "Encrypted, except for the subject", "Only you and the recipients can read this message.", true)
        case .notEncrypted(let obstacle):
            if status.needsEncryption {
                ("Can't be sent yet. It quotes an encrypted message. \(obstacle.text)", "It can only be sent encrypted.", false)
            } else {
                (leavesOutOriginal ? "Not encrypted, so the original isn't quoted" : "Not encrypted", obstacle.text, false)
            }
        }
    }
}

extension EncryptionStatus.Obstacle {
    var text: String {
        switch self {
        case .noOwnKey: "You have no key to read your own copy with. You can make one in Settings."
        case .noKey(let addresses):
            "There's no key for \(addresses.prefix(2).map { String($0.prefix(60)) }.joined(separator: " and "))\(addresses.count > 2 ? " and \(addresses.count - 2) more" : "")."
        case .noCommonKind: "The recipients use different kinds of encryption."
        case .hiddenRecipients: "S/MIME would show everyone who is in Bcc."
        }
    }
}

#if os(macOS)
/// Tells when the window around it closes. SwiftUI's `onDisappear` doesn't promise to.
struct CloseObserver: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) { view.onClose = onClose }

    final class Observer: NSView {
        var onClose: () -> Void = {}

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(close), name: NSWindow.willCloseNotification, object: window)
        }

        @objc private func close() { onClose() }
    }
}

/// The text of the message. It reports each edit by itself, because reading the whole text after
/// every key press would get slower as the text gets longer.
struct ComposeTextView: NSViewRepresentable {
    let text: String
    let startsFocused: Bool
    let onEdit: (_ position: Int, _ length: Int, _ replacement: String) -> Void
    let onFiles: ([URL]) -> Void

    func makeCoordinator() -> Controller { Controller() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = FileTextView.scrollableTextView()
        let view = scroll.documentView as! FileTextView
        view.isRichText = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.isContinuousSpellCheckingEnabled = true
        view.font = .systemFont(ofSize: 14)
        view.textContainerInset = .init(width: 12, height: 12)
        view.setAccessibilityLabel("Message")
        view.textContentStorage?.delegate = context.coordinator.quotes
        view.string = text
        view.setSelectedRange(.init(location: 0, length: 0))
        // Only now, so the first text isn't taken for an edit.
        view.textStorage?.delegate = context.coordinator
        if startsFocused { Task { view.window?.makeFirstResponder(view) } }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.onEdit = onEdit
        (scroll.documentView as? FileTextView)?.onFiles = onFiles
    }

    @MainActor
    final class Controller: NSObject, @MainActor NSTextStorageDelegate {
        let quotes = QuoteColors()
        var onEdit: (Int, Int, String) -> Void = { _, _, _ in }

        func textStorage(
            _ storage: NSTextStorage, didProcessEditing actions: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int
        ) {
            guard actions.contains(.editedCharacters) else { return }
            onEdit(range.location, range.length - delta, storage.mutableString.substring(with: range))
        }
    }
}

/// Files dropped or pasted into the text become attachments, not file names.
final class FileTextView: NSTextView {
    var onFiles: ([URL]) -> Void = { _ in }

    private func files(_ pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let files = files(sender.draggingPasteboard)
        guard !files.isEmpty else { return super.performDragOperation(sender) }
        onFiles(files)
        return true
    }

    override func paste(_ sender: Any?) {
        let files = files(.general)
        if files.isEmpty { pasteAsPlainText(sender) } else { onFiles(files) }
    }
}
#endif
