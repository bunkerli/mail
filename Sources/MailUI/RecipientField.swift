#if os(macOS)
import AppKit
#endif
import MailEngine
import MailPresentation
import SwiftUI

#if os(macOS)
/// A field for addresses that suggests people. The arrow keys move through them, and Return or Tab takes
/// one. The list itself is drawn by `SuggestionList`, below the field.
struct RecipientField: NSViewRepresentable {
    let model: ComposeModel
    let field: ComposeModel.Recipients
    let name: String
    let text: String
    let startsFocused: Bool
    /// The row in the list that Return takes.
    @Binding var highlighted: Int?

    func makeCoordinator() -> Controller { Controller(self) }

    func makeNSView(context: Context) -> NSTextField {
        let view = NSTextField(string: text)
        view.isBordered = false
        view.drawsBackground = false
        view.focusRingType = .none
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.placeholderString = name
        view.lineBreakMode = .byTruncatingTail
        view.cell?.isScrollable = true
        view.cell?.usesSingleLineMode = true
        view.isAutomaticTextCompletionEnabled = false
        view.contentType = .none
        view.setAccessibilityLabel(name)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.delegate = context.coordinator
        if startsFocused { Task { view.window?.makeFirstResponder(view) } }
        return view
    }

    func updateNSView(_ view: NSTextField, context: Context) {
        context.coordinator.parent = self
        view.isEnabled = context.environment.isEnabled
        let shown = view.currentEditor()?.string ?? view.stringValue
        guard shown != text else { return }
        if let editor = view.currentEditor() {
            editor.string = text
            editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        } else {
            view.stringValue = text
        }
    }

    @MainActor
    final class Controller: NSObject, NSTextFieldDelegate {
        var parent: RecipientField
        init(_ parent: RecipientField) { self.parent = parent }

        private var model: ComposeModel { parent.model }
        private var suggestions: [AddressSuggestion] { model.suggestionField == parent.field ? model.suggestions : [] }

        func controlTextDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextField else { return }
            let editor = view.currentEditor(), text = editor?.string ?? view.stringValue
            switch parent.field {
            case .to: model.to = text
            case .cc: model.cc = text
            case .bcc: model.bcc = text
            }
            parent.highlighted = nil
            // Input methods show unfinished characters, which aren't what the user means yet.
            let isComposing = (editor as? NSTextView)?.hasMarkedText() ?? false
            let isAtEnd = editor.map { $0.selectedRange.location == (text as NSString).length } ?? true
            if isAtEnd, !isComposing { model.suggest(for: text, in: parent.field) } else { model.endSuggestions(leaving: false) }
        }

        func controlTextDidEndEditing(_ notification: Notification) { model.endSuggestions() }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let suggestions = suggestions
            guard !suggestions.isEmpty else { return false }
            let current = SuggestionList.row(parent.highlighted, in: suggestions, text: textView.string)
            switch selector {
            case #selector(NSResponder.moveDown): parent.highlighted = min((current ?? -1) + 1, suggestions.count - 1)
            case #selector(NSResponder.moveUp): parent.highlighted = max((current ?? 0) - 1, 0)
            case #selector(NSResponder.cancelOperation): model.endSuggestions(leaving: false)
            case #selector(NSResponder.insertNewline), #selector(NSResponder.insertTab):
                guard let current else { return false }
                model.choose(suggestions[current])
                parent.highlighted = nil
            default: return false
            }
            return true
        }
    }
}

/// The people to choose from. There are never more than a few.
struct SuggestionList: View {
    let suggestions: [AddressSuggestion]
    let text: String
    let highlighted: Int?
    let onChoose: (AddressSuggestion) -> Void

    /// Without a choice by the user, it's the first one, unless they've typed a whole address already.
    static func row(_ highlighted: Int?, in suggestions: [AddressSuggestion], text: String) -> Int? {
        if let highlighted { return suggestions.indices.contains(highlighted) ? highlighted : nil }
        let typed = text.dropFirst(suggestions.first?.before.count ?? 0)
        return typed.contains("@") && typed.split(separator: "@").last?.contains(".") == true ? nil : 0
    }

    var body: some View {
        let current = Self.row(highlighted, in: suggestions, text: text)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element.person.address.email) { index, suggestion in
                row(suggestion.person, isCurrent: index == current)
                    .contentShape(.rect)
                    .onTapGesture { onChoose(suggestion) }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { onChoose(suggestion) }
            }
        }
        .padding(5)
        .frame(width: 400, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator) }
        .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
        .accessibilityElement(children: .contain).accessibilityLabel("Suggestions")
    }

    private func row(_ person: KnownAddress, isCurrent: Bool) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(person.address.displayName).lineLimit(1)
                if let details = person.details { Text(details).font(.callout).foregroundStyle(isCurrent ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary)).lineLimit(1) }
            }
            Spacer(minLength: 8)
            if person.isAlias {
                Image(nsImage: .incognito).renderingMode(.template).foregroundStyle(isCurrent ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                    .help(person.aliasText).accessibilityLabel(person.aliasText)
            }
        }
        .foregroundStyle(isCurrent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 8).padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isCurrent ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
    }
}
#endif

extension KnownAddress {
    /// The second line, which says where it really goes.
    var details: String? {
        if let service { return "\(realAddress ?? address.email) through \(service.name)" }
        return address.name == nil ? nil : address.email
    }

    var aliasText: String {
        knows.map { "\(address.displayName) knows you as \($0)" } ?? "\(address.displayName) doesn't know your address"
    }
}
