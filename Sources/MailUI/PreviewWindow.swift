#if os(macOS)
import AppKit
import MailEngine
import MailPresentation
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

/// Shows an attachment, with a menu to open it in another app.
public struct PreviewWindow: View {
    public static let id = "preview"
    let app: AppModel
    @Environment(\.dismiss) private var dismiss

    public init(app: AppModel) { self.app = app }

    public var body: some View {
        if let session = app.session, let preview = session.preview {
            PreviewView(model: preview)
                .background(CloseObserver { session.closePreview() })
                .onExitCommand { dismiss() }
        } else {
            Color.clear.onAppear { dismiss() }
        }
    }
}

struct PreviewView: View {
    let model: PreviewModel
    @State private var handler = AttachmentHandler()

    var body: some View {
        content
            .frame(minWidth: 420, maxWidth: .infinity, minHeight: 320, maxHeight: .infinity)
            .navigationTitle(AttachmentType(model.attachment).fileName)
            .navigationSubtitle(Int64(model.attachment.size).formatted(.byteCount(style: .file)))
            .toolbar {
                if model.attachments.count > 1 {
                    ToolbarItemGroup(placement: .navigation) {
                        Button("Previous", systemImage: "chevron.left") { model.move(by: -1) }
                            .keyboardShortcut(.leftArrow, modifiers: .command).disabled(model.index == 0)
                        Button("Next", systemImage: "chevron.right") { model.move(by: 1) }
                            .keyboardShortcut(.rightArrow, modifiers: .command).disabled(model.index == model.attachments.count - 1)
                    }
                }
                ToolbarItem(placement: .primaryAction) { openMenu }
                ToolbarItem(placement: .primaryAction) {
                    DownloadButton(attachments: [model.attachment], message: model.message, title: "Download")
                        .id(model.index)
                        .keyboardShortcut("s")
                }
            }
            .task(id: model.attachment.id) { await handler.findApps(for: model.attachment) }
    }

    /// A click opens the usual app, and the arrow shows the others.
    @ViewBuilder private var openMenu: some View {
        if let usual = handler.apps.first {
            Menu("Open in \(usual.name)") {
                AttachmentActions(handler: handler, attachment: model.attachment, message: model.message, showsSave: false)
            } primaryAction: {
                handler.open(model.attachment, of: model.message, with: usual.url)
            }
            .menuIndicator(.visible).fixedSize()
            .help(handler.hasFailed ? "That didn't work. Try again, or save it instead." : "Open in \(usual.name), or choose another app")
        } else if AttachmentType(model.attachment).canOpen {
            Button("Open With…") { handler.chooseApp(for: model.attachment, of: model.message) }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.content {
        case .loading: ProgressView()
        case .failed:
            ContentUnavailableView("Can't load this attachment", systemImage: "wifi.slash", description: Text("Check your connection, then open it again."))
        case .file(let file): QuickLookView(file: file)
        case .page(let page, let data):
            MessageBodyView(
                message: page, allowsRemoteImages: false, loadAttachment: { _ in data }, onLink: { _ in }, onFailure: {})
                .id(page.id)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if page.isTruncated {
                        Text("Only the beginning is shown. Open or save the file to see all of it.")
                            .font(.callout).foregroundStyle(.secondary).padding(8).frame(maxWidth: .infinity).background(.bar)
                    }
                }
        case .pdf(let data): PDFPage(data: data).id(model.attachment.id)
        case .unavailable(let isSecret):
            ContentUnavailableView(
                "No preview", systemImage: "doc",
                description: Text(isSecret
                    ? "This file was encrypted, and previewing this kind would store it unencrypted on this Mac. You can still save it or open it in an app."
                    : "Bunkerli Mail can't preview this kind of file. You can save it instead."))
        case .tooLarge:
            ContentUnavailableView("Too large to preview", systemImage: "doc", description: Text("You can save it instead."))
        }
    }
}

private struct QuickLookView: NSViewRepresentable {
    let file: URL

    func makeNSView(context: Context) -> NSView {
        guard let view = QLPreviewView(frame: .zero, style: .normal) else { return NSView() }
        view.shouldCloseWithWindow = false
        view.autostarts = false
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? QLPreviewView, view.previewItem?.previewItemURL != file else { return }
        view.previewItem = file as NSURL
    }
    static func dismantleNSView(_ view: NSView, coordinator: ()) { (view as? QLPreviewView)?.close() }
}

private struct PDFPage: NSViewRepresentable {
    let data: Data
    func makeCoordinator() -> MessageBodyController { MessageBodyController() }
    func makeNSView(context: Context) -> NSView { context.coordinator.webView }
    func updateNSView(_ view: NSView, context: Context) { context.coordinator.show(pdf: data) }
}

// MARK: - Opening and saving

