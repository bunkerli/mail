#if os(macOS)
import AppKit
#endif
import MailEngine
import MailPresentation
import SwiftUI

#if os(macOS)
struct ReaderPane: View {
    let session: SessionModel

    var body: some View {
        if session.isSelecting {
            ProgressView("Selecting…")
        } else if session.selection.keys.count > 1 {
            let count = session.selection.keys.count
            ContentUnavailableView(
                "\(count.formatted()) \(session.showsResults ? "messages" : "conversations") selected", systemImage: "checklist",
                description: count == MessageSelection.limit ? Text("Bunkerli Mail selects up to \(count.formatted()) at a time.") : nil)
        } else {
            ReaderPages(reader: session.reader) { page in
                if page.isAlone, let message = page.only {
                    SingleMessage(message: message, page: page, session: session)
                        .overlay(alignment: .top) { if !page.arrived.isEmpty { ArrivedButton(count: page.arrived.count) { page.showArrived() } } }
                } else {
                    ConversationView(page: page, session: session)
                }
            } empty: {
                ContentUnavailableView("No message selected", systemImage: "envelope")
            }
        }
    }
}

/// A message on its own fills the pane, and scrolls by itself.
private struct SingleMessage: View {
    let message: MessageModel
    let page: ReaderPage
    let session: SessionModel
    @Environment(\.colorScheme) private var scheme
    private var staysWhite: Bool { page.startsOnWhite && !page.isSettled && (scheme == .light || session.messageColors == .original) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                SubjectText(subject: message.contents?.subject ?? message.row.subject)
                MessageHeader(message: message, contents: message.contents, session: session, account: session.account(message.id.account)?.style)
            }
            .textSelection(.enabled)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            MessageBody(message: message, session: session, isWhole: false)
                .background(staysWhite ? Color.white : .clear)
        }
    }
}

/// Those already read are closed, except the newest.
private struct ConversationView: View {
    let page: ReaderPage
    let session: SessionModel

    var body: some View {
        ConversationScroll(page: page, reader: session.reader) {
            HStack(alignment: .firstTextBaseline) {
                SubjectText(subject: page.subject).textSelection(.enabled)
                Spacer()
                if let account = session.account(page.shown.account)?.style { AccountTag(style: account) }
            }
        } row: { message in
            ConversationPart(message: message, session: session)
        }
    }
}

private struct ConversationPart: View {
    let message: MessageModel
    let session: SessionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if message.isOpen {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        MessageHeader(message: message, contents: message.contents, session: session, account: nil, onClose: { message.toggle() })
                        PartMenu(message: message, session: session)
                    }
                }
                .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)
                MessageBody(message: message, session: session, isWhole: true)
            } else {
                Button { message.toggle() } label: { summary }.buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summary: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if message.row.isUnread { Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(.tint).accessibilityLabel("Unread") }
            Text(message.row.sender?.displayName ?? "No sender").fontWeight(message.row.isUnread ? .semibold : .medium).lineLimit(1).layoutPriority(1)
            if message.row.isDraft { Text("Draft").foregroundStyle(.orange) }
            if let origin = message.row.origin { Image(nsImage: .incognito).foregroundStyle(.secondary).help(origin.text) }
            // Who encrypted it is known only once it has been opened.
            let security = message.contents?.security ?? MessageSecurity(encryption: message.row.encryption)
            if let text = security.encryptionText { Image(systemName: "lock.fill").foregroundStyle(security.lockStyle).help(text).accessibilityLabel(text) }
            Text(preview).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 8)
            if message.row.hasAttachment { Image(systemName: "paperclip").foregroundStyle(.secondary).accessibilityLabel("Has attachment") }
            Text(message.row.receivedAt.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary).fixedSize()
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(.rect)
    }

    private var preview: String {
        message.row.preview.isEmpty && message.row.encryption != .none ? "Encrypted message" : message.row.preview
    }
}

