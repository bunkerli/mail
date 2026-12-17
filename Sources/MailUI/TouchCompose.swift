#if os(iOS)
import MailEngine
import MailPresentation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Writing one message. Closing it in any way but deleting saves a draft.
struct TouchCompose: View {
    let app: AppModel
    @Bindable var model: ComposeModel
    @Environment(\.dismiss) private var dismiss
    @State private var showsCopies: Bool
    /// The text has the keyboard, so the fields make room for it.
    @State private var isWriting = false
    @State private var isChoosingFiles = false
    @State private var isChoosingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var isLeaving = false
    @State private var hasEdited = false
    @State private var showsKeys = false
    @FocusState private var focus: Field?

    enum Field: Hashable { case to, cc, bcc, subject }

    init(app: AppModel, model: ComposeModel) {
        self.app = app
        self.model = model
        _showsCopies = State(initialValue: !model.cc.isEmpty || !model.bcc.isEmpty)
        _isWriting = State(initialValue: !model.to.isEmpty)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isWriting { summary } else { fields }
                Divider()
                TouchTextView(
                    text: model.initialText, startsFocused: !model.to.isEmpty, isFocused: $isWriting,
                    onEdit: {
                        hasEdited = true
                        model.textChanged(at: $0, length: $1, to: $2)
                    }, onFiles: attach)
                if hasFooter { footer }
            }
            .disabled(model.isSending)
            .navigationTitle(model.subject.isEmpty ? "New Message" : model.subject).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { if hasEdited { isLeaving = true } else { dismiss() } }
                        .keyboardShortcut(.cancelAction)
                        .confirmationDialog("Keep this message as a draft?", isPresented: $isLeaving) {
                            Button("Save Draft") { dismiss() }
                            Button("Delete", role: .destructive) { Task { await model.discard() } }
                        }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Attach", systemImage: "paperclip") {
                        Button("Photos", systemImage: "photo.on.rectangle") { isChoosingPhotos = true }
                        Button("Files", systemImage: "folder") { isChoosingFiles = true }.keyboardShortcut("a", modifiers: [.command, .shift])
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send", systemImage: "paperplane.fill") { Task { await model.send() } }
                        .keyboardShortcut("d", modifiers: [.command, .shift])
                        .disabled(model.isSending || model.status.isAddingFiles)
                }
            }
        }
        .fileImporter(isPresented: $isChoosingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            guard let files = try? result.get() else { return }
            hasEdited = true
            model.attach(files)
        }
        // It runs outside of Bunkerli Mail, which gets only what the user picks and needs no access to the library.
        .photosPicker(isPresented: $isChoosingPhotos, selection: $photos, matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible)
        .onChange(of: photos) {
            guard !photos.isEmpty else { return }
            let chosen = photos
            photos = []
            Task {
                var copies: [Outbox.FileCopy] = []
                for photo in chosen { if let copy = try? await photo.loadTransferable(type: Outbox.FileCopy.self) { copies.append(copy) } }
                attach(copies)
            }
        }
        .dropDestination(for: Outbox.FileCopy.self) { copies, _ in
            attach(copies)
            return !copies.isEmpty
        }
        .environment(\.openKeySettings, OpenKeySettings { showsKeys = true })
        .sheet(isPresented: $showsKeys) { TouchSettings(app: app, page: .keys) }
        .onAppear { if model.to.isEmpty { focus = .to } }
        .onChange(of: focus) { old, new in
            if new != nil { isWriting = false }
            if [.to, .cc, .bcc].contains(old) { model.endSuggestions() }
        }
        .onChange(of: model.subject) { hasEdited = true }
        .onChange(of: model.isFinished) { if model.isFinished { dismiss() } }
        // A problem is about the fields, so show them.
        .onChange(of: model.status.problem) { if model.status.problem == .noRecipients { (isWriting, focus) = (false, .to) } }
    }

    private func attach(_ copies: [Outbox.FileCopy]) {
        guard !copies.isEmpty else { return }
        hasEdited = true
        model.attach(copies)
    }

    /// One line while the user writes. A tap brings the fields back.
    private var summary: some View {
        Button { (isWriting, focus) = (false, model.to.isEmpty ? .to : .subject) } label: {
            HStack(spacing: 6) {
                Text("To:").foregroundStyle(.secondary)
                Text(model.status.relayed.first ?? (model.to.isEmpty ? "No one yet" : model.to)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                RecipientKeyIcon(keys: model.status.recipientKeys?.to, isEncrypted: model.status.encryption.isEncrypted)
                Image(systemName: "chevron.down").font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 12).contentShape(.rect)
        }
        .buttonStyle(.plain).accessibilityHint("Shows the recipients and the subject")
    }

    private var fields: some View {
        VStack(spacing: 0) {
            recipients("To", .to, .to, $model.to, model.status.recipientKeys?.to) {
                if !showsCopies { Button("Cc/Bcc") { (showsCopies, focus) = (true, .cc) } }
            }
            if showsCopies {
                Divider().padding(.leading, 16)
                recipients("Cc", .cc, .cc, $model.cc, model.status.recipientKeys?.cc) {}
                Divider().padding(.leading, 16)
                recipients("Bcc", .bcc, .bcc, $model.bcc, model.status.recipientKeys?.bcc) {}
            }
            if !model.status.relayed.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.status.relayed, id: \.self) { Text($0).lineLimit(1).truncationMode(.middle) }
                }
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 8)
            }
            Divider().padding(.leading, 16)
            line("Subject") { TextField("Subject", text: $model.subject, prompt: Text(verbatim: "")).accessibilityLabel("Subject").focused($focus, equals: .subject) }
            if model.senders.count > 1 {
                Divider().padding(.leading, 16)
                sender
            }
        }
    }

    private var sender: some View {
        VStack(alignment: .leading, spacing: 0) {
            line("From") {
                Picker("From", selection: .init(get: { model.sender }, set: { if let new = $0 { model.send(from: new) } })) {
                    ForEach(model.senders) { sender in
                        let identity = sender.identity
                        Text(identity.name.isEmpty ? identity.email : "\(identity.name) <\(identity.email)>").tag(Optional(sender))
                    }
                }
                .labelsHidden().disabled(model.isMoving || model.status.isAddingFiles)
                Spacer(minLength: 0)
                if Set(model.senders.map(\.account.id)).count > 1 { AccountTag(style: model.account.style) }
            }
            if let person = model.senderChosenFor {
                HStack(spacing: 4) {
                    if person.isAlias { Image.incognito }
                    Text("The address \(person.address.displayName) knows").lineLimit(1)
                }
                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 8)
            }
        }
    }

    private func line(_ name: String, @ViewBuilder field: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text("\(name):").foregroundStyle(.secondary).accessibilityHidden(true)
            field()
        }
        .padding(.horizontal, 16).frame(minHeight: 44)
    }

    private func recipients(
        _ name: String, _ field: ComposeModel.Recipients, _ place: Field, _ text: Binding<String>, _ keys: RecipientKeys.Field?, @ViewBuilder more: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            line(name) {
                TextField(name, text: text, prompt: Text(verbatim: "")).accessibilityLabel(name).typing(.email).focused($focus, equals: place)
                RecipientKeyIcon(keys: keys, isEncrypted: model.status.encryption.isEncrypted)
                more()
            }
            // There are never more than a few.
            if model.suggestionField == field {
                ForEach(model.suggestions.prefix(5), id: \.person.address.email) { suggestion in
                    Divider().padding(.leading, 16)
                    Button { model.choose(suggestion) } label: { SuggestionRow(person: suggestion.person) }.buttonStyle(.plain)
                }
            }
        }
        .onChange(of: text.wrappedValue) { old, new in
            guard focus == place else { return }  // A suggestion was taken, or a reply filled it in.
            hasEdited = true
            // Only for what's typed at the end.
            if new.hasPrefix(old) || old.hasPrefix(new) { model.suggest(for: new, in: field) } else { model.endSuggestions(leaving: false) }
        }
    }

    private var hasFooter: Bool {
        !model.status.attachments.isEmpty || model.status.problem != nil || model.encryptionText != nil || model.status.isAddingFiles
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.status.attachments.isEmpty {
                ScrollView(.horizontal) { HStack { ForEach(model.status.attachments) { AttachmentChip(attachment: $0) { model.remove($0) } } } }.scrollIndicators(.never)
            }
            if let problem = model.status.problem { Text(problem.text).foregroundStyle(.red) }
            HStack(spacing: 8) {
                if let encryption = model.encryptionText {
                    Image(systemName: encryption.isEncrypted ? "lock.fill" : "lock.open").foregroundStyle(encryption.isEncrypted ? .green : .secondary)
                    Text(encryption.text).accessibilityHint(encryption.details)
                    if model.couldEncryptWithOwnKey { KeySettingsButton(title: "Create a Key…") }
                }
                if model.status.isAddingFiles {
                    ProgressView()
                    Text("Adding files…")
                }
                Spacer(minLength: 0)
            }
        }
        .font(.footnote).foregroundStyle(.secondary)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.bar)
    }
}

