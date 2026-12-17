import Foundation

/// Shows the lists of several accounts as one, newest first.
///
/// Like a single list, it holds only what's near the viewport, however much mail there is. Where a
/// position falls in each account's list is worked out from a place nearby, or after a long jump by
/// asking the servers how much mail is newer than some moment.
public actor CombinedList {
    public struct Source: Sendable {
        public let account: MailAccount
        public let query: ListQuery
        public init(account: MailAccount, query: ListQuery) { self.account = account; self.query = query }
    }

    private struct Feed {
        let source: Source
        var id: MailAccount.ListID?
        var snapshot = MessageListSnapshot.empty
        var wanted: Range<Int>?
        var requests: AsyncStream<Range<Int>>.Continuation?
        var tasks: [Task<Void, Never>] = []
    }

    /// How many messages of each list come before one position in the combined one.
    private typealias Split = [Int]

    private static let pageSize = MessageListSnapshot.pageSize
    /// Further than this, asking the servers is quicker than loading everything on the way.
    private static let longestWalk = 6 * pageSize
    private static let guesses = 8, maxRounds = 40

    private var feeds: [Feed]
    private var output = LatestValue(MessageListSnapshot.empty)
    private var visible = 0..<pageSize
    private var anchor: Split
    private var jump: (target: Int, task: Task<Void, Never>)?
    /// Jumps in a row that ended in the wrong place, because the servers' answers didn't match their lists.
    private var missed = 0
    private var nextVersion: UInt64 = 0
    private var isClosed = false

    public init(_ sources: [Source]) {
        feeds = sources.map { Feed(source: $0) }
        anchor = sources.map { _ in 0 }
    }

    /// Call this once. A single list is passed through as it is.
    public func open() async -> AsyncStream<MessageListSnapshot> {
        if feeds.count == 1 {
            let list = await feeds[0].source.account.openList(feeds[0].source.query)
            feeds[0].id = list.id
            return list.snapshots
        }
        let stream = output.subscribe()
        for index in feeds.indices {
            let source = feeds[index].source
            let list = await source.account.openList(source.query)
            guard !isClosed else {
                await source.account.closeList(list.id)
                continue
            }
            let (ranges, requests) = AsyncStream.makeStream(of: Range<Int>.self, bufferingPolicy: .bufferingNewest(1))
            feeds[index].id = list.id
            feeds[index].requests = requests
            feeds[index].tasks = [
                Task { for await range in ranges { await source.account.setVisible(range, in: list.id) } },
                Task { [weak self] in for await snapshot in list.snapshots { await self?.received(snapshot, index) } },
            ]
        }
        return stream
    }

    public func setVisible(_ range: Range<Int>) async {
        guard !range.isEmpty else { return }
        if feeds.count == 1 {
            if let id = feeds[0].id { await feeds[0].source.account.setVisible(range, in: id) }
            return
        }
        visible = range
        missed = 0
        render()
    }

    public func close() async {
        isClosed = true
        jump?.task.cancel()
        output.finish()
        for feed in feeds {
            feed.tasks.forEach { $0.cancel() }
            if let id = feed.id { await feed.source.account.closeList(id) }
        }
    }

    private func received(_ snapshot: MessageListSnapshot, _ index: Int) {
        let old = feeds[index].snapshot, position = anchor[index]
        feeds[index].snapshot = snapshot
        // Stay at the same message when others come or go above it.
        if let next = old.row(at: position), let moved = snapshot.index(of: next.key) {
            anchor[index] = moved
        } else if let last = old.row(at: position - 1), let moved = snapshot.index(of: last.key) {
            anchor[index] = moved + 1
        } else {
            anchor[index] = min(position, snapshot.count)
        }
        render()
    }

    // MARK: - Merging

    private var total: Int { feeds.reduce(0) { $0 + $1.snapshot.count } }

    /// Whether `a` comes before `b`. Mail from the same second is sorted by account.
    private static func isBefore(_ a: (row: MessageRow, feed: Int), _ b: (row: MessageRow, feed: Int)) -> Bool {
        a.row.receivedAt != b.row.receivedAt ? a.row.receivedAt > b.row.receivedAt : a.feed < b.feed
    }

    private enum Step { case row(MessageRow, feed: Int), end, missing }

    private func next(after split: Split) -> Step {
        var best: (row: MessageRow, feed: Int)?
        for index in feeds.indices where split[index] < feeds[index].snapshot.count {
            guard let row = feeds[index].snapshot.row(at: split[index]) else { return .missing }
            if best.map({ Self.isBefore((row, index), $0) }) ?? true { best = (row, index) }
        }
        return best.map { .row($0.row, feed: $0.feed) } ?? .end
    }

    private func last(before split: Split) -> Step {
        var best: (row: MessageRow, feed: Int)?
        for index in feeds.indices where split[index] > 0 {
            guard let row = feeds[index].snapshot.row(at: split[index] - 1) else { return .missing }
            if best.map({ Self.isBefore($0, (row, index)) }) ?? true { best = (row, index) }
        }
        return best.map { .row($0.row, feed: $0.feed) } ?? .end
    }

    private enum Settling { case done, missing, tooFar }

    /// Corrects a split that's slightly off, keeping its position. Everything before it has to be
    /// newer than everything after it.
    private func settle(_ split: inout Split) -> Settling {
        for _ in 0...Self.longestWalk {
            switch (last(before: split), next(after: split)) {
            case (.missing, _), (_, .missing): return .missing
            case (.row(let last, let from), .row(let next, let to)) where Self.isBefore((next, to), (last, from)):
                split[from] -= 1
                split[to] += 1
            default: return .done
            }
        }
        return .tooFar
    }

    private func render() {
        guard !isClosed, feeds.count > 1 else { return }
        let total = total, size = Self.pageSize
        let lastPage = max(0, (total - 1) / size)
        let pages = min(lastPage, max(0, visible.lowerBound / size - 1))...min(lastPage, (visible.upperBound - 1) / size + 1)
        let range = pages.lowerBound * size..<max(pages.lowerBound * size, min(total, (pages.upperBound + 1) * size))

        for index in feeds.indices { anchor[index] = min(anchor[index], feeds[index].snapshot.count) }
        if range.lowerBound <= Self.longestWalk, anchor.reduce(0, +) > range.upperBound + Self.longestWalk || range.lowerBound == 0 {
            anchor = feeds.map { _ in 0 }
        }
        let start = anchor.reduce(0, +)
        if start > range.upperBound + Self.longestWalk || start < range.lowerBound - Self.longestWalk {
            startJump(to: visible.lowerBound)
            return emit([:], total)
        }
        if let jump, abs(jump.target - start) > Self.longestWalk {
            jump.task.cancel()
            self.jump = nil
        }
        switch settle(&anchor) {
        case .done: missed = 0
        case .missing:
            request(anchor, anchor)
            return emit([:], total)
        case .tooFar:
            missed += 1
            if missed <= 3 { startJump(to: visible.lowerBound) }
            return emit([:], total)
        }

        var rows: [Int: MessageRow] = [:]
        var first = anchor, position = start, near = anchor
        func note(_ split: Split, _ position: Int) {
            if abs(position - visible.lowerBound) < abs(near.reduce(0, +) - visible.lowerBound) { near = split }
        }
        while position > range.lowerBound, case .row(let row, let feed) = last(before: first) {
            first[feed] -= 1
            position -= 1
            if position < range.upperBound { rows[position] = row }
            if position == visible.lowerBound { note(first, position) }
        }
        if position > range.lowerBound { note(first, position) }
        var end = anchor
        position = start
        while position < range.upperBound, case .row(let row, let feed) = next(after: end) {
            if position >= range.lowerBound { rows[position] = row }
            end[feed] += 1
            position += 1
            if position == visible.lowerBound { note(end, position) }
        }
        if position < range.upperBound { note(end, position) }
        anchor = near
        request(first, end)
        emit(rows, total)
    }

    /// Asks each account for its part, and one more on either side to compare with.
    private func request(_ first: Split, _ end: Split) {
        for index in feeds.indices {
            let wanted = max(0, first[index] - 1)..<(end[index] + 1)
            guard feeds[index].wanted != wanted else { continue }
            feeds[index].wanted = wanted
            feeds[index].requests?.yield(wanted)
        }
    }

    private func emit(_ rows: [Int: MessageRow], _ total: Int) {
        let size = Self.pageSize, old = output.value
        var pages: [Int: MessageListSnapshot.Page] = [:]
        for number in Set(rows.keys.map { $0 / size }) {
            let new = (number * size..<min(total, (number + 1) * size)).map { rows[$0] }
            if let page = old.pages[number], page.rows == new {
                pages[number] = page
            } else {
                nextVersion += 1
                pages[number] = MessageListSnapshot.Page(version: nextVersion, rows: new)
            }
        }
        let snapshots = feeds.map(\.snapshot)
        let isAnswered = snapshots.allSatisfy { $0.isLoaded || $0.problem != nil }
        let isLoaded = snapshots.contains(where: \.isLoaded) && (total > 0 || isAnswered)
        output.send(
            MessageListSnapshot(
                count: total, pages: pages, positions: Dictionary(rows.flatMap { index, row in row.keys.map { ($0, index) } }) { first, _ in first }, isLoaded: isLoaded,
                problem: isLoaded || !isAnswered ? nil : snapshots.lazy.compactMap(\.problem).first))
    }

    // MARK: - Jumping

    private func startJump(to target: Int) {
        if let jump {
            guard abs(jump.target - target) > Self.longestWalk / 2 else { return }
            jump.task.cancel()
        }
        let sources = feeds.map(\.source), counts = feeds.map(\.snapshot.count)
        let task = Task { [weak self] in
            let split = try? await Self.split(at: target, in: sources, counts)
            guard !Task.isCancelled else { return }
            await self?.landed(split, target)
        }
        jump = (target, task)
    }

    /// Without an answer, the next scroll or change tries again.
    private func landed(_ split: Split?, _ target: Int) {
        guard jump?.target == target else { return }
        jump = nil
        guard let split else { return }
        anchor = split
        render()
    }

    /// Narrows down the moment at which `target` messages are newer, with one question to every
    /// account per round.
    private static func split(at target: Int, in sources: [Source], _ counts: [Int]) async throws -> Split {
        func ask<T: Sendable>(_ question: @escaping @Sendable (Int) async throws -> T) async throws -> [T] {
            try await withThrowingTaskGroup(of: (Int, T).self) { group in
                for index in sources.indices { group.addTask { (index, try await question(index)) } }
                var answers: [Int: T] = [:]
                for try await (index, answer) in group { answers[index] = answer }
                return sources.indices.map { answers[$0]! }
            }
        }
        // Whole seconds, because that's what servers sort and filter by.
        let dates = try await ask { index -> [Date] in
            guard counts[index] > 0 else { return [] }
            async let first = sources[index].account.date(at: 0, of: sources[index].query)
            async let last = sources[index].account.date(at: counts[index] - 1, of: sources[index].query)
            return [try await first, try await last].compactMap { $0 }
        }.flatMap { $0 }.map { $0.timeIntervalSince1970.rounded(.down) }
        guard var newer = dates.max().map({ $0 + 1 }), var older = dates.min() else { return counts.map { _ in 0 } }
        // Always: `before` messages or fewer are at least as new as `newer`, and `target` or more as `older`.
        var before = counts.map { _ in 0 }, after = counts

        func count(since moment: TimeInterval) async throws -> Split {
            try await ask { try await sources[$0].account.count(of: sources[$0].query, since: Date(timeIntervalSince1970: moment)) }
        }

        for round in 0..<maxRounds where newer - older > 1 {
            try Task.checkCancellation()
            let low = before.reduce(0, +), high = after.reduce(0, +)
            if round < guesses {
                // Mail doesn't arrive evenly, so every other round just takes the middle.
                let share = round.isMultiple(of: 2) && high > low ? Double(target - low) / Double(high - low) : 0.5
                let middle = min(newer - 1, max(older + 1, (newer - (newer - older) * share).rounded()))
                let found = try await count(since: middle)
                let position = found.reduce(0, +)
                if abs(position - target) <= pageSize { return found }
                if position < target { (newer, before) = (middle, found) } else { (older, after) = (middle, found) }
            } else {
                // Guessing doesn't get far when lots of mail has nearly the same date, as after an
                // import. So go by a message from the middle of what's left, which always halves it.
                let widest = sources.indices.max { after[$0] - before[$0] < after[$1] - before[$1] }!
                let place = before[widest] + (after[widest] - before[widest]) / 2
                guard let date = try await sources[widest].account.date(at: place, of: sources[widest].query) else { break }
                let moment = date.timeIntervalSince1970.rounded(.down)
                let found = try await count(since: moment)
                if found.reduce(0, +) < target {
                    (newer, before) = (moment, found)
                    continue
                }
                let later = try await count(since: moment + 1)
                if later.reduce(0, +) > target {
                    (older, after) = (moment + 1, later)
                } else {
                    (before, after) = (later, found)
                    break
                }
            }
        }
        // Many messages from the same second. They're sorted by account, so fill up in that order.
        var split = before, missing = target - before.reduce(0, +)
        for index in split.indices {
            let part = max(0, min(missing, after[index] - before[index]))
            split[index] += part
            missing -= part
        }
        return split
    }
}