/// What can be done with one message, as the toolbar is about the whole conversation.
private struct PartMenu: View {
    let message: MessageModel
    let session: SessionModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if message.row.isDraft {
            ComposeButton(title: "Edit Draft", symbol: "pencil") { await session.editDraft(message) }.labelStyle(.titleOnly).controlSize(.small)
        }
        Menu("Message Actions", systemImage: "ellipsis.circle") {
            if !message.row.isDraft {
                Group {
                    Button("Reply", systemImage: "arrowshape.turn.up.left") { open(.reply) }
                    Button("Reply All", systemImage: "arrowshape.turn.up.left.2") { open(.replyAll) }
                }
                .disabled(message.contents == nil)
                Button("Forward", systemImage: "arrowshape.turn.up.right") { open(.forward) }.disabled(message.contents?.isReadable != true)
                Divider()
            }
            Button("Move Only This Message to Trash", systemImage: "trash") { session.trash(message) }
        }
        .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    }

    private func open(_ kind: Draft.Kind) {
        Task { if let id = await session.compose(kind, to: message) { openWindow(id: ComposeWindow.id, value: id) } }
    }
}

private struct SubjectText: View {
    let subject: String
    var body: some View { Text(subject.isEmpty ? "No subject" : subject).font(.title2.weight(.semibold)).lineLimit(3) }
}

/// Who wrote a message, how it was protected, and what's attached. Until its contents are here, it says what
/// the list knows, and takes up the same space.
private struct MessageHeader: View {
    let message: MessageModel
    let contents: ReadableMessage?
    let session: SessionModel
    let account: AccountStyle?
    var onClose: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Centred, so that icons, the account and the date line up with the text.
            HStack(alignment: .center, spacing: 6) {
                if let onClose {
                    Button(action: onClose) { fromLine.fontWeight(.medium).lineLimit(1) }.buttonStyle(.plain).help("Close this message").layoutPriority(1)
                } else {
                    fromLine.lineLimit(1).layoutPriority(1)
                }
                if let origin = message.shownOrigin { Image(nsImage: .incognito).foregroundStyle(.secondary).help(origin.text) }
                SecurityMarks(security: message.shownSecurity)
                Spacer()
                if let account { AccountTag(style: account) }
                Text(message.row.receivedAt.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary).fixedSize()
            }
            Text("To: \(message.shownTo)").foregroundStyle(.secondary).lineLimit(2)
            if let contents, contents.security.signatureProblem != nil || contents.isTruncated {
                HStack(spacing: 12) {
                    if let problem = contents.security.signatureProblem { Label(problem, systemImage: "exclamationmark.triangle").lineLimit(1).help(problem) }
                    if contents.isTruncated { Label("Only the first part is shown", systemImage: "scissors") }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            if let contents {
                let asksForImages = contents.document.hasRemoteContent && !message.showsRemoteImages
                if !contents.attachments.isEmpty || asksForImages {
                    AttachmentBar(message: message, contents: contents, session: session, asksForImages: asksForImages).id(message.id)
                }
            } else if message.row.hasAttachment {
                AttachmentPlaceholder()
            }
            if session.showsAllHeaders { AllHeaders(message: message) }
        }
    }

    /// "From: Ada <ada@example.com> via alias@example.org", where the alias is the user's address that it came to.
    private var fromLine: Text {
        let from = message.shownFrom, alias = message.shownOrigin?.alias.flatMap { from.localizedCaseInsensitiveContains($0) ? nil : $0 }
        let via = alias.map { Text(" via \($0)").foregroundStyle(.secondary) } ?? Text(verbatim: "")
        return Text("\(Text("From:").foregroundStyle(.secondary)) \(from)\(via)")
    }
}

/// A lock and a checkmark, with the details when the pointer is over them.
private struct SecurityMarks: View {
    let security: MessageSecurity

