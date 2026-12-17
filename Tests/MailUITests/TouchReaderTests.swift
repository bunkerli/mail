#if os(iOS)
import Foundation
import JMAP
import SwiftUI
import Testing
import TestSupport
import UIKit
import WebKit

@testable import MailEngine
@testable import MailPresentation
@testable import MailUI

@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct TouchReaderTests {
    private func find<T: UIView>(_ type: T.Type, in view: UIView) -> [T] { (view as? T).map { [$0] } ?? view.subviews.flatMap { find(type, in: $0) } }

    /// What the list knows is there at once, and the text follows in its place. Set BUNKERLI_RENDER to a
    /// folder for pictures, which leave out what WebKit draws.
    @Test func aMessageOpensBeforeItsTextIsHere() async throws {
        let folder = ProcessInfo.processInfo.environment["BUNKERLI_RENDER"], server = FakeJMAPServer(messages: 3)
        server.addSendingLabels()
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let backend = JMAPBackend(client: client), account = MailAccount(backend: backend), keys = KeyStore(storage: nil)
        let outbox = Outbox(backend: backend, account: account, keys: KeyFinder(store: keys, cache: nil, directory: nil), undoPeriod: 0)
        let session = SessionModel(keys: keys)
        session.add(AccountSession(account: account, outbox: outbox, keys: keys, email: "me@example.com"))
        while session.accounts[0].sidebar.status != .live || session.list?.snapshot.row(at: 0) == nil { try await Task.sleep(for: .milliseconds(5)) }

        let window = UIWindow(frame: .init(x: 0, y: 0, width: 400, height: 500))
        window.rootViewController = UIHostingController(rootView: TouchReader(session: session, isCompact: true) {})
        window.backgroundColor = .systemBackground
        window.isHidden = false
        func save(_ name: String) throws {
            window.layoutIfNeeded()
            guard let folder else { return }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { window.layer.render(in: $0.cgContext) }
            try #require(image.pngData()).write(to: URL(filePath: folder).appending(path: name + ".png"))
        }
        server.hold("Email/get")
        let row = try #require(session.list?.snapshot.row(at: 0))
        session.select(message: row)
        while session.reader.shown != row.key { try await Task.sleep(for: .milliseconds(2)) }
        let page = try #require(session.reader.page)
        try await Task.sleep(for: .milliseconds(50))
        try save("60-touch-at-once")
        try await Task.sleep(for: .milliseconds(600))
        try save("61-touch-waiting")
        #expect(page.messages[0].contents == nil && find(WKWebView.self, in: window).isEmpty)
        server.release("Email/get")
        while find(WKWebView.self, in: window).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(800))
        try save("62-touch-done")
        #expect(session.reader.page === page && session.canReply)
        session.stop()
    }
}
#endif
