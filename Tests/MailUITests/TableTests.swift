#if os(macOS)
import AppKit
import Testing

@testable import MailEngine
@testable import MailPresentation
@testable import MailUI

private func id(_ n: Int) -> MessageID { MessageID(rawValue: "m\(n)") }

private func key(_ n: Int) -> MessageKey { MessageKey(account: .first, id: id(n)) }

private func row(_ n: Int) -> MessageRow {
    MessageRow(
        id: id(n), conversationID: .init(rawValue: "t\(n)"), from: [MailAddress(name: "Sender \(n)", email: "a@example.com")], subject: "Subject \(n)",
        preview: "", receivedAt: .now, hasAttachment: false, flags: MessageFlags(keywords: [], labels: []))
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

/// The window is never put on screen.
@MainActor
private func makeTable() -> (MessageTableController, NSWindow) {
    let controller = MessageTableController()
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 360, height: 660), styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    controller.scrollView.frame = window.contentView!.bounds
    controller.scrollView.autoresizingMask = [.width, .height]
    window.contentView!.addSubview(controller.scrollView)
    window.layoutIfNeeded()
    return (controller, window)
}

@MainActor
private func cells(_ controller: MessageTableController) -> [Int: MessageCell] {
    var result: [Int: MessageCell] = [:]
    controller.table.enumerateAvailableRowViews { view, row in result[row] = view.view(atColumn: 0) as? MessageCell }
    return result
}

@MainActor @Suite(.serialized) struct MessageTableTests {
    /// Rule 1 in CLAUDE.md. A list a thousand times longer must not take noticeably longer to update.
    @Test func updateCostDoesNotDependOnMailboxSize() {
        func cost(count: Int) -> Duration {
            let (controller, window) = makeTable()
            controller.update(snapshot(count: count), selection: [])
            window.layoutIfNeeded()
            let versions = (2...60).map { snapshot(count: count + $0 % 2, version: UInt64($0)) }
            var times: [Duration] = []
            for next in versions {
                times.append(ContinuousClock().measure {
                    controller.update(next, selection: [key(3)])
                    window.layoutIfNeeded()
                })
            }
            #expect(cells(controller).count < 60, "only rows near the screen should have views")
            return times.sorted()[times.count / 2]
        }
        _ = cost(count: 1_000)  // Warm up.
        let (small, large) = (cost(count: 1_000), cost(count: 1_000_000))
        print("Main-thread time per update: \(small) for 1,000 messages, \(large) for 1,000,000")
        #expect(large < small * 3 + .milliseconds(1))
    }

    @Test func showsLoadedRowsAndPlaceholders() {
        let (controller, window) = makeTable()
        controller.update(snapshot(count: 1000, pages: 0..<0), selection: [])
        window.layoutIfNeeded()
        #expect(cells(controller)[0] != nil && cells(controller)[0]?.message == nil)
        controller.update(snapshot(count: 1000), selection: [])
        #expect(cells(controller)[0]?.message?.id == id(0))
    }

    @Test func selectionFollowsTheMessageWhenNewMailArrives() {
        let (controller, window) = makeTable()
        var selected: [MessageID?] = []
        controller.onSelect = { selected.append($0.rows.first?.id) }
        controller.update(snapshot(count: 500, first: 10), selection: [])
        window.layoutIfNeeded()
        controller.table.selectRowIndexes([4], byExtendingSelection: false)
        #expect(selected == [id(14)])
        controller.update(snapshot(count: 502, first: 8, version: 2), selection: [key(14)])
        #expect(controller.table.selectedRow == 6)
        #expect(selected == [id(14)], "moving the selection isn't a new choice by the user")
    }

    @Test func scrollPositionStaysOnTheSameMessage() {
        let (controller, window) = makeTable()
        controller.update(snapshot(count: 500, first: 10), selection: [])
        window.layoutIfNeeded()
        controller.table.scroll(NSPoint(x: 0, y: 40 * MessageTableController.rowHeight))
        controller.update(snapshot(count: 503, first: 7, version: 2), selection: [])
        #expect(controller.table.rows(in: controller.table.visibleRect).location == 43)
    }

    @Test func staysAtTheTopToShowNewMail() {
        let (controller, window) = makeTable()
        controller.update(snapshot(count: 500, first: 10), selection: [])
        window.layoutIfNeeded()
        controller.update(snapshot(count: 501, first: 9, version: 2), selection: [])
        #expect(controller.scrollView.contentView.bounds.minY <= 0)
        #expect(cells(controller)[0]?.message?.id == id(9))
    }

