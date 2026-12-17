import Foundation
import MailEngine
import Observation

/// What a message list view observes. Every member is O(1) on the main actor: the engine does the
/// work, and this only swaps in finished snapshots and passes on what the user does.
@MainActor @Observable
public final class MessageListModel {
    public private(set) var snapshot = MessageListSnapshot.empty
    /// What's shown from each account. There are only ever a few.
    public let queries: [AccountID: ListQuery]

    @ObservationIgnored private let sources: [CombinedList.Source]
    /// Called after each new snapshot.
    @ObservationIgnored var onSnapshot: () -> Void = {}
    @ObservationIgnored private let viewport: AsyncStream<Range<Int>>.Continuation
    @ObservationIgnored private let answer: AsyncStream<Void>
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(_ sources: [CombinedList.Source]) {
        self.sources = sources
        queries = Dictionary(sources.map { ($0.account.id, $0.query) }) { first, _ in first }
        let (answer, answered) = AsyncStream.makeStream(of: Void.self)
        self.answer = answer
        let (ranges, viewport) = AsyncStream.makeStream(of: Range<Int>.self, bufferingPolicy: .bufferingNewest(1))
        self.viewport = viewport
        task = Task { [weak self] in
            let list = CombinedList(sources)
            let snapshots = await list.open()
            let scrolling = Task.detached {
                for await range in ranges { await list.setVisible(range) }
            }
            for await snapshot in snapshots {
                guard let self else { break }
                self.snapshot = snapshot
                self.onSnapshot()
                // Also the first rows, so that a list never starts with placeholders.
                if snapshot.isLoaded && (snapshot.count == 0 || snapshot.row(at: 0) != nil) || snapshot.problem != nil { answered.finish() }
            }
            answered.finish()
            scrolling.cancel()
            await list.close()
        }
    }

    deinit {
        viewport.finish()
        task?.cancel()
    }

    /// Returns once there are rows or an error to show. Only one caller can wait.
    func waitForAnswer() async { for await _ in answer {} }

    func waitForAnswer(atMost limit: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.waitForAnswer() }
            group.addTask { try? await Task.sleep(for: limit) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Loads rows that may be far from the viewport, or `nil` if that doesn't work.
    func rows(in span: RowSpan) async -> [MessageRow]? { await Self.rows(in: span, of: sources) }

    @concurrent
    private static func rows(in span: RowSpan, of sources: [CombinedList.Source]) async -> [MessageRow]? {
        let list = CombinedList(sources), snapshots = await list.open()
        let limit = Task {
            try await Task.sleep(for: .seconds(15))
            await list.close()
        }
        var found: [MessageRow]?, range = span.range
        await list.setVisible(range)
        for await snapshot in snapshots where snapshot.isLoaded || snapshot.problem != nil {
            guard snapshot.isLoaded else { break }
            // Go by the messages at the ends, in case others came or went above them.
            let first = span.first.flatMap(snapshot.index(of:)), last = span.last.flatMap(snapshot.index(of:))
            let count = span.range.count
            let start = first ?? last.map { max(0, $0 - count + 1) } ?? range.lowerBound
            let new = min(start, snapshot.count)..<max(min(start, snapshot.count), min(snapshot.count, (last ?? start + count - 1) + 1, start + MessageSelection.limit))
            if new != range {
                range = new
                if range.isEmpty { break }
                await list.setVisible(range)
            }
            let rows = range.compactMap(snapshot.row(at:))
            let needsEnds = (span.first != nil && first == nil) || (span.last != nil && last == nil)
            if rows.count == range.count {
                // One of them is gone, so there's no telling what was meant.
                if !needsEnds { found = rows }
                break
            }
        }
        limit.cancel()
        await list.close()
        return found
    }

    /// Safe to call on every scroll event. Only the newest range is kept.
    public func visibleRowsChanged(to range: Range<Int>) { viewport.yield(range) }
}

/// Rows next to each other in a list, some of which haven't loaded. The messages at the ends are given if
/// they're known.
public struct RowSpan: Sendable, Equatable {
    public let range: Range<Int>
    public let first: MessageKey?, last: MessageKey?
    public init(_ range: Range<Int>, first: MessageKey?, last: MessageKey?) { self.range = range; self.first = first; self.last = last }
}

/// The selected rows of a list, and what they have in common. There's a limit, so that looking at all of
/// them stays cheap however large the mailbox is.
public struct MessageSelection: Sendable {
    public static let limit = 500
    static let empty = MessageSelection([], [])