struct OpeningApp: Sendable, Identifiable {
    let url: URL
    let name: String
    let icon: NSImage
    var id: URL { url }

    private static let maxApps = 20

    /// The usual app comes first. Asking the system can take a moment, so this doesn't run on the main actor.
    @concurrent
    static func find(for type: UTType) async -> [OpeningApp] {
        let workspace = NSWorkspace.shared
        let usual = workspace.urlForApplication(toOpen: type), own = Bundle.main.bundleURL
        var seen: Set<String> = [], apps: [OpeningApp] = []
        for url in (usual.map { [$0] } ?? []) + workspace.urlsForApplications(toOpen: type) where url != own && apps.count < maxApps {
            let name = FileManager.default.displayName(atPath: url.path).replacing(/\.app$/, with: "")
            // Several copies of the same app are of no use here.
            guard seen.insert(name).inserted else { continue }
            let icon = workspace.icon(forFile: url.path)
            icon.size = NSSize(width: 16, height: 16)
            apps.append(OpeningApp(url: url, name: name, icon: icon))
        }
        return apps
    }
}

@MainActor @Observable
final class AttachmentHandler {
    private(set) var apps: [OpeningApp] = []
    private(set) var isWorking = false
    private(set) var hasFailed = false
    /// Where the files went.
    private(set) var downloaded: [URL] = []

    func download(_ attachments: [MessageContent.Attachment], of message: MessageModel, to folder: URL? = Downloads.folder) {
        work { [self] in
            for attachment in attachments.dropFirst(downloaded.count) { downloaded.append(try await message.save(attachment, in: folder)) }
        }
    }

    func findApps(for attachment: MessageContent.Attachment) async {
        let type = AttachmentType(attachment)
        guard type.canOpen, let type = type.type else { return apps = [] }
        let found = await OpeningApp.find(for: type)
        if !Task.isCancelled { apps = found }
    }

    func open(_ attachment: MessageContent.Attachment, of message: MessageModel, with app: URL) {
        work {
            guard let file = try await message.file(for: attachment) else { throw CocoaError(.fileReadUnsupportedScheme) }
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: app, configuration: .init())
        }
    }

    func chooseApp(for attachment: MessageContent.Attachment, of message: MessageModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first
        panel.prompt = "Open"
        panel.message = "Choose an app to open “\(AttachmentType(attachment).fileName)”."
        Task { if await panel.begin() == .OK, let app = panel.url { open(attachment, of: message, with: app) } }
    }

    func save(_ attachment: MessageContent.Attachment, of message: MessageModel) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = AttachmentType(attachment).fileName
        Task {
            guard await panel.begin() == .OK, let url = panel.url else { return }
            work { try await Self.write(try await message.download(attachment), to: url) }
        }
    }

    private func work(_ body: @escaping () async throws -> Void) {
        guard !isWorking else { return }
        (isWorking, hasFailed) = (true, false)
        Task {
            do { try await body() } catch { hasFailed = true }
            isWorking = false
        }
    }

    @concurrent
    private static func write(_ data: Data, to url: URL) async throws {
        try data.write(to: url, options: .atomic)
        try AttachmentFiles.markAsDownloaded(url)
    }
}

/// Saves attachments among the downloads. Afterwards it shows them in Finder.
struct DownloadButton: View {
    let attachments: [MessageContent.Attachment]
    let message: MessageModel
    let title: String
    @State private var handler = AttachmentHandler()

    var body: some View {
        if handler.isWorking {
            ProgressView().controlSize(.small).frame(width: 16)
        } else if !handler.downloaded.isEmpty {
            Button("Show in Finder", systemImage: "checkmark.circle.fill") { NSWorkspace.shared.activateFileViewerSelecting(handler.downloaded) }
                .help("Downloaded. Click to show in Finder.")
        } else {
            Button(title, systemImage: handler.hasFailed ? "exclamationmark.arrow.circlepath" : "arrow.down.circle") { handler.download(attachments, of: message) }
                .help(handler.hasFailed ? "That didn't work. Click to try again." : title)
        }
    }
}

/// The apps that open an attachment, and saving it.
struct AttachmentActions: View {
    let handler: AttachmentHandler
    let attachment: MessageContent.Attachment
    let message: MessageModel
    var showsSave = true

    var body: some View {
        if AttachmentType(attachment).canOpen {
            Section("Open In") {
                ForEach(handler.apps) { app in
                    Button { handler.open(attachment, of: message, with: app.url) } label: {
                        Label { Text(app.name) } icon: { Image(nsImage: app.icon) }
                    }
                }
                Button("Other…") { handler.chooseApp(for: attachment, of: message) }
            }
        }
        if showsSave { Button("Save As…") { handler.save(attachment, of: message) } }
    }
}
#endif
