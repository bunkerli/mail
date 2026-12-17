import Foundation

extension ListQuery {
    /// Reads what someone typed into a search field. Every word has to match. Besides plain words it
    /// understands `"exact phrases"`, `from:`, `to:`, `subject:`, `is:unread`, `is:flagged`,
    /// `has:attachment`, and a leading `-` to exclude something.
    ///
    /// Searches one label, or everything except `hidden` labels, such as Trash and Junk.
    /// Returns `nil` if there's nothing to search for.
    public static func search(_ text: String, in label: LabelID?, hiding hidden: [LabelID] = []) -> ListQuery? {
        let terms = words(in: text.prefix(500)).prefix(20).compactMap(term)
        guard !terms.isEmpty else { return nil }
        let place: [Filter] = if let label { [.label(label)] } else if hidden.isEmpty { [] } else { [.none(hidden.map(Filter.label))] }
        return ListQuery(.all(place + terms), groupsConversations: false)
    }

    /// Everything except `hidden` labels.
    public static func everything(hiding hidden: [LabelID], groupsConversations: Bool) -> ListQuery {
        // Servers may not know what to make of an empty condition.
        ListQuery(hidden.isEmpty ? .since(Date(timeIntervalSince1970: 0)) : .none(hidden.map(Filter.label)), groupsConversations: groupsConversations)
    }

    /// Splits at spaces, except between quotation marks. The marks are kept.
    private static func words(in text: Substring) -> [Substring] {
        var isQuoted = false
        return text.split { character in
            if "\"“”".contains(character) { isQuoted.toggle() }
            return character.isWhitespace && !isQuoted
        }
    }

    private static func term(_ word: Substring) -> Filter? {
        if word.count > 1, word.first == "-" { return term(word.dropFirst()).map { .none([$0]) } }
        if let colon = word.firstIndex(of: ":") {
            let value = word[word.index(after: colon)...]
            switch (word[..<colon].lowercased(), value.lowercased()) {
            case ("is", "unread"): return .unread
            case ("is", "read"): return .none([.unread])
            case ("is", "flagged"), ("is", "starred"): return .flagged
            case ("has", "attachment"), ("has", "attachments"): return .hasAttachment
            case ("from", _): return cleaned(value).map(Filter.from)
            case ("to", _): return cleaned(value).map(Filter.to)
            case ("subject", _): return cleaned(value).map(Filter.subject)
            default: break
            }
        }
        return cleaned(word).map(Filter.text)
    }

    /// Servers read quotation marks around the text as a request for that exact phrase.
    private static func cleaned(_ text: Substring) -> String? {
        let plain = text.filter { !"\"“”".contains($0) }.trimmingCharacters(in: .whitespaces)
        guard !plain.isEmpty else { return nil }
        return plain.contains(where: \.isWhitespace) ? "\"\(plain)\"" : plain
    }
}
