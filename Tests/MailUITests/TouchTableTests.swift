#if os(iOS)
import Testing
import UIKit

@testable import MailEngine
@testable import MailPresentation
@testable import MailUI

private func key(_ n: Int) -> MessageKey { MessageKey(account: .first, id: MessageID(rawValue: "m\(n)")) }

private func row(_ n: Int) -> MessageRow {
    MessageRow(
        id: key(n).id, conversationID: .init(rawValue: "t\(n)"), from: [MailAddress(name: "Sender \(n)", email: "a@example.com")], subject: "Subject \(n)",
        preview: "Text", receivedAt: .now, hasAttachment: false, flags: MessageFlags(keywords: [], labels: []))
}

/// A list of `count` messages numbered from `first`, with only the given pages loaded.
private func snapshot(count: Int, first: Int = 0, pages: Range<Int> = 0..<3, version: UInt64 = 1) -> MessageListSnapshot {
    let size = MessageListSnapshot.pageSize
    var result: [Int: MessageListSnapshot.Page] = [:]
    var positions: [MessageKey: Int] = [:]
    for page in pages {
        let indexes = (page * size..<(page + 1) * size).filter { $0 < count }
        result[page] = .init(version: version * 1000 + UInt64(page), rows: indexes.map { row(first + $0) })
        for index in indexes { positions[key(first + index)] = index }
    }
    return MessageListSnapshot(count: count, pages: result, positions: positions, isLoaded: true, problem: nil)
}

/// Never put on screen, but laid out as if it were.
@MainActor
private func makeTable() -> TouchMessageTableController {
    let controller = TouchMessageTableController()
    controller.table.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
    controller.table.layoutIfNeeded()
    return controller
}

@MainActor @Suite(.serialized) struct TouchTableTests {
    /// Rule 1 in CLAUDE.md. A list a hundred times longer must not take noticeably longer to update.
    @Test func updateCostDoesNotDependOnMailboxSize() {
        func cost(count: Int) -> Duration {
            let controller = makeTable()
            controller.update(snapshot(count: count), selection: [])
            controller.table.layoutIfNeeded()
            let versions = (2...12).map { snapshot(count: count + $0 % 2, version: UInt64($0)) }
            var times: [Duration] = []
            for next in versions {
                times.append(ContinuousClock().measure {
                    controller.update(next, selection: [key(3)])
                    controller.table.layoutIfNeeded()
                })
            }
            #expect(controller.table.visibleCells.count < 20, "only rows on screen should have views")
            return times.sorted()[times.count / 2]
        }
        _ = cost(count: 1_000)  // Warm up.
        let (small, large) = (cost(count: 1_000), cost(count: 100_000))
        print("Main-thread time per update: \(small) for 1,000 messages, \(large) for 100,000")
        #expect(large < small * 3 + .milliseconds(1))
    }

    @Test func selectionFollowsTheMessageWhenNewMailArrives() {
        let controller = makeTable()
        controller.update(snapshot(count: 500, first: 10), selection: [key(14)])
        #expect(controller.table.indexPathForSelectedRow?.row == 4)
        controller.update(snapshot(count: 502, first: 8, version: 2), selection: [key(14)])
        #expect(controller.table.indexPathForSelectedRow?.row == 6)
        controller.update(snapshot(count: 502, first: 8, version: 2), selection: [])
        #expect(controller.table.indexPathForSelectedRow == nil)
    }

    @Test func scrollPositionStaysOnTheSameMessage() {
        let controller = makeTable(), table = controller.table
        controller.update(snapshot(count: 500, first: 10), selection: [])
        table.layoutIfNeeded()
        table.contentOffset.y = 40 * table.rowHeight + 5
        controller.update(snapshot(count: 503, first: 7, version: 2), selection: [])
        table.layoutIfNeeded()
        #expect(table.contentOffset.y == 43 * table.rowHeight + 5)
        #expect((table.visibleCells.first as? TouchMessageCell)?.message?.id == key(50).id)
    }

