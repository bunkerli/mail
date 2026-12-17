/// A finished, immutable view of a message list. The UI reads only `count` and `row(at:)`, both O(1).
///
/// It holds rows only near the viewport. Everything else is a placeholder, however large the
/// mailbox is, so copying or releasing one costs the same for any mailbox. Like `LabelSnapshot`,
/// it's deliberately not `Equatable`.
public struct MessageListSnapshot: Sendable {
    public static let pageSize = 50
    public static let empty = MessageListSnapshot(count: 0, pages: [:], positions: [:], isLoaded: false, problem: nil)

    struct Page: Sendable {
        let version: UInt64
        /// `nil` where a row moved up to fill a gap and its replacement hasn't loaded yet.
        let rows: [MessageRow?]
    }

    public let count: Int
    let pages: [Int: Page]
    /// Also has the other messages of a row's conversation.
    let positions: [MessageKey: Int]
    /// `false` until the first response, to tell "loading" apart from "no messages".
    public let isLoaded: Bool
    public let problem: MailProblem?

    /// `nil` means the row hasn't loaded yet, so draw a placeholder.
    public func row(at index: Int) -> MessageRow? {
        guard index >= 0, let page = pages[index / Self.pageSize] else { return nil }
        let offset = index % Self.pageSize
        return offset < page.rows.count ? page.rows[offset] : nil
    }

    /// Changes whenever the rows around `index` do. Comparing it for the rows on screen shows what
    /// to redraw, without comparing lists.
    public func version(at index: Int) -> UInt64? { pages[index / Self.pageSize]?.version }

    /// Where a message is now, so the selection and scroll position can follow it when rows move.
    /// `nil` if it's gone or far from the viewport.
    public func index(of key: MessageKey) -> Int? { positions[key] }

    var loadedRowCount: Int { pages.values.reduce(0) { $0 + $1.rows.count { $0 != nil } } }
}

/// All labels in display order.
///
/// Deliberately not `Equatable`: `@Observable` may compare equatable values when they're assigned,
/// which for an array is O(n) work on the main actor.
public struct LabelSnapshot: Sendable {
    public static let empty = LabelSnapshot(labels: [], version: 0)
    public let labels: [MailLabel]
    /// Changes with every new set of labels, so views can tell in O(1) whether to redraw.
    public let version: UInt64
    private let positions: [LabelID: Int]
    private let roles: [MailLabel.Role: LabelID]

    init(labels: [MailLabel], version: UInt64) {
        self.labels = labels
        self.version = version
        positions = Dictionary(labels.enumerated().map { ($1.id, $0) }) { first, _ in first }
        roles = Dictionary(labels.compactMap { label in label.role.map { ($0, label.id) } }) { first, _ in first }
    }

    public func index(of id: LabelID) -> Int? { positions[id] }
    public func label(_ id: LabelID) -> MailLabel? { positions[id].map { labels[$0] } }
    public func id(of role: MailLabel.Role) -> LabelID? { roles[role] }
}

public enum MailProblem: Sendable, Equatable {
    case offline
    case needsSignIn
}

public enum ConnectionStatus: Sendable, Equatable {
    case stopped, connecting, live, offline, needsSignIn
}

/// Sends the latest value to any number of subscribers. A slow subscriber skips to the newest
/// value and never builds up a queue. Must be owned by an actor.
struct LatestValue<Value: Sendable> {
    private(set) var value: Value
    private var subscribers: [Int: AsyncStream<Value>.Continuation] = [:]
    private var nextID = 0

    init(_ value: Value) { self.value = value }

    mutating func send(_ newValue: Value) {
        value = newValue
        for (id, subscriber) in subscribers {
            if case .terminated = subscriber.yield(newValue) { subscribers[id] = nil }
        }
    }

    mutating func subscribe() -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream.makeStream(of: Value.self, bufferingPolicy: .bufferingNewest(1))
        continuation.yield(value)
        subscribers[nextID] = continuation
        nextID += 1
        return stream
    }

    func finish() { subscribers.values.forEach { $0.finish() } }
}
