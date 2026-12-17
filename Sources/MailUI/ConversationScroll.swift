import MailPresentation
import SwiftUI

/// The messages of a conversation, newest first. It opens at the top. When more arrive there, what the user
/// is reading stays where it is, and a button leads to the new ones.
struct ConversationScroll<Header: View, Row: View>: View {
    let page: ReaderPage
    let reader: ReaderModel
    @ViewBuilder let header: Header
    @ViewBuilder let row: (MessageModel) -> Row

    @State private var position = ScrollPosition(edge: .top)
    /// How far down it is. The body doesn't read this, so scrolling doesn't draw anything again.
    @State private var offset: CGFloat = 0
    @State private var isAtTop = true

    var body: some View {
        // What's below a text that isn't here yet will move. In the first moment it isn't shown, so that a
        // conversation that's quickly there doesn't jump.
        let moving = page.isSettled ? [] : Set(page.messages.drop(while: \.isReady).dropFirst().map(\.id))
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header.padding(16)
                // The engine limits how many there are.
                ForEach(page.messages) { message in
                    VStack(alignment: .leading, spacing: 0) {
                        Divider()
                        row(message)
                    }
                    .opacity(moving.contains(message.id) ? 0 : 1)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("conversation")).minY } action: { old, new in
                        if page.held == message.id { hold(movedBy: new - old) }
                    }
                }
                Group {
                    if page.messages.count > 1 || page.earlier > 0 || page.awaited > 0 { Divider() }
                    if page.awaited > 0 {
                        Text(page.awaited == 1 ? "Loading 1 more message…" : "Loading \(page.awaited.formatted()) more messages…").foregroundStyle(.secondary).padding(16)
                    }
                    if page.earlier > 0 {
                        Button("Show Earlier Messages (\(page.earlier.formatted()) more)") { reader.showEarlier() }.looksLikeLink().padding(16)
                    }
                }
                .opacity(page.isSettled ? 1 : 0)
            }
            .coordinateSpace(.named("conversation"))
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, new in
            offset = new
            if isAtTop != (new < 1) { isAtTop = new < 1 }
        }
        .onChange(of: isAtTop) { if isAtTop { page.showArrived() } }
        .onAppear { page.showArrived() }
        .overlay(alignment: .top) {
            if !page.arrived.isEmpty, !isAtTop {
                ArrivedButton(count: page.arrived.count) { withAnimation { position.scrollTo(edge: .top) } }
            }
        }
    }

    private func hold(movedBy distance: CGFloat) {
        page.held = nil
        // At the top, the user's own answer may simply appear.
        guard distance > 0, !isAtTop || !page.arrived.isEmpty else { return }
        position.scrollTo(y: offset + distance)
        Task {
            // If everything fits, there was nothing to scroll and the new ones are in view.
            try? await Task.sleep(for: .milliseconds(100))
            if isAtTop { page.showArrived() }
        }
    }
}

/// Floats above what the user is reading when new mail came in.
struct ArrivedButton: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(count == 1 ? "1 new message" : "\(count.formatted()) new messages", systemImage: "arrow.up", action: action)
            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
            .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
            .padding(.top, 12)
    }
}

extension ReaderPage {
    var subject: String {
        // An encrypted message may have its real subject inside.
        if let hidden = messages.last(where: { $0.row.encryption != .none && $0.contents != nil })?.contents { return hidden.subject }
        return messages.last?.row.subject ?? ""
    }
}