    var body: some View {
        if let text = security.encryptionText { mark("lock.fill", security.lockStyle, text) }
        switch security.signature {
        case .valid(let signer):
            mark("checkmark.seal.fill", .green, "Signature verified with \(security.signedWith.name). It's from \(signer) and hasn't been changed.")
        case .notChecked: mark("signature", .secondary, "Signed, but the signature couldn't be checked")
        case .unknownSigner: mark("signature", .secondary, "Signed by someone whose key you don't have")
        case .none, .otherSigner, .untrusted, .changed, .notAccepted: EmptyView()
        }
    }

    private func mark(_ symbol: String, _ style: some ShapeStyle, _ text: String) -> some View {
        Image(systemName: symbol).foregroundStyle(style).help(text).accessibilityLabel(text)
    }
}

private struct AttachmentBar: View {
    let message: MessageModel
    let contents: ReadableMessage
    let session: SessionModel
    let asksForImages: Bool

    var body: some View {
        ScrollView(.horizontal) {
            HStack {
                if asksForImages {
                    Button("Load Remote Images", systemImage: "photo") { message.showsRemoteImages = true }
                        .buttonStyle(.bordered)
                        .help("The sender can see when you load them")
                }
                ForEach(contents.attachments, id: \.id) { AttachmentButton(attachment: $0, message: message, session: session) }
                if contents.attachments.count > 1 {
                    let title = contents.hiddenAttachments > 0 ? "Download These" : "Download All"
                    DownloadButton(attachments: contents.attachments, message: message, title: title)
                }
                if contents.hiddenAttachments > 0 { Text("and \(contents.hiddenAttachments) more").foregroundStyle(.secondary) }
            }
        }
        .scrollIndicators(.never)
    }
}
#endif

/// The message itself, or why it can't be shown.
struct MessageContents: View {
    let message: MessageModel
    let contents: ReadableMessage
    let colors: MessageColors
    /// Shows all of it, for the page around it to scroll.
    let isWhole: Bool
    @State private var link: URL?
    @State private var failed = false
    @State private var height: CGFloat = 80
    @State private var showsAll = false

    /// A very tall view takes a lot of memory, so past this the rest is shown on request.
    static let maxHeight: CGFloat = 30_000
    var usualHeight: CGFloat = 4_000

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let problem = contents.security.problem {
                LockedMessage(problem: problem).frame(maxHeight: isWhole ? nil : .infinity).padding(.vertical, isWhole ? 24 : 0)
                    .onAppear { message.isDrawn = true }
            } else if failed {
                ContentUnavailableView(
                    "Can't show this message", systemImage: "exclamationmark.triangle",
                    description: Text("Bunkerli Mail couldn't set up the protection it needs to show it safely."))
                    .frame(maxHeight: .infinity).onAppear { message.isDrawn = true }
            } else if isWhole {
                // Beyond the largest height, the message scrolls by itself.
                page(onHeight: height > Self.maxHeight && showsAll ? nil : { height = $0 })
                    .frame(height: max(24, min(height, showsAll ? Self.maxHeight : usualHeight)))
                if height > usualHeight, !showsAll {
                    Button("Show the Whole Message") { showsAll = true }.looksLikeLink().padding(16)
                }
            } else {
                page(onHeight: nil)
            }
        }
        // The text of a link can claim anything, so show where it really goes.
        .confirmationDialog("Open this link?", isPresented: .init(get: { link != nil }, set: { if !$0 { link = nil } }), presenting: link) { url in
            Button("Open Link") { Device.open(url) }
            Button("Copy Link") { Device.copy(url.absoluteString) }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text(url.absoluteString.prefix(500))
        }
    }

    private func page(onHeight: ((CGFloat) -> Void)?) -> some View {
        MessageBodyView(
            message: contents, allowsRemoteImages: message.showsRemoteImages, colors: colors,
            loadAttachment: { try await message.download($0) }, onLink: { link = $0 }, onFailure: { failed = true }, onHeight: onHeight,
            onDrawn: { if !message.isDrawn { message.isDrawn = true } })
    }
}

