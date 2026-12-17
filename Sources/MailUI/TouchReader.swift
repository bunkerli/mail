#if os(iOS)
import MailEngine
import MailPresentation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// The open message, with the rest of its conversation.
struct TouchReader: View {
    @Bindable var session: SessionModel
    let isCompact: Bool
    /// Goes back to the list, where there's room for only one of them.
    let onLeave: () -> Void
    @State private var picker: LabelPickerModel?
    @Environment(AppModel.self) private var app: AppModel?

    var body: some View {
        content
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { if session.selectedMessage != nil { toolbar } }
            .sheet(isPresented: .init(get: { picker != nil }, set: { if !$0 { picker = nil } })) {
                if let picker { TouchLabelPicker(session: session, model: picker) }
            }
    }

    @ViewBuilder private var content: some View {
        if session.isChoosing {
            let count = session.selection.keys.count
            ContentUnavailableView(
                session.isSelecting ? "Selecting…" : count == 1 ? "1 selected" : "\(count.formatted()) selected", systemImage: "checklist",
                description: count == MessageSelection.limit ? Text("Bunkerli Mail selects up to \(count.formatted()) at a time.") : nil)
        } else {
            ReaderPages(reader: session.reader, keepsLast: isCompact && session.selectedMessage == nil) { page in
                TouchConversation(page: page, session: session)
            } empty: {
                if !isCompact { ContentUnavailableView("No message selected", systemImage: "envelope") }
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        let place = isCompact ? ToolbarItemPlacement.bottomBar : .topBarTrailing
        ToolbarItemGroup(placement: place) {
            ForEach([MessageAction.archive, .trash], id: \.self) { button($0) }
            Button("Labels", systemImage: "tag") { picker = LabelPickerModel(labels: session.labels) }.disabled(session.selectedFlags == nil)
        }
        ToolbarSpacer(isCompact ? .flexible : .fixed, placement: place)
        ToolbarItem(placement: place) {
            if session.canEditDraft {
                ComposeButton(title: "Edit Draft", symbol: "pencil") { await session.editDraft() }
            } else {
                Menu("Answer", systemImage: "arrowshape.turn.up.left") {
                    ComposeButton(title: "Reply", symbol: "arrowshape.turn.up.left") { await session.compose(.reply) }
                    ComposeButton(title: "Reply All", symbol: "arrowshape.turn.up.left.2") { await session.compose(.replyAll) }
                    ComposeButton(title: "Forward", symbol: "arrowshape.turn.up.right") { await session.compose(.forward) }.disabled(!session.canForward)
                }
                .disabled(!session.canReply)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu("More", systemImage: "ellipsis") {
                ForEach([MessageAction.toggleRead, .toggleFlag, .junk], id: \.self) { button($0) }
                Divider()
                Toggle("Show All Headers", isOn: $session.showsAllHeaders)
                if let app { MessageColorsPicker(colors: Bindable(app).messageColors) }
            }
        }
    }

    private func button(_ action: MessageAction) -> some View {
        Button(action.title(for: session), systemImage: action.symbol(for: session)) {
            // Unread again only lasts if the message isn't open any more.
            let leaves = action.removesFromList || (action == .toggleRead && session.edit(selected: action)?.turnsOn == false)
            guard isCompact, leaves else { return session.perform(action) }
            // Go back first. Otherwise the next message would open, and count as read.
            let rows = session.selection.rows
            session.select(message: nil)
            onLeave()
            session.perform(action, on: rows)
        }
        .disabled(!session.canPerform(action))
    }
}

/// Those already read are closed, except the newest.
private struct TouchConversation: View {
    let page: ReaderPage
    let session: SessionModel

    var body: some View {
        let isAlone = page.messages.count == 1 && page.earlier == 0
        ConversationScroll(page: page, reader: session.reader) {
            VStack(alignment: .leading, spacing: 6) {
                Text(page.subject.isEmpty ? "No subject" : page.subject).font(.title2.weight(.semibold)).textSelection(.enabled)
                if session.accounts.count > 1, let account = session.account(page.shown.account)?.style { AccountTag(style: account) }
            }
        } row: { message in
            // New mail must not make a long message shorter while it's being read.
            TouchMessage(message: message, session: session, isAlone: isAlone, usualHeight: page.isAlone ? MessageContents.maxHeight : 4_000)
        }
    }
}

private struct TouchMessage: View {
    let message: MessageModel
    let session: SessionModel
    let isAlone: Bool
    let usualHeight: CGFloat

    var body: some View {
        if message.isOpen {
            VStack(alignment: .leading, spacing: 0) {
                TouchMessageHeader(message: message, contents: message.contents, session: session, isAlone: isAlone).padding(.horizontal, 16).padding(.vertical, 12)
                MessageBody(message: message, session: session, isWhole: true, usualHeight: usualHeight)
            }
        } else {
            Button { message.toggle() } label: { summary }.buttonStyle(.plain)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if message.row.isUnread { Image(systemName: "circle.fill").font(.system(size: 9)).foregroundStyle(.tint).accessibilityLabel("Unread") }
                Text(message.row.sender?.displayName ?? "No sender").font(.headline).lineLimit(1)
                if message.row.isDraft { Text("Draft").foregroundStyle(.orange) }
                if message.row.origin != nil { Image.incognito.foregroundStyle(.secondary) }
                Spacer(minLength: 8)
                if message.row.hasAttachment { Image(systemName: "paperclip").foregroundStyle(.secondary).accessibilityLabel("Has attachment") }
                Text(message.row.receivedAt.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary).fixedSize()
            }
            Text(preview).foregroundStyle(.secondary).lineLimit(1)
        }
        .font(.subheadline)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .contentShape(.rect)
    }

    private var preview: String {
        message.row.preview.isEmpty && message.row.encryption != .none ? "Encrypted message" : message.row.preview
    }
}

/// Who wrote a message, how it was protected, and what's attached. Until its contents are here, it says what
/// the list knows, and takes up the same space.
private struct TouchMessageHeader: View {
    let message: MessageModel
    let contents: ReadableMessage?
    let session: SessionModel
    let isAlone: Bool
    /// Long addresses are cut off until the user taps them.
    @State private var showsAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    fromLine.lineLimit(showsAll ? nil : 2)
                    Text("To: \(message.shownTo)").foregroundStyle(.secondary).lineLimit(showsAll ? nil : 1)
                    HStack(spacing: 6) {
                        Text(message.row.receivedAt.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                        if let origin = message.shownOrigin { TouchMark(text: origin.text) { Image.incognito.foregroundStyle(.secondary) } }
                        marks
                    }
                }
                .contentShape(.rect)
                .onTapGesture { showsAll.toggle() }
                Spacer(minLength: 0)
                if !isAlone { menu }
            }
            if let contents { details(contents) } else if message.row.hasAttachment { AttachmentPlaceholder() }
            if session.showsAllHeaders { AllHeaders(message: message) }
        }
        .font(.subheadline)
    }

    @ViewBuilder private func details(_ contents: ReadableMessage) -> some View {
        if let problem = contents.security.signatureProblem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary) }
        if contents.isTruncated { Label("Only the first part is shown", systemImage: "scissors").foregroundStyle(.secondary) }
        let asksForImages = contents.document.hasRemoteContent && !message.showsRemoteImages
        if !contents.attachments.isEmpty || asksForImages {
            ScrollView(.horizontal) {
                HStack {
                    if asksForImages { Button("Load Remote Images", systemImage: "photo") { message.showsRemoteImages = true }.buttonStyle(.bordered) }
                    ForEach(contents.attachments, id: \.id) { TouchAttachment(attachment: $0, message: message, session: session) }
                    if contents.attachments.count > 1 { SaveAllButton(attachments: contents.attachments, isAll: contents.hiddenAttachments == 0, message: message) }
                    if contents.hiddenAttachments > 0 { Text("and \(contents.hiddenAttachments) more").foregroundStyle(.secondary) }
                }
            }
            .scrollIndicators(.never).scrollClipDisabled()
        }
    }

    /// "From: Ada <ada@example.com> via alias@example.org", where the alias is the user's address that it came to.
    private var fromLine: Text {
        let from = message.shownFrom, alias = message.shownOrigin?.alias.flatMap { from.localizedCaseInsensitiveContains($0) ? nil : $0 }
        let via = alias.map { Text(" via \($0)").foregroundStyle(.secondary) } ?? Text(verbatim: "")
        return Text("\(Text("From:").foregroundStyle(.secondary)) \(from)\(via)")
    }

    @ViewBuilder private var marks: some View {
        let security = message.shownSecurity
        if let text = security.encryptionText { TouchMark(text: text) { Image(systemName: "lock.fill").foregroundStyle(security.lockStyle) } }
        switch security.signature {
        case .valid(let signer):
            TouchMark(text: "Signature verified with \(security.signedWith.name). It's from \(signer) and hasn't been changed.") {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
            }
        case .notChecked: TouchMark(text: "Signed, but the signature couldn't be checked") { Image(systemName: "signature").foregroundStyle(.secondary) }
        case .unknownSigner: TouchMark(text: "Signed by someone whose key you don't have") { Image(systemName: "signature").foregroundStyle(.secondary) }
        case .none, .otherSigner, .untrusted, .changed, .notAccepted: EmptyView()
        }
    }

    /// For this message only, as the toolbar is about the whole conversation.
    private var menu: some View {
        Menu("Message Actions", systemImage: "ellipsis.circle") {
            if message.row.isDraft {
                ComposeButton(title: "Edit Draft", symbol: "pencil") { await session.editDraft(message) }
            } else {
                ForEach(Draft.Kind.answers, id: \.1) { kind, title, symbol in
                    ComposeButton(title: title, symbol: symbol) { await session.compose(kind, to: message) }.disabled(contents == nil || kind == .forward && contents?.isReadable != true)
                }
            }
            Divider()
            Button("Close This Message", systemImage: "chevron.up") { message.toggle() }
            Button("Move Only This Message to Trash", systemImage: "trash", role: .destructive) { session.trash(message) }
        }
        .labelStyle(.iconOnly).font(.title3)
    }
}