    /// What the user chose. A row may stand for more since then, or look different.
    public let keys: [MessageKey]
    public let rows: [MessageRow]
    /// The flags and labels that all of them have.
    public let flags: MessageFlags?

    init(_ keys: [MessageKey], _ rows: [MessageRow]) {
        self.keys = keys
        self.rows = rows
        guard var flags = rows.first?.shownFlags else {
            self.flags = nil
            return
        }
        for row in rows.dropFirst() {
            let other = row.shownFlags
            flags.keywords.formIntersection(other.keywords)
            flags.labels.formIntersection(other.labels)
        }
        self.flags = flags
    }
}

/// One account's labels and connection.
@MainActor @Observable
public final class AccountModel {
    public private(set) var labels = LabelSnapshot.empty
    public private(set) var status = ConnectionStatus.stopped

    @ObservationIgnored var onLabels: () -> Void = {}
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    public init(account: MailAccount) {
        tasks = [
            Task { [weak self] in
                for await labels in await account.labels() {
                    guard let self else { return }
                    self.labels = labels
                    self.onLabels()
                }
            },
            Task { [weak self] in
                for await status in await account.status() {
                    guard let self else { return }
                    self.status = status
                }
            },
        ]
    }

    deinit { tasks.forEach { $0.cancel() } }
}

/// Something in the sidebar whose messages can be shown.
public enum MailPlace: Hashable, Sendable {
    case allInboxes
    /// Of every account, except what's in the trash and junk.
    case allMail
    case label(AccountID, LabelID)
}

/// The sidebar: every account with its labels. It's put together off the main actor, because there
/// can be thousands of labels.
public struct SidebarSnapshot: Sendable {
    public enum Row: Sendable {
        case allInboxes(unread: Int)
        case allMail
        case account(AccountStyle, isCollapsed: Bool)
        /// `folding` is `nil` without labels inside, or else whether they're out of sight.
        case label(AccountStyle, MailLabel, folding: Bool?)
    }

    public static let empty = SidebarSnapshot(rows: [], version: 0, positions: [:])
    public let rows: [Row]
    public let version: UInt64
    private let positions: [MailPlace: Int]

    public func index(of place: MailPlace) -> Int? { positions[place] }

    @concurrent
    static func make(_ accounts: [(style: AccountStyle, labels: LabelSnapshot, settings: SidebarSettings)], version: UInt64) async -> SidebarSnapshot {
        var rows: [Row] = []
        var positions: [MailPlace: Int] = [:]
        if accounts.count > 1 {
            positions[.allInboxes] = 0
            rows.append(.allInboxes(unread: accounts.reduce(0) { $0 + ($1.labels.id(of: .inbox).flatMap($1.labels.label)?.unread ?? 0) }))
        }
        // Gmail has a label of its own for that, so one account doesn't need another.
        if accounts.count > 1 || accounts.contains(where: { $0.labels.id(of: .all) == nil }) {
            positions[.allMail] = rows.count
            rows.append(.allMail)
        }
        for (style, labels, settings) in accounts {
            rows.append(.account(style, isCollapsed: settings.isCollapsed))
            guard !settings.isCollapsed else { continue }
            for (label, folding) in settings.sidebar(labels.labels) {
                positions[.label(style.id, label.id)] = rows.count
                rows.append(.label(style, label, folding: folding))
            }
        }
        return SidebarSnapshot(rows: rows, version: version, positions: positions)
    }
}