/// Every header as it was sent, for View > Show All Headers. They're capped, so this costs little.
struct AllHeaders: View {
    let message: MessageModel

    var body: some View {
        Group {
            switch message.headers {
            case .some(.some(let text)) where !text.isEmpty:
                ScrollView {
                    Text(verbatim: text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                .frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true)
            case .some(nil): Text("Couldn't load the headers").foregroundStyle(.secondary).padding(8)
            default: ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(8)
            }
        }
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
        .task(id: message.id) { await message.loadHeaders() }
    }
}

struct LockedMessage: View {
    let problem: MessageSecurity.Problem

    var body: some View {
        switch problem {
        case .noKey:
            ContentUnavailableView {
                Label("Encrypted message", systemImage: "lock")
            } description: {
                Text("None of your keys open it. If you have the right one, add it in Settings.")
            } actions: {
                KeySettingsButton(title: "Open Settings")
            }
        case .damaged:
            ContentUnavailableView(
                "Can't decrypt this message", systemImage: "lock.trianglebadge.exclamationmark",
                description: Text("It was damaged or changed after it was encrypted, or uses a format Bunkerli Mail doesn't support."))
        case .tooLarge:
            ContentUnavailableView(
                "This message is too large to decrypt", systemImage: "lock",
                description: Text("You can still save the encrypted file above."))
        }
    }
}

extension MessageSecurity.Encryption {
    var name: String { self == .smime ? "S/MIME" : "OpenPGP" }
}

extension MessageSecurity {
    /// For the lock. Doesn't say "by the sender", because the name in `From` may be false.
    var encryptionText: String? {
        guard encryption != .none else { return nil }
        return switch encryptedBy {
        case .sender: "End-to-end encrypted with \(encryption.name)"
        case .server: "Encrypted at rest with \(encryption.name)"
        case nil: "Encrypted with \(encryption.name)"
        }
    }

    /// Green only with evidence that it was encrypted before it was sent.
    var lockStyle: AnyShapeStyle { encryptedBy == .sender ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary) }

    /// What's wrong with the signature, if it doesn't show that the sender wrote this.
    var signatureProblem: String? {
        switch signature {
        case .none, .valid, .notChecked, .unknownSigner: nil
        case .otherSigner(let signer): "Signed by \(signer), not by the sender"
        case .untrusted(let signer): "Signed as \(signer), but not confirmed by a trusted authority"
        case .changed: "Changed after it was signed"
        case .notAccepted: "Signed with a key that's expired, revoked or unsafe"
        }
    }
}

#if os(macOS)
/// Shows the attachment when clicked, and has a menu for everything else. It downloads only then.
private struct AttachmentButton: View {
    let attachment: MessageContent.Attachment
    let message: MessageModel
    let session: SessionModel
    @State private var handler = AttachmentHandler()
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        menu(AttachmentType(attachment).fileName)
    }

    private func menu(_ name: String) -> some View {
        Menu {
            Button("Preview") { preview() }
            if handler.downloaded.isEmpty {
                Button("Download") { handler.download([attachment], of: message) }.disabled(handler.isWorking)
            } else {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(handler.downloaded) }
            }
            Divider()
            AttachmentActions(handler: handler, attachment: attachment, message: message)
        } label: {
            Label {
                Text("\(handler.hasFailed ? "Couldn't open " : "")\(name)  \(Text(Int64(attachment.size).formatted(.byteCount(style: .file))).foregroundStyle(.secondary))")
            } icon: {
                Image(systemName: handler.isWorking ? "arrow.down.circle" : handler.downloaded.isEmpty ? "paperclip" : "checkmark.circle")
            }
        } primaryAction: {
            preview()
        }
        .fixedSize()
        .help("Preview \(name)")
        .task(id: attachment.id) { await handler.findApps(for: attachment) }
    }

    private func preview() {
        session.showPreview(of: attachment, in: message)
        openWindow(id: PreviewWindow.id)
    }
}
#endif