/// An icon that explains itself when tapped, as there's no pointer to hover with.
private struct TouchMark<Icon: View>: View {
    let text: String
    @ViewBuilder let icon: Icon
    @State private var isOpen = false

    var body: some View {
        Button { isOpen = true } label: { icon.padding(4).contentShape(.rect) }
            .buttonStyle(.plain).padding(-4)
            .accessibilityLabel(text)
            .popover(isPresented: $isOpen) {
                Text(text).font(.subheadline).padding().frame(idealWidth: 260, maxWidth: 300).fixedSize(horizontal: false, vertical: true)
                    .presentationCompactAdaptation(.popover)
            }
    }
}

// MARK: - Attachments

/// Shows the attachment when tapped, and offers more when held. It downloads only then.
private struct TouchAttachment: View {
    let attachment: MessageContent.Attachment
    let message: MessageModel
    let session: SessionModel
    @State private var handler = TouchAttachmentHandler()

    var body: some View {
        Menu {
            Button("Preview", systemImage: "eye") { preview() }
            AttachmentActions(handler: handler, attachment: attachment, message: message)
        } label: {
            Label {
                Text("\(handler.hasFailed ? "Couldn't open " : "")\(AttachmentType(attachment).fileName)  \(Text(Int64(attachment.size).formatted(.byteCount(style: .file))).foregroundStyle(.secondary))")
            } icon: {
                Image(systemName: handler.isWorking ? "arrow.down.circle" : "paperclip")
            }
        } primaryAction: {
            preview()
        }
        .buttonStyle(.bordered).fixedSize()
        .modifier(HandoverSheet(handler: handler))
    }

    private func preview() { session.showPreview(of: attachment, in: message) }
}

private struct SaveAllButton: View {
    let attachments: [MessageContent.Attachment]
    let isAll: Bool
    let message: MessageModel
    @State private var handler = TouchAttachmentHandler()

