import XCTest

/// Uses the app as a person would. Run it with scripts/test_ios.sh, which gives it the local test server and
/// an empty simulator.
@MainActor
final class TouchUITests: XCTestCase {
    private let app = XCUIApplication()
    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    private var messages: XCUIElement { app.tables["messages"] }
    private func row(_ text: String) -> XCUIElement { messages.cells.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch }

    /// Text in a message, not in its preview. It can end with a line break.
    private func text(_ part: String) -> XCUIElement { app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch }

    private func save(_ name: String) throws {
        guard let folder = environment["BUNKERLI_RENDER"] else { return }
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(filePath: folder).appending(path: name + ".png"))
    }

    private func wait(_ element: XCUIElement, _ seconds: TimeInterval = 15, line: UInt = #line) {
        XCTAssert(element.waitForExistence(timeout: seconds), "\(element) didn't appear", line: line)
    }

    private func type(_ text: String, into field: XCUIElement) {
        field.tap()
        // The keyboard takes its time when a simulator has just started.
        if !app.keyboards.firstMatch.waitForExistence(timeout: 10) { field.tap() }
        field.typeText(text)
    }

    private func signIn(_ user: String, _ password: String, _ server: String) {
        let email = app.textFields["Email address"]
        wait(email)
        type(user, into: email)
        type(password, into: app.secureTextFields["Password"])
        type(server + "\n", into: app.textFields["Server"])
        app.buttons["Add Account"].firstMatch.tap()
    }

    private var springboard: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }

    /// iOS asks once there's an account, which can take a new simulator minutes.
    private func allowNotifications() {
        let allow = springboard.buttons["Allow"]
        if allow.waitForExistence(timeout: 150) { allow.tap() }
    }

    /// Ticking, labels, folders, photos and notifications.
    func testSelectingAndMore() throws {
        guard let server = environment["BUNKERLI_URL"], let user = environment["BUNKERLI_USER"], let password = environment["BUNKERLI_PASSWORD"]
        else { throw XCTSkip("Run scripts/test_ios.sh") }
        let isTablet = UIDevice.current.userInterfaceIdiom == .pad, name = isTablet ? "ipad" : "ios"
        continueAfterFailure = false
        app.launch()
        if isTablet { XCUIDevice.shared.orientation = .landscapeLeft }
        signIn(user, password, server)
        allowNotifications()
        wait(row("Saturday walk"), 30)

        // Two rows at once, which don't open.
        let list = app.navigationBars["Inbox"]
        list.buttons["More"].tap()
        app.buttons["Select Messages"].tap()
        let cells = [messages.cells.element(boundBy: 1), messages.cells.element(boundBy: 2)]
        cells.forEach { $0.tap() }
        wait(app.navigationBars["2 Selected"])
        try save("\(name)-30-selected")
        XCTAssertFalse(app.webViews.firstMatch.exists)
        app.navigationBars["2 Selected"].buttons["Select All"].tap()
        wait(app.navigationBars["500 Selected"], 30)
        try save("\(name)-31-all")
        app.navigationBars["500 Selected"].buttons["Done"].tap()
        wait(list)

        // A label from a row's menu.
        messages.cells.element(boundBy: 1).press(forDuration: 1)
        wait(app.buttons["Labels"])
        try save("\(name)-32-menu")
        app.buttons["Labels"].firstMatch.tap()
        wait(app.buttons["Travel"])
        app.buttons["Travel"].firstMatch.tap()

        if !isTablet { app.navigationBars.buttons.firstMatch.tap() }
        let places = app.tables["places"]
        wait(places)
        if isTablet {
            // Dragging onto a folder moves the message there.
            let moved = messages.cells.element(boundBy: 3), label = moved.label
            moved.press(forDuration: 0.6, thenDragTo: places.staticTexts["Projects"], withVelocity: .slow, thenHoldForDuration: 0.5)
            XCTAssert(messages.cells[label].waitForNonExistence(timeout: 10))
        }

        // Hiding a folder.
        app.buttons["Settings"].firstMatch.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", user)).firstMatch.tap()
        app.buttons["Folders"].tap()
        let folder = app.tables["folders"].cells.containing(.staticText, identifier: "Travel").firstMatch
        wait(folder)
        folder.tap()
        try save("\(name)-33-folders")
        app.buttons["Done"].firstMatch.tap()
        XCTAssert(places.staticTexts["Travel"].waitForNonExistence(timeout: 10))
        if !isTablet { places.staticTexts["Inbox"].tap() }

        // A photo, sent to oneself. Leaving the app sends it at once, and it comes back as a notification.
        app.buttons["New Message"].firstMatch.tap()
        let subject = "Photo \(Int.random(in: 1000...9999))"
        wait(app.textFields["To"])
        app.textFields["To"].typeText(user)
        type(subject, into: app.textFields["Subject"])
        app.buttons["Attach"].firstMatch.tap()
        app.buttons["Photos"].firstMatch.tap()
        let photo = app.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo,'")).firstMatch
        wait(photo, 30)
        photo.tap()
        app.buttons.matching(NSPredicate(format: "label IN {'Add', 'Done'}")).firstMatch.tap()
        wait(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove '")).firstMatch, 30)
        try save("\(name)-34-photo")
        app.buttons["Send"].firstMatch.tap()
        wait(app.buttons["Undo"])
        XCUIDevice.shared.press(.home)
        let banner = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", subject)).firstMatch
        if banner.waitForExistence(timeout: 20) {
            try save("\(name)-35-notification")
            banner.tap()
            wait(app.buttons.matching(NSPredicate(format: "label CONTAINS '.jp'")).firstMatch, 20)
            try save("\(name)-36-opened")
        } else {
            // iOS may have suspended the app before it arrived.
            print("NOTE no notification")
            app.activate()
            wait(row(subject), 30)
        }
    }

    func testReadingAndWriting() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad)
        guard let server = environment["BUNKERLI_URL"], let user = environment["BUNKERLI_USER"], let password = environment["BUNKERLI_PASSWORD"],
            let other = environment["BUNKERLI_USER_2"], let otherPassword = environment["BUNKERLI_PASSWORD_2"]
        else { throw XCTSkip("Run scripts/test_ios.sh") }
        continueAfterFailure = false
        app.launch()

        wait(app.textFields["Email address"])
        try save("ios-01-sign-in")
        signIn(user, "wrong", server)
        wait(app.staticTexts["The server didn't accept this username and password."])
        app.secureTextFields["Password"].tap()
        app.secureTextFields["Password"].typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5) + password + "\n")
        app.buttons["Add Account"].firstMatch.tap()

        allowNotifications()
        // The list, and a message with the whole conversation around it.
        wait(row("Saturday walk"), 30)
        try save("ios-02-list")
        row("Saturday walk").tap()
        wait(app.webViews.firstMatch)
        wait(text("bring lunch for everyone"))
        try save("ios-03-conversation")
        app.navigationBars.buttons.firstMatch.tap()

        wait(row("Five quiet harbours"))
        row("Five quiet harbours").tap()
        wait(app.buttons["Load Remote Images"])
        wait(text("Places to tie up"))
        try save("ios-04-newsletter")
        app.links["Read the guide"].firstMatch.tap()
        wait(app.buttons["Copy Link"])
        try save("ios-05-link")
        app.buttons["Copy Link"].tap()
        app.navigationBars.buttons.firstMatch.tap()

        wait(row("Q4 numbers"))
        row("Q4 numbers").tap()
        let file = app.buttons.matching(NSPredicate(format: "label CONTAINS 'q4-report.pdf'")).firstMatch
        wait(file)
        wait(text("The report is attached"))
        try save("ios-06-attachment")
        file.tap()
        wait(app.buttons["Done"])
        try save("ios-07-preview")
        app.buttons["Done"].firstMatch.tap()

        // An answer. Closing it keeps a draft only if something was typed.
        app.buttons["Answer"].tap()
        app.buttons["Reply"].firstMatch.tap()
        let body = app.textViews["text"]
        wait(body)
        XCTAssert((body.value as? String ?? "").contains("Can you check page 3"))
        body.typeText("Will do.")
        try save("ios-08-reply")
        app.buttons["Cancel"].firstMatch.tap()
        wait(app.buttons["Save Draft"])
        app.buttons["Delete"].firstMatch.tap()
        XCTAssert(body.waitForNonExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()

        // Swiping. The sample mail may have been used before, so take the first one left.
        let found = row("Standup notes")
        wait(found)
        let first = messages.cells[found.label]
        for _ in 0..<20 where !first.isHittable { messages.swipeUp(velocity: .slow) }
        first.swipeLeft(velocity: .slow)
        wait(app.buttons["Archive"])
        try save("ios-09-swipe")
        app.buttons["Archive"].firstMatch.tap()
        XCTAssert(first.waitForNonExistence(timeout: 10))

        // A far jump loads what's there.
        for _ in 0..<6 { messages.swipeUp(velocity: .fast) }
        Thread.sleep(forTimeInterval: 3)
        try save("ios-10-scrolled")
        messages.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        wait(text("Sample message number"))
        app.navigationBars.buttons.firstMatch.tap()

        // Search.
        let search = app.searchFields.firstMatch
        if !search.exists { app.buttons["Search"].firstMatch.tap() }
        wait(search)
        type("Lisbon", into: search)
        wait(row("Trains to Lisbon"))
        try save("ios-11-search")
        let cancel = app.buttons["close"].exists ? app.buttons["close"] : app.buttons["Cancel"]
        cancel.firstMatch.tap()

        // A second account, which the next message goes to.
        wait(app.navigationBars.buttons.firstMatch)
        app.navigationBars.buttons.firstMatch.tap()
        wait(app.tables["places"])
        try save("ios-12-mailboxes")
        app.buttons["Settings"].firstMatch.tap()
        wait(app.buttons["Add Account"])
        try save("ios-13-settings")
        app.buttons["Add Account"].firstMatch.tap()
        signIn(other, otherPassword, server)
        wait(app.buttons["Aliases"], 30)
        try save("ios-14-account")
        app.buttons["Done"].firstMatch.tap()
        wait(app.tables["places"].cells.containing(.staticText, identifier: "All Inboxes").firstMatch, 30)
        try save("ios-15-two-accounts")
        app.tables["places"].cells.containing(.staticText, identifier: "All Inboxes").firstMatch.tap()

        // A new message, sent after the time to take it back.
        wait(app.buttons["New Message"])
        app.buttons["New Message"].firstMatch.tap()
        let to = app.textFields["To"], subject = "From the phone \(Int.random(in: 1000...9999))"
        wait(to)
        to.typeText("Ada")
        Thread.sleep(forTimeInterval: 2)
        try save("ios-16-suggestions")
        to.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3) + other)
        type(subject, into: app.textFields["Subject"])
        body.tap()
        body.typeText("Written on a phone.")
        try save("ios-17-new-message")
        app.buttons["Send"].firstMatch.tap()
        wait(app.buttons["Undo"])
        try save("ios-18-undo")
        wait(row(subject), 60)
        try save("ios-19-arrived")

        // Leaving and coming back connects again, with nothing lost.
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 3)
        app.activate()
        wait(row(subject))

        // Accounts survive a restart.
        app.terminate()
        app.launch()
        wait(row(subject), 30)
        XCTAssertFalse(app.textFields["Email address"].exists)
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 1)
        try save("ios-20-landscape")
        XCUIDevice.shared.orientation = .portrait
    }

    /// With room for the mailboxes, the list and the message next to each other.
    func testTablet() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom != .pad)
        guard let server = environment["BUNKERLI_URL"], let user = environment["BUNKERLI_USER"], let password = environment["BUNKERLI_PASSWORD"]
        else { throw XCTSkip("Run scripts/test_ios.sh") }
        continueAfterFailure = false
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        signIn(user, password, server)
        allowNotifications()
        wait(row("Saturday walk"), 30)
        row("Saturday walk").tap()
        wait(text("bring lunch for everyone"))
        XCTAssert(messages.isHittable)
        Thread.sleep(forTimeInterval: 1)
        try save("ipad-1-landscape")
        app.buttons["Answer"].tap()
        app.buttons["Reply"].firstMatch.tap()
        wait(app.textViews["text"])
        Thread.sleep(forTimeInterval: 1)
        try save("ipad-2-reply")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssert(app.textViews["text"].waitForNonExistence(timeout: 10))

        // The next message opens, as on the Mac.
        let found = row("Invoice")
        wait(found)
        let invoice = messages.cells[found.label.replacingOccurrences(of: "Unread, ", with: "")]
        found.tap()
        wait(text("Sample message number"))
        app.buttons["Archive"].firstMatch.tap()
        XCTAssert(invoice.waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["No message selected"].exists)
        XCUIDevice.shared.orientation = .portrait
        Thread.sleep(forTimeInterval: 2)
        try save("ipad-3-portrait")
    }
}
