#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftUI

/// What macOS and iOS do differently.
@MainActor
enum Device {
    #if os(macOS)
    nonisolated static let name = "this Mac"
    static func open(_ url: URL) { NSWorkspace.shared.open(url) }
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    #else
    nonisolated static let name = "this device"
    static func open(_ url: URL) { UIApplication.shared.open(url) }
    static func copy(_ text: String) { UIPasteboard.general.string = text }
    #endif
}

#if os(iOS)
/// Shows a message that's being written.
struct OpenComposer {
    var run: @MainActor (UUID) -> Void = { _ in }
    @MainActor func callAsFunction(_ id: UUID) { run(id) }
}

struct OpenKeySettings {
    var run: @MainActor () -> Void = {}
    @MainActor func callAsFunction() { run() }
}

extension EnvironmentValues {
    @Entry var openComposer = OpenComposer()
    @Entry var openKeySettings = OpenKeySettings()
}
#endif

/// A text field in a form, with its name beside it. iOS shows only what's typed otherwise.
struct FormField: View {
    enum Content { case plain, email, address, password }

    let title: String
    @Binding var text: String
    let prompt: Text?
    let content: Content

    init(_ title: String, text: Binding<String>, prompt: Text? = nil, content: Content = .plain) {
        self.title = title
        _text = text
        self.prompt = prompt
        self.content = content
    }

    var body: some View {
        #if os(macOS)
        field
        #else
        LabeledContent(title) { field.multilineTextAlignment(.trailing) }
        #endif
    }

    @ViewBuilder private var field: some View {
        if content == .password { SecureField(title, text: $text, prompt: prompt) } else { TextField(title, text: $text, prompt: prompt).typing(content) }
    }
}

extension View {
    /// Keeps the keyboard from correcting and capitalizing what isn't a word.
    @ViewBuilder func typing(_ content: FormField.Content) -> some View {
        #if os(macOS)
        self
        #else
        switch content {
        case .plain, .password: self
        case .email: keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
        case .address: keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
        }
        #endif
    }

    @ViewBuilder func looksLikeLink() -> some View {
        #if os(macOS)
        buttonStyle(.link)
        #else
        buttonStyle(.borderless)
        #endif
    }

    /// On iOS, sheets have the size that the system gives them.
    @ViewBuilder func sheetSize(width: CGFloat, height: CGFloat? = nil, maxHeight: CGFloat? = nil) -> some View {
        #if os(macOS)
        frame(width: width, height: height).frame(maxHeight: maxHeight)
        #else
        self
        #endif
    }
}

/// On iOS, a sheet needs a navigation bar for its buttons.
struct InSheet<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        #if os(macOS)
        content
        #else
        NavigationStack { content.navigationBarTitleDisplayMode(.inline) }
        #endif
    }
}