private struct SuggestionRow: View {
    let person: KnownAddress

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(person.address.displayName).lineLimit(1)
                if let details = person.details { Text(details).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            if person.isAlias { Image.incognito.foregroundStyle(.secondary).accessibilityLabel(person.aliasText) }
        }
        .padding(.horizontal, 16).padding(.vertical, 8).contentShape(.rect)
    }
}

/// Photos and dropped or pasted files come as files that last only a moment.
extension Outbox.FileCopy: Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { try Outbox.FileCopy(reading: $0.file) }
    }
}

/// Files pasted into the text become attachments.
private final class FileTextView: UITextView {
    var onFiles: ([Outbox.FileCopy]) -> Void = { _ in }

    /// Copied text can come with a picture of itself, so text counts first.
    private var pastesFiles: Bool { !UIPasteboard.general.hasStrings && UIPasteboard.general.contains(pasteboardTypes: [UTType.image.identifier, UTType.data.identifier]) }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(paste(_:)) && isEditable && pastesFiles || super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        guard pastesFiles else { return super.paste(sender) }
        for provider in UIPasteboard.general.itemProviders {
            _ = provider.loadTransferable(type: Outbox.FileCopy.self) { [weak self] result in
                guard case .success(let copy) = result else { return }
                Task { @MainActor in self?.onFiles([copy]) }
            }
        }
    }
}

