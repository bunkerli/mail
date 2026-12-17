import MailPresentation
import SwiftUI

/// The reading pane's contents. A page is on screen as soon as there is one, and fills itself in.
struct ReaderPages<Page: View, Empty: View>: View {
    let reader: ReaderModel
    /// Leaves the last page up after it was closed, because it's still sliding off the screen.
    var keepsLast = false
    @ViewBuilder let content: (ReaderPage) -> Page
    @ViewBuilder let empty: Empty
    @State private var last: ReaderPage?

    var body: some View {
        ZStack {
            if let page = reader.page ?? (keepsLast ? last : nil) {
                content(page)
                    .onChange(of: page.isReady, initial: true) { if page.isReady { page.settle() } }
                    .task {
                        try? await Task.sleep(for: Waiting.moment)
                        if !Task.isCancelled { page.settle() }
                    }
                    .id(page.id)
            } else {
                empty
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: reader.page?.id, initial: true) { if reader.page != nil || !keepsLast { last = reader.page } }
        .onAppear { MessageBodyController.prepare() }
        .onDisappear { if reader.page == nil { last = nil } }
    }
}