    var body: some View {
        Button(handler.hasFailed ? "Couldn't Save" : isAll ? "Save All" : "Save These", systemImage: handler.isWorking ? "arrow.down.circle" : "square.and.arrow.down") {
            handler.save(attachments, of: message)
        }
        .buttonStyle(.bordered).disabled(handler.isWorking)
        .modifier(HandoverSheet(handler: handler))
    }
}

private struct AttachmentActions: View {
    let handler: TouchAttachmentHandler
    let attachment: MessageContent.Attachment
    let message: MessageModel

    var body: some View {
        Button("Save to Files…", systemImage: "folder") { handler.save([attachment], of: message) }.disabled(handler.isWorking)
        // Programs and the like can only be saved.
        if AttachmentType(attachment).canOpen {
            Button("Open in Another App…", systemImage: "square.and.arrow.up") { handler.share(attachment, of: message) }.disabled(handler.isWorking)
        }
    }
}

/// Loads attachments, and passes them on as files that are deleted right after.
@MainActor @Observable
final class TouchAttachmentHandler {
    struct Handover: Identifiable {
        let id = UUID()
        let files: [URL]
        let isSaving: Bool
    }

    private(set) var isWorking = false
    private(set) var hasFailed = false
    var handover: Handover?
    private var written: [URL] = []

    func save(_ attachments: [MessageContent.Attachment], of message: MessageModel) {
        work(isSaving: true) {
            for attachment in attachments {
                let data = try await message.download(attachment)
                self.written.append(try await AttachmentFiles.shared.write(data, named: AttachmentType(attachment).fileName))
            }
        }
    }

    func share(_ attachment: MessageContent.Attachment, of message: MessageModel) {
        work(isSaving: false) {
            guard let file = try await message.file(for: attachment) else { throw CocoaError(.fileReadUnsupportedScheme) }
            self.written.append(file)
        }
    }