/// The text of the message. It reports each edit by itself, because reading the whole text after every
/// key press would get slower as the text gets longer.
struct TouchTextView: UIViewRepresentable {
    let text: String
    let startsFocused: Bool
    @Binding var isFocused: Bool
    let onEdit: (_ position: Int, _ length: Int, _ replacement: String) -> Void
    let onFiles: ([Outbox.FileCopy]) -> Void

    func makeCoordinator() -> Controller { Controller() }

    func makeUIView(context: Context) -> UITextView {
        let view = FileTextView()
        view.isFindInteractionEnabled = true
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.allowsEditingTextAttributes = false
        view.textContainerInset = .init(top: 12, left: 11, bottom: 12, right: 11)
        view.keyboardDismissMode = .interactive
        view.accessibilityLabel = "Message"
        view.accessibilityIdentifier = "text"
        (view.textLayoutManager?.textContentManager as? NSTextContentStorage)?.delegate = context.coordinator.quotes
        view.text = text
        view.selectedRange = NSRange(location: 0, length: 0)
        // Only now, so the first text isn't taken for an edit.
        view.textStorage.delegate = context.coordinator
        view.delegate = context.coordinator
        if startsFocused { Task { view.becomeFirstResponder() } }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.onEdit = onEdit
        (view as? FileTextView)?.onFiles = onFiles
        context.coordinator.onFocus = { if isFocused != $0 { isFocused = $0 } }
        view.isEditable = context.environment.isEnabled
    }

    @MainActor
    final class Controller: NSObject, @MainActor NSTextStorageDelegate, UITextViewDelegate {
        let quotes = QuoteColors()
        var onEdit: (Int, Int, String) -> Void = { _, _, _ in }
        var onFocus: (Bool) -> Void = { _ in }

        func textStorage(
            _ storage: NSTextStorage, didProcessEditing actions: NSTextStorage.EditActions, range: NSRange, changeInLength delta: Int
        ) {
            guard actions.contains(.editedCharacters) else { return }
            onEdit(range.location, range.length - delta, storage.mutableString.substring(with: range))
        }

        func textViewDidBeginEditing(_ textView: UITextView) { onFocus(true) }
    }
}
#endif
