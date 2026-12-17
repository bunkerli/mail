import Foundation

/// An opaque marker for a point in the server's change history.
public struct SyncToken: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// Part of a list's order, without the rows themselves.
public struct ListWindow: Sendable {
    public let ids: [MessageID]
    public let total: Int
    /// Changes whenever the order may have changed, making positions from other windows unusable.
    public let version: String
}

public struct Rows: Sendable {
    public let rows: [MessageRow]
    /// The point in history at which these rows were read.
    public let token: SyncToken
    /// Who else belongs to the rows' conversations, for lists that group them.
    var conversations: [ConversationID: [MessageID]] = [:]
}

public struct MessageChanges: Sendable {
    public let updated: [MessageID]
    public let removed: [MessageID]
    /// New messages. Conversations may have grown. One that's also in `removed` has moved to another conversation.
    public let added: [MessageID]
    public let token: SyncToken
    public let hasMore: Bool
}

public struct BackendFeatures: Sendable, Equatable {
    /// A message can have several labels. If not, show folders.
    public let supportsLabels: Bool
    /// The largest message it accepts, in bytes.
    public let maxMessageBytes: Int
}

public enum BackendError: Error, Sendable, Equatable {
    /// The server has forgotten that far back, so cached flags can't be brought up to date.
    case cannotCalculateChanges
    case needsSignIn
    case notFound
    /// The server understood and said no, so trying again won't help. Holds the kind of error.
    case rejected(String)
}

/// What became of a message that was handed over for sending.
public struct Delivery: Sendable, Equatable {
    /// Addresses whose server turned the message away. Servers don't always send a notice for these.
    public let refused: [String]
}

public struct PartialFailure: Error, Sendable, Equatable {
    public let failed: [MessageID: String]
}

/// What the engine needs from a mail server: `JMAPBackend` for JMAP, and `GmailBackend` for Gmail.
/// Every call is limited to the ids or range it's given.
public protocol MailBackend: Sendable {
    func features() async throws -> BackendFeatures
    func labels() async throws -> [MailLabel]
    /// A window and its rows, in one round trip where the protocol allows it.
    func page(of query: ListQuery, offset: Int, limit: Int) async throws -> (ListWindow, Rows)
    func window(of query: ListQuery, offset: Int, limit: Int) async throws -> ListWindow
    func rows(for ids: [MessageID]) async throws -> Rows
    func flags(for ids: [MessageID]) async throws -> [MessageID: MessageFlags]
    /// Who wrote these messages and who got them. Leaves out messages that are gone.
    func correspondence(of ids: [MessageID]) async throws -> [Correspondence]
    /// Where the server's history is now.
    func currentToken() async throws -> SyncToken
    /// The messages of each conversation wherever they are, oldest first. Leaves out those that are gone.
    func conversations(_ ids: [ConversationID]) async throws -> [ConversationID: [MessageID]]
    func changes(since token: SyncToken) async throws -> MessageChanges
    func content(of id: MessageID) async throws -> MessageContent
    func download(_ id: AttachmentID) async throws -> Data
    /// The message's headers as they were sent, one per line, without the body. Encrypted mail
    /// gives only the outer ones. At most `MailLimits.headerBytes` long.
    func headers(of id: MessageID) async throws -> String
    /// Throws `PartialFailure` if the server rejected only some of the messages.
    func apply(_ changes: [MessageChange], to ids: [MessageID]) async throws
    /// Stores a complete message as a draft.
    func saveDraft(_ message: Data) async throws -> MessageID
    /// Looks through the newest drafts for one with this message id.
    func draft(withMessageID id: String) async throws -> MessageID?
    /// Sends a saved draft and moves it to the sent mail. Calling this twice sends it twice.
    func send(_ draft: MessageID, as identity: String) async throws
    /// `nil` if the message was never handed over for sending.
    func delivery(of id: MessageID) async throws -> Delivery?
    /// Deletes messages for good. Throws `PartialFailure` if the server kept some of them.
    func delete(_ ids: [MessageID]) async throws
    func identities() async throws -> [MailIdentity]
    func createLabel(_ name: String) async throws -> LabelID
    /// Returns at once and connects in the background. Yields once when the connection is confirmed,
    /// which can take a while, and then each time something changes. Ends when the connection drops.
    func pushes() -> AsyncThrowingStream<Void, any Error>
}

/// How much of a message's headers is shown. More is almost certainly junk, and showing it would cost
/// time on the main thread.
enum HeaderText {
    static let maxBytes = 64 << 10

    static func make(_ text: String) -> String {
        let text = text.replacing("\r\n", with: "\n").trimmingCharacters(in: .newlines)
        guard text.utf8.count > maxBytes else { return text }
        return String(decoding: text.utf8.prefix(maxBytes), as: UTF8.self) + "\n…"
    }
}
