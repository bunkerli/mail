import Foundation
import JMAP
import Testing
import TestSupport

@testable import MailEngine

private let inbox = ListQuery(.label(LabelID(rawValue: "inbox")), groupsConversations: false)

private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Several accounts, along with what their combined list should be.
private final class Mailboxes {
    let servers: [FakeJMAPServer]
    let accounts: [MailAccount]
    let list: CombinedList
    var dates: [[Date]]

    init(_ dates: [[Date]]) async throws {
        self.dates = dates.map { $0.sorted(by: >) }
        servers = self.dates.map { FakeJMAPServer(dates: $0) }
        accounts = try servers.enumerated().map { index, server in
            let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
            return MailAccount(id: AccountID(rawValue: "\(index)"), backend: JMAPBackend(client: client))
        }
        for account in accounts { await account.start() }
        list = CombinedList(accounts.map { .init(account: $0, query: inbox) })
    }

    /// By date, then by account, then as the server has them.
    var expected: [MessageKey] {
        dates.enumerated().flatMap { feed, dates in
            dates.enumerated().map { (date: $1, feed: feed, index: $0, id: "m\(dates.count - 1 - $0)") }
        }
        .sorted { $0.date != $1.date ? $0.date > $1.date : ($0.feed, $0.index) < ($1.feed, $1.index) }
        .map { MessageKey(account: AccountID(rawValue: "\($0.feed)"), id: MessageID(rawValue: $0.id)) }
    }

    func stop() async {
        await list.close()
        for account in accounts { await account.stop() }
    }
}

private func start(_ seconds: Int) -> Date { Date(timeIntervalSince1970: 1_780_000_000 - Double(seconds)) }

@Suite(.serialized, .timeLimit(.minutes(2))) struct CombinedLists {
    /// Follows the list until everything on screen is there, and compares it with the reference.
    private func check(_ range: Range<Int>, _ boxes: Mailboxes, _ snapshots: inout AsyncStream<MessageListSnapshot>.Iterator, _ note: Comment) async {
        let expected = boxes.expected, range = range.clamped(to: 0..<expected.count)
        guard !range.isEmpty else { return }
        await boxes.list.setVisible(range)
        while let snapshot = await snapshots.next() {
            guard snapshot.count == expected.count, range.allSatisfy({ snapshot.row(at: $0) != nil }) else { continue }
            let wrong = range.first { snapshot.row(at: $0)?.key != expected[$0] }
            #expect(wrong == nil, note)
            #expect(range.allSatisfy { snapshot.index(of: expected[$0]) == $0 } || wrong != nil, note)
            return
        }
        Issue.record("the list ended")
    }

    @Test(arguments: (0..<16) + [27]) func showsTheSameAsSortingEverything(seed: Int) async throws {
        var random = Random(state: UInt64(seed))
        // Evenly spread, in bursts, all at once, far apart in time, or nothing at all.
        let dates = (0..<Int.random(in: 2...4, using: &random)).map { _ -> [Date] in
            let count = [0, 3, 400, 3_000].randomElement(using: &random)!
            let span = [1, 60, 100_000, 50_000_000].randomElement(using: &random)!, offset = [0, 0, 1_000_000].randomElement(using: &random)!
            return (0..<count).map { _ in start(offset + Int.random(in: 0..<span, using: &random)) }
        }
        let boxes = try await Mailboxes(dates)
        let total = boxes.expected.count
        var snapshots = await boxes.list.open().makeAsyncIterator()
        await check(0..<40, boxes, &snapshots, "at the top")
        if total > 0 {
            for step in 0..<12 {
                // Jumps anywhere, and scrolls on from there.
                let first = Int.random(in: 0..<total, using: &random)
                await check(first..<first + 40, boxes, &snapshots, "seed \(seed), jump \(step) to \(first) of \(total)")
                await check(first + 70..<first + 110, boxes, &snapshots, "seed \(seed), scroll \(step) from \(first) of \(total)")
            }
            await check(max(0, total - 40)..<total, boxes, &snapshots, "at the end")
            await check(0..<40, boxes, &snapshots, "back at the top")
        }
        await boxes.stop()
    }

    @Test func newAndDeletedMailMovesTheRest() async throws {
        let boxes = try await Mailboxes([(0..<500).map { start(1_000 + $0 * 10) }, (0..<500).map { start(1_005 + $0 * 10) }])
        var snapshots = await boxes.list.open().makeAsyncIterator()
        await check(300..<340, boxes, &snapshots, "before")
        let before = boxes.expected

        let raw = Data("Subject: x\r\n\r\n".utf8)
        boxes.servers[1].deliver("new", raw, from: "a@example.com", type: "text/plain", receivedAt: start(0).formatted(.iso8601))
        while let snapshot = await snapshots.next() {
            if snapshot.count == 1_001, snapshot.row(at: 301) != nil {
                #expect((301..<341).allSatisfy { snapshot.row(at: $0) == nil || snapshot.row(at: $0)?.key == before[$0 - 1] })
                break
            }
        }
        boxes.servers[0].destroy(before[320].id.rawValue)
        let gone = before[320]
        #expect(gone.account.rawValue == "0")
        while let snapshot = await snapshots.next() {
            if snapshot.count == 1_000, snapshot.row(at: 321) != nil {
                #expect(snapshot.index(of: gone) == nil && snapshot.row(at: 321)?.key == before[321])
                break
            }
        }
        await boxes.stop()
    }

    /// New mail in only one account shifts its part of the list, but not the other's.
    @Test func aBurstInOneAccountKeepsTheOrder() async throws {
        let boxes = try await Mailboxes([(0..<500).map { start(1_000 + $0 * 10) }, (0..<500).map { start(1_005 + $0 * 10) }])
        var snapshots = await boxes.list.open().makeAsyncIterator()
        await check(300..<340, boxes, &snapshots, "before")
        let before = boxes.expected
        for number in 0..<60 {
            boxes.servers[1].deliver("new\(number)", Data("Subject: x\r\n\r\n".utf8), from: "a@example.com", type: "text/plain", receivedAt: start(0).formatted(.iso8601))
        }
        while let snapshot = await snapshots.next() {
            guard snapshot.count == 1_060, (300..<340).allSatisfy({ snapshot.row(at: $0) != nil }) else { continue }
            #expect((300..<340).allSatisfy { snapshot.row(at: $0)?.key == before[$0 - 60] })
            break
        }
        await boxes.stop()
    }

    @Test func aJumpNeedsOnlyAFewQuestions() async throws {
        let boxes = try await Mailboxes((0..<3).map { box in (0..<20_000).map { start($0 * 60 + box * 7) } })
        var snapshots = await boxes.list.open().makeAsyncIterator()
        await check(0..<40, boxes, &snapshots, "at the top")
        boxes.servers.forEach { $0.resetCounters() }
        await check(31_000..<31_040, boxes, &snapshots, "far down")
        #expect(boxes.servers.allSatisfy { $0.calls.count < 60 && $0.fetchedRows < 600 })
        await boxes.stop()
    }

    @Test func oneAccountOfflineDoesNotHideTheOthers() async throws {
        let boxes = try await Mailboxes([(0..<50).map { start($0) }, []])
        boxes.servers[1].setOffline(true)
        for await snapshot in await boxes.list.open() where snapshot.row(at: 49) != nil {
            #expect(snapshot.isLoaded && snapshot.problem == nil)
            break
        }
        await boxes.stop()
    }
}
