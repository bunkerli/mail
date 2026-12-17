import Foundation

/// The server decides which messages belong together, and never moves one to another conversation.
public struct ConversationID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// What a list's row says about a conversation, apart from its newest message.
public struct Conversation: Sendable, Equatable {
    /// How many messages it has. Those in the trash count only in the trash.
    public let count: Int
    /// Who wrote in it, such as "Ada, me, Bob".
    public let senders: String
    public let isUnread: Bool
    public let isFlagged: Bool
    public let hasAttachment: Bool
    public let encryption: MessageSecurity.Encryption
    /// Every label that one of its messages has.
    public let labels: Set<LabelID>
    /// The newest messages, oldest first.
    let members: [MessageID]

    static let shownSenders = 4

    /// `shown` are the newest messages, oldest first, and `unknown` is how many more there are.
    init(shown: [MessageRow], unknown: Int, isUser: (String) -> Bool) {
        count = shown.count + unknown
        isUnread = shown.contains { $0.isUnread }
        isFlagged = shown.contains { $0.isFlagged }
        hasAttachment = shown.contains(where: \.hasAttachment)
        encryption = shown.last { $0.encryption != .none }?.encryption ?? .none
        labels = shown.reduce(into: []) { $0.formUnion($1.flags.labels) }
        members = shown.map(\.id)

        var seen: Set<String> = [], names: [String] = []
        for row in shown {
            guard let sender = row.sender else { continue }
            let isMe = row.from.contains { isUser($0.email) }
            if seen.insert(isMe ? "" : sender.email.lowercased()).inserted { names.append(isMe ? "me" : Self.shortName(sender)) }
        }
        if names.count > Self.shownSenders { names = [names[0], "…"] + names.suffix(2) }
        senders = names.joined(separator: ", ")
    }

    /// The first name, if it looks like one.
    private static func shortName(_ address: MailAddress) -> String {
        guard let name = address.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name != address.email else {
            return String(address.email.prefix { $0 != "@" }.prefix(40))
        }
        return String((name.contains(",") ? name : String(name.prefix { !$0.isWhitespace })).prefix(40))
    }
}

/// The messages of one conversation, for the reading pane.
public struct ConversationSnapshot: Sendable {
    static let empty = ConversationSnapshot(messages: [], earlier: 0, isComplete: false, problem: nil)
    /// Oldest first.
    public let messages: [MessageRow]
    /// How many older ones there are.
    public let earlier: Int
    /// `false` while only those already at hand are here.
    public let isComplete: Bool
    public let problem: MailProblem?
}
