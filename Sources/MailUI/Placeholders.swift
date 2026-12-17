import MailEngine
import MailPresentation
import SwiftUI

/// What's known about a message before it's opened comes from its row in the list.
extension MessageModel {
    var shownFrom: String { contents?.from ?? row.fromLine }
    var shownTo: String { contents?.to ?? row.toLine }
    var shownOrigin: AliasOrigin? { contents.map(\.origin) ?? row.origin }
    /// Who encrypted it, and whether it's signed, is known only once it has been opened.
    var shownSecurity: MessageSecurity { contents?.security ?? MessageSecurity(encryption: row.encryption) }
}

enum Waiting {
    /// Most mail is here sooner than this. Placeholders that come and go that quickly would only flicker, so
    /// their place stays empty until then.
    static let moment = Duration.milliseconds(150)
}

/// Comes in softly, and only if what it stands for takes longer than a moment.
private struct Placeholder: ViewModifier {
    @State private var isShown = false

    func body(content: Content) -> some View {
        content.opacity(isShown ? 1 : 0)
            .task {
                try? await Task.sleep(for: Waiting.moment)
                if !Task.isCancelled { withAnimation(.easeIn(duration: 0.2)) { isShown = true } }
            }
    }
}

/// Stands in for a message's text. As tall as `MessageContents` is at first, so that nothing moves.
struct BodyPlaceholder: View {
    /// Why it takes so long, if that's known.
    let explanation: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            line(420)
            line(360)
            line(220)
            if let explanation { Text(explanation).foregroundStyle(.secondary).padding(.top, 7) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine).accessibilityLabel(explanation ?? "Loading message")
        .modifier(Placeholder())
    }

    private func line(_ width: CGFloat) -> some View { RoundedRectangle(cornerRadius: 3).fill(.quaternary).frame(maxWidth: width).frame(height: 10) }
}

struct AttachmentPlaceholder: View {
    var body: some View {
        Button("Attachment", systemImage: "paperclip") {}.buttonStyle(.bordered).disabled(true).redacted(reason: .placeholder).accessibilityHidden(true)
            .modifier(Placeholder())
    }
}

/// A message's text. Until it's here and WebKit has drawn it, a placeholder keeps its place.
struct MessageBody: View {
    let message: MessageModel
    let session: SessionModel
    /// Shows all of it, for the page around it to scroll.
    let isWhole: Bool
    var usualHeight: CGFloat = 4_000
    @State private var hasWaited = false

    /// A slow picture can hold up the drawing, so that isn't waited for forever.
    private var isCovered: Bool { !message.isDrawn && !hasWaited }

    var body: some View {
        ZStack(alignment: .top) {
            if let contents = message.contents {
                // Not `hidden`, which would keep WebKit from drawing it.
                MessageContents(message: message, contents: contents, colors: session.messageColors, isWhole: isWhole, usualHeight: usualHeight).opacity(isCovered ? 0 : 1)
            }
            if isCovered { BodyPlaceholder(explanation: explanation) }
        }
        .frame(maxHeight: isWhole ? nil : .infinity, alignment: .top)
        .task(id: message.contents != nil) {
            guard message.contents != nil else { return }
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { hasWaited = true }
        }
    }

    private var explanation: String? {
        guard message.isHeldUp else { return nil }
        let isConnected = session.account(message.id.account)?.sidebar.status == .live
        return isConnected ? "This is taking longer than usual." : "You're offline. The message appears once you're connected."
    }
}
