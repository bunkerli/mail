/// What a user can do to messages, apart from putting labels on them.
public enum MessageAction: Sendable, Hashable, CaseIterable {
    case archive, trash, junk, toggleRead, toggleFlag

    /// The message leaves the list it's in.
    public var removesFromList: Bool { self == .archive || self == .trash || self == .junk }
}

/// Something to do with the selected rows of a list, worked out as label and flag changes. All of them end
/// up the same, so whether it puts something on or takes it off is decided once, for all rows together.
public struct ListEdit: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case action(MessageAction)
        case label(LabelID)
        /// Out of the label that the list shows, and into this one.
        case move(to: LabelID)
    }

    public let kind: Kind
    /// Marks as read, flags, moves to junk or adds the label. Otherwise it does the opposite.
    public let turnsOn: Bool

    public init(_ kind: Kind, turnsOn: Bool) { self.kind = kind; self.turnsOn = turnsOn }

    /// `flags` are those that all the rows have. Takes something off only if every row has it.
    public init(_ kind: Kind, for flags: MessageFlags, labels: LabelSnapshot) {
        let turnsOn = switch kind {
        case .action(.toggleRead): !flags.keywords.contains(Keyword.seen)
        case .action(.toggleFlag): !flags.keywords.contains(Keyword.flagged)
        case .action(.junk): !(labels.id(of: .junk).map(flags.labels.contains) ?? false)
        case .label(let label): !flags.labels.contains(label)
        case .action, .move: true
        }
        self.init(kind, turnsOn: turnsOn)
    }

    /// The changes for a message, or `nil` if there's nothing to do. `source` is the label whose list it's in.
    public func changes(for flags: MessageFlags, labels: LabelSnapshot, from source: LabelID? = nil, supportsLabels: Bool = true) -> [MessageChange]? {
        // In a fixed order, so that messages with the same changes can go together.
        func replaceAll(with label: LabelID) -> [MessageChange] {
            [.addLabel(label)] + flags.labels.subtracting([label]).sorted { $0.rawValue < $1.rawValue }.map { .removeLabel($0) }
        }
        switch kind {
        case .action(.toggleRead): return flags.keywords.contains(Keyword.seen) == turnsOn ? nil : [.markRead(turnsOn)]
        case .action(.toggleFlag): return flags.keywords.contains(Keyword.flagged) == turnsOn ? nil : [.flag(turnsOn)]
        case .action(.archive):
            guard let inbox = labels.id(of: .inbox), flags.labels.contains(inbox) else { return nil }
            if flags.labels.count > 1 { return [.removeLabel(inbox)] }
            // A message must always have at least one label.
            return labels.id(of: .archive).map { [.addLabel($0), .removeLabel(inbox)] }
        case .action(.trash):
            guard let trash = labels.id(of: .trash), flags.labels != [trash] else { return nil }
            return replaceAll(with: trash)
        case .action(.junk):
            guard let junk = labels.id(of: .junk), flags.labels.contains(junk) != turnsOn else { return nil }
            if turnsOn { return replaceAll(with: junk) + Self.junkKeywords(true) }
            return labels.id(of: .inbox).map { [.addLabel($0), .removeLabel(junk)] + Self.junkKeywords(false) }
        case .label(let label):
            guard flags.labels.contains(label) != turnsOn else { return nil }
            if turnsOn { return supportsLabels ? [.addLabel(label)] : replaceAll(with: label) }
            if flags.labels.count > 1 { return [.removeLabel(label)] }
            guard let archive = labels.id(of: .archive), archive != label else { return nil }
            return [.addLabel(archive), .removeLabel(label)]
        case .move(let label):
            if flags.labels.contains(label), source.map({ $0 == label || !flags.labels.contains($0) }) ?? true { return nil }
            let keywords = source != nil && source == labels.id(of: .junk) ? Self.junkKeywords(false) : []
            if !supportsLabels { return replaceAll(with: label) + keywords }
            let isThere = source.map(flags.labels.contains) ?? false
            return [.addLabel(label)] + (isThere ? [.removeLabel(source!)] : []) + keywords
        }
    }

    /// Servers learn from these.
    private static func junkKeywords(_ isJunk: Bool) -> [MessageChange] { [.setKeyword(Keyword.junk, isJunk), .setKeyword(Keyword.notJunk, !isJunk)] }

    /// The changes for every message of a conversation. `newest` is the one that a list shows it by.
    func changes(for messages: [MessageRow], newest: MessageID, in query: ListQuery, labels: LabelSnapshot, supportsLabels: Bool) -> [MessageID: [MessageChange]] {
        var source: LabelID?
        if case .label(let label) = query.filter { source = label }
        // Unsent text doesn't go with the rest, unless it's all there is.
        let sent = messages.filter { !$0.isDraft }, withoutDrafts = sent.isEmpty ? messages : sent
        let chosen: [MessageRow]
        switch kind {
        case .action(.archive): chosen = messages
        case .action(.trash): chosen = withoutDrafts
        case .action(.junk):
            // What the user wrote isn't junk, whoever they answered.
            let own = labels.id(of: .sent)
            chosen = turnsOn ? withoutDrafts.filter { row in !(own.map(row.flags.labels.contains) ?? false) } : messages
        case .action(.toggleRead): chosen = turnsOn ? messages : messages.filter { $0.id == newest }
        case .action(.toggleFlag): chosen = !turnsOn ? messages : messages.contains(where: \.isFlagged) ? [] : messages.filter { $0.id == newest }
        case .label(let label) where !turnsOn: chosen = messages.filter { $0.flags.labels.contains(label) }
        case .label(let label) where messages.contains { $0.flags.labels.contains(label) }: chosen = []
        // Adding to a folder means moving there. What's in other folders, such as Sent, stays.
        case .label, .move: chosen = supportsLabels ? withoutDrafts : withoutDrafts.filter { row in source.map(row.flags.labels.contains) ?? true }
        }
        return chosen.reduce(into: [:]) { $0[$1.id] = changes(for: $1.flags, labels: labels, from: source, supportsLabels: supportsLabels) }
    }
}

/// Labels to choose from, narrowed down by name.
public struct LabelChoices: Sendable {
    public let labels: LabelSnapshot
    /// A name that no label has yet, to offer making one.
    public let newName: String?

    @concurrent
    public static func make(from all: LabelSnapshot, matching text: String, version: UInt64) async -> LabelChoices {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let usable = all.labels.filter { label in
            switch label.role {
            // Mail gets these by being written, sent or thrown away, not by choosing a label.
            case .drafts, .sent, .trash, .junk, .all, .flagged: false
            case .inbox, .archive, .important, nil: true
            }
        }
        let found = name.isEmpty ? usable : usable.filter { $0.name.localizedStandardContains(name) }
        let isTaken = all.labels.contains { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
        return LabelChoices(
            labels: LabelSnapshot(labels: found, version: version), newName: name.isEmpty || isTaken || name.utf8.count > 200 ? nil : name)
    }
}