    private func work(isSaving: Bool, _ load: @escaping () async throws -> Void) {
        guard !isWorking else { return }
        (isWorking, hasFailed) = (true, false)
        Task {
            do {
                try await load()
                handover = Handover(files: written, isSaving: isSaving)
            } catch {
                hasFailed = true
                cleanUp()
            }
            isWorking = false
        }
    }

    func cleanUp() {
        let files = written
        written = []
        Task { for file in files { await AttachmentFiles.shared.remove(file) } }
    }
}

private struct HandoverSheet: ViewModifier {
    @Bindable var handler: TouchAttachmentHandler

    func body(content: Content) -> some View {
        content.sheet(item: $handler.handover, onDismiss: { handler.cleanUp() }) { handover in
            Group {
                if handover.isSaving { SavePicker(files: handover.files) { handler.handover = nil } } else {
                    ShareSheet(files: handover.files) { handler.handover = nil }.presentationDetents([.medium, .large])
                }
            }
            .ignoresSafeArea()
        }
    }
}

/// Asks where to save copies.
private struct SavePicker: UIViewControllerRepresentable {
    let files: [URL]
    let onDone: () -> Void

    func makeCoordinator() -> Delegate { Delegate(onDone: onDone) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: files, asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Delegate: NSObject, UIDocumentPickerDelegate {
        let onDone: () -> Void
        init(onDone: @escaping () -> Void) { self.onDone = onDone }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onDone() }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onDone() }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let files: [URL]
    let onDone: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: files, applicationActivities: nil)
        controller.completionWithItemsHandler = { activity, isCompleted, _, _ in if isCompleted || activity == nil { onDone() } }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct TouchPreview: View {
    let model: PreviewModel
    @State private var handler = TouchAttachmentHandler()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(AttachmentType(model.attachment).fileName).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done", systemImage: "xmark") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) {
                        Menu("Save or Open", systemImage: handler.hasFailed ? "exclamationmark.arrow.circlepath" : "square.and.arrow.up") {
                            AttachmentActions(handler: handler, attachment: model.attachment, message: model.message)
                        }
                    }
                    if model.attachments.count > 1 {
                        ToolbarItemGroup(placement: .bottomBar) {
                            Button("Previous", systemImage: "chevron.left") { model.move(by: -1) }.keyboardShortcut(.leftArrow, modifiers: .command).disabled(model.index == 0)
                            Spacer()
                            Button("Next", systemImage: "chevron.right") { model.move(by: 1) }.keyboardShortcut(.rightArrow, modifiers: .command).disabled(model.index == model.attachments.count - 1)
                        }
                    }
                }
                .modifier(HandoverSheet(handler: handler))
        }
    }

    @ViewBuilder private var content: some View {
        switch model.content {
        case .loading: ProgressView()
        case .failed:
            ContentUnavailableView("Can't load this attachment", systemImage: "wifi.slash", description: Text("Check your connection, then open it again."))
        case .file(let file): QuickLookPage(file: file).id(file)
        case .page(let page, let data):
            MessageBodyView(message: page, allowsRemoteImages: false, loadAttachment: { _ in data }, onLink: { _ in }, onFailure: {})
                .id(page.id)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if page.isTruncated {
                        Text("Only the beginning is shown. Save the file to see all of it.")
                            .font(.footnote).foregroundStyle(.secondary).padding(8).frame(maxWidth: .infinity).background(.bar)
                    }
                }
        case .pdf(let data): TouchPDFPage(data: data).id(model.attachment.id)
        case .unavailable(let isSecret):
            ContentUnavailableView(
                "No preview", systemImage: "doc",
                description: Text(isSecret
                    ? "This file was encrypted, and previewing this kind would store it unencrypted on this device. You can still save it."
                    : "Bunkerli Mail can't preview this kind of file. You can save it instead."))
        case .tooLarge:
            ContentUnavailableView("Too large to preview", systemImage: "doc", description: Text("You can save it instead."))
        }
    }
}

private struct QuickLookPage: UIViewControllerRepresentable {
    let file: URL

    func makeCoordinator() -> Source { Source(file: file) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Source: NSObject, QLPreviewControllerDataSource {
        let file: URL
        init(file: URL) { self.file = file }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { file as NSURL }
    }
}

private struct TouchPDFPage: UIViewRepresentable {
    let data: Data
    func makeCoordinator() -> MessageBodyController { MessageBodyController() }
    func makeUIView(context: Context) -> UIView { context.coordinator.webView }
    func updateUIView(_ view: UIView, context: Context) { context.coordinator.show(pdf: data) }
}
#endif