    @Test func opensARowThatLoadsAfterItWasSelected() {
        let (controller, window) = makeTable()
        var selected: [MessageID?] = []
        controller.onSelect = { selected.append($0.rows.first?.id) }
        controller.update(snapshot(count: 500, pages: 0..<0), selection: [])
        window.layoutIfNeeded()
        controller.table.selectRowIndexes([5], byExtendingSelection: false)
        controller.update(snapshot(count: 500), selection: [])
        #expect(selected.last == id(5))
        #expect(controller.table.selectedRow == 5)
    }

    @Test func reportsTheRowsOnScreen() {
        let (controller, window) = makeTable()
        var reported: [Range<Int>] = []
        controller.onVisibleRows = { reported.append($0) }
        controller.update(snapshot(count: 100_000), selection: [])
        window.layoutIfNeeded()
        controller.table.scroll(NSPoint(x: 0, y: 50_000 * MessageTableController.rowHeight))
        #expect(reported.last?.lowerBound == 50_000)
        #expect(reported.allSatisfy { $0.count < 20 })
    }

    @Test func selectsSeveralAndKeepsThemWhileScrolling() {
        let (controller, window) = makeTable()
        defer { window.close() }
        var choices: [MessageTableController.Choice] = []
        controller.onSelect = { choices.append($0) }
        controller.update(snapshot(count: 1_000), selection: [])
        controller.table.selectRowIndexes([2, 5, 7], byExtendingSelection: false)
        #expect(choices.last?.rows.map(\.key) == [key(2), key(5), key(7)] && choices.last?.missing.isEmpty == true)
        // New mail above moves them down.
        controller.update(snapshot(count: 1_002, first: -2, version: 2), selection: [key(2), key(5), key(7)])
        #expect(controller.table.selectedRowIndexes == [4, 7, 9])
        // Scrolled far away, they stay selected, and another one can join them.
        controller.update(snapshot(count: 1_002, first: -2, pages: 10..<12, version: 3), selection: [key(2), key(5), key(7)])
        #expect(controller.table.selectedRowIndexes == [4, 7, 9])
        controller.table.selectRowIndexes([510], byExtendingSelection: true)
        #expect(choices.last?.rows.map(\.key) == [key(508)] && choices.last?.kept == [key(2), key(5), key(7)] && choices.last?.missing.isEmpty == true)
        controller.update(snapshot(count: 1_002, first: -2, version: 4), selection: [key(2)])
        #expect(controller.table.selectedRowIndexes == [4])
        #expect(choices.count == 2, "only what the user does is reported")
    }

    @Test func longSelectionsHaveALimitAndLoad() {
        let (controller, window) = makeTable()
        defer { window.close() }
        var last = MessageTableController.Choice()
        controller.onSelect = { last = $0 }
        controller.update(snapshot(count: 100_000), selection: [])
        controller.table.selectAll(nil)
        #expect(controller.table.selectedRowIndexes == IndexSet(integersIn: 0..<500))
        #expect(last.rows.count == 150 && last.missing == [RowSpan(0..<500, first: key(0), last: nil)])
        controller.update(snapshot(count: 100_000, version: 2), selection: last.rows.map(\.key), isSelecting: true)
        #expect(controller.table.selectedRowIndexes.count == 500, "they stay highlighted while they load")

        // From a message that's gone from memory up to one on screen.
        controller.table.selectRowIndexes([3], byExtendingSelection: false)
        controller.update(snapshot(count: 100_000, pages: 4..<6, version: 3), selection: [key(3)])
        controller.table.selectRowIndexes(IndexSet(integersIn: 3...210), byExtendingSelection: false)
        #expect(last.missing == [RowSpan(3..<211, first: key(3), last: key(210))])
    }

    @Test func menuIsAboutTheRowOrTheSelection() {
        let (controller, window) = makeTable()
        defer { window.close() }
        var asked: [[MessageKey]?] = []
        controller.menu = { asked.append($0?.map(\.key)); return [] }
        controller.update(snapshot(count: 100), selection: [])
        controller.table.selectRowIndexes([2, 5], byExtendingSelection: false)
        for row in [5, 8, -1, 400] { _ = controller.menuItems(at: row) }
        #expect(asked == [nil, [key(8)]])
        let item = controller.tableView(controller.table, pasteboardWriterForRow: 2) as? NSPasteboardItem
        #expect(item?.types == [MessageTableController.dragType] && item?.string(forType: MessageTableController.dragType) == "", "nothing about the message")
    }
}
#endif