    /// The table has rows only for some messages, which must not show anywhere.
    @Test func everyPlaceOfALongListShowsItsOwnMessage() {
        let controller = makeTable(), table = controller.table, count = 100_000, size = MessageListSnapshot.pageSize
        let full = CGFloat(count) * table.rowHeight
        for row in [0, 4_000, 8_999, 9_001, 12_345, 50_000, 99_950, 20_000, 3] {
            let list = snapshot(count: count, pages: max(0, row / size - 1)..<row / size + 2, version: UInt64(row + 1))
            controller.update(list, selection: [key(row + 1)])
            table.contentOffset.y = CGFloat(row) * table.rowHeight + 1
            table.layoutIfNeeded()
            #expect(abs(table.contentSize.height - full) < 1)
            #expect(table.numberOfRows(inSection: 0) <= TouchMessageTableController.maxRows)
            let cell = table.visibleCells.min { $0.frame.minY < $1.frame.minY } as? TouchMessageCell
            #expect(cell?.message?.id == key(row).id, "at \(row)")
            #expect(abs((cell?.frame.minY ?? 0) - CGFloat(row) * table.rowHeight) < 1)
            #expect(table.indexPathForSelectedRow.map { $0.row + controller.window.lowerBound } == row + 1)
        }
    }

    @Test func aTapOnARowThatIsStillLoadingOpensItLater() async throws {
        let controller = makeTable(), table = controller.table, path = IndexPath(row: 2, section: 0)
        var opened: [MessageKey] = []
        controller.onSelect = { opened.append($0.key) }
        func tap() {
            #expect(controller.tableView(table, willSelectRowAt: path) == path)
            table.selectRow(at: path, animated: false, scrollPosition: .none)
            controller.tableView(table, didSelectRowAt: path)
        }
        controller.update(snapshot(count: 500, pages: 0..<0), selection: [])
        tap()
        controller.update(snapshot(count: 500, pages: 0..<0, version: 2), selection: [])
        #expect(opened.isEmpty && table.indexPathForSelectedRow == path, "it stays marked")
        controller.update(snapshot(count: 500, version: 3), selection: [])
        while opened.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(opened == [key(2)])

        // Not if the user has moved on.
        controller.update(snapshot(count: 500, pages: 0..<0, version: 4), selection: [])
        tap()
        controller.scrollViewWillBeginDragging(table)
        controller.update(snapshot(count: 500, version: 5), selection: [])
        try await Task.sleep(for: .milliseconds(20))
        #expect(opened.count == 1 && table.indexPathForSelectedRow == nil)
    }

    @Test func reportsTheRowsOnScreen() {
        let controller = makeTable(), table = controller.table
        var reported: [Range<Int>] = []
        controller.onVisibleRows = { reported.append($0) }
        controller.update(snapshot(count: 100_000, pages: 0..<0), selection: [])
        table.layoutIfNeeded()
        table.contentOffset.y = 90_000 * table.rowHeight
        table.layoutIfNeeded()
        #expect(reported.first?.lowerBound == 0)
        #expect(reported.last?.contains(90_001) == true && reported.last.map { $0.count < 20 } == true)
    }

    /// Buttons next to a row must not vanish, or act on another message, because mail arrived.
    @Test func waitsWhileButtonsNextToARowAreOpen() {
        let controller = makeTable(), table = controller.table, path = IndexPath(row: 2, section: 0)
        controller.update(snapshot(count: 500, first: 10), selection: [])
        controller.tableView(table, willBeginEditingRowAt: path)
        controller.update(snapshot(count: 501, first: 9, version: 2), selection: [])
        #expect(controller.snapshot.count == 500)
        controller.tableView(table, didEndEditingRowAt: path)
        #expect(controller.snapshot.count == 501 && table.numberOfRows(inSection: 0) == 501)
    }
}
#endif
