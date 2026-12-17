import Foundation
import IMAP
import Testing
import TestSupport

@testable import MailEngine
@testable import MailPresentation

private let inbox = LabelID(rawValue: "INBOX"), all = LabelID(rawValue: "[Gmail]/All Mail"), trash = LabelID(rawValue: "[Gmail]/Trash")
private let junk = LabelID(rawValue: "[Gmail]/Spam"), drafts = LabelID(rawValue: "[Gmail]/Drafts"), sentMail = LabelID(rawValue: "[Gmail]/Sent Mail")

private func backend(_ server: FakeGmail, file: URL? = nil, key: Data? = nil, password: String = "abcdefghijklmnop", filingTime: TimeInterval = 0.2) -> GmailBackend {
    GmailBackend(access: GmailAccess(user: "me@gmail.com", password: password, opener: server), file: file, key: key, filingTime: filingTime)
}
private func ids(_ backend: GmailBackend, _ filter: ListQuery.Filter, grouped: Bool = false) async throws -> [UInt64] {
    try await backend.window(of: ListQuery(filter, groupsConversations: grouped), offset: 0, limit: 10_000).ids.compactMap(\.gmail)
}
nonisolated(nonsending) private func wait(until condition: () async -> Bool) async throws {
    while await !condition() { try await Task.sleep(for: .milliseconds(2)) }
}

@Suite(.timeLimit(.minutes(1))) struct ReadingGmail {
    @Test func listsMailWithItsLabels() async throws {
        let server = FakeGmail()
        server.addLabel("Work"); server.addLabel("Work/Caf&AOk-")
        let first = server.deliver("From: Ann <ann@example.com>\nTo: Me <me+x@gmail.com>\nDelivered-To: me@gmail.com\nSubject: =?utf-8?q?Caf=C3=A9?=\n\nHello there", labels: ["\\Inbox", "Work"], flags: ["\\Seen"], date: .init(timeIntervalSince1970: 1_000))
        let second = server.deliver("From: Bo <bo@example.com>\nSubject: Two\n\nYes", labels: ["\\Inbox", "\\Important", "Work/Caf&AOk-"], thread: first, date: .init(timeIntervalSince1970: 2_000))
        let gone = server.deliver("From: x@example.com\n\nx", labels: [], folder: "[Gmail]/Trash")
        let gmail = backend(server)
        let labels = try await gmail.labels()
        #expect(labels.map(\.name) == ["Inbox", "Important", "Drafts", "Sent Mail", "All Mail", "Spam", "Trash", "Work", "Café"])
        #expect(labels.last?.depth == 1 && labels.last?.parentID == LabelID(rawValue: "Work"))
        #expect(labels[0].total == 1 && labels[0].unread == 1 && labels.first { $0.role == .trash }?.total == 1)
        let (window, rows) = try await gmail.page(of: ListQuery(.label(inbox), groupsConversations: true), offset: 0, limit: 10)
        #expect(window.ids.map(\.gmail) == [second] && window.total == 1)
        #expect(rows.conversations.first?.value.map(\.gmail) == [first, second])
        let row = try await gmail.rows(for: [MessageID(gmail: first)]).rows[0]
        #expect(row.from == [MailAddress(name: "Ann", email: "ann@example.com")] && row.subject == "Café" && row.preview == "Hello there")
        #expect(row.flags == MessageFlags(keywords: [Keyword.seen], labels: [inbox, all, LabelID(rawValue: "Work")]) && row.receivedAt == Date(timeIntervalSince1970: 1_000))
        #expect(row.recipients == ["me+x@gmail.com"] && row.deliveredTo == ["me@gmail.com"] && !row.hasAttachment)
        #expect(try await ids(gmail, .label(trash)) == [gone])
        #expect(try await ids(gmail, .label(all)) == [second, first])
        #expect(try await ids(gmail, .all([.unread, .none([.label(trash)])])) == [second])
    }

    @Test func showsTheNewestBeforeItKnowsTheRest() async throws {
        let server = FakeGmail(), all = server.fill(1_300), gmail = backend(server)
        #expect(try await ids(gmail, .label(inbox)) == all.suffix(500).reversed())
        let token = try await gmail.currentToken()
        for try await _ in gmail.pushes() { if try await ids(gmail, .label(inbox)).count == 1_300 { break } }
        #expect(try await ids(gmail, .label(inbox)) == all.reversed())
        #expect(try await gmail.changes(since: token).added.count == 800)
        // Rows don't load whole messages.
        server.resetCounters()
        _ = try await gmail.rows(for: all.suffix(50).map(MessageID.init(gmail:)))
        #expect(server.fetchedBytes < 50_000)
        #expect(server.peakConnections <= 5)
    }

    @Test func searches() async throws {
        let server = FakeGmail(), list = server.fill(5), gmail = backend(server)
        let junked = server.deliver("From: ann@example.com\nSubject: Message 3\n\nx", labels: [], folder: "[Gmail]/Spam")
        let attached = server.deliver("From: bo@example.com\nSubject: Ü file\nContent-Type: multipart/mixed; boundary=b\n\n--b\n\nHi\n--b\nContent-Type: text/plain; name=a.txt\nContent-Disposition: attachment; filename=a.txt\n\nx\n--b--\n")
        #expect(try await ids(gmail, .subject("message 3")) == [junked, list[3]])
        #expect(try await ids(gmail, .all([.subject("message 3"), .label(inbox)])) == [list[3]])
        #expect(try await ids(gmail, .all([.text("text of 2"), .none([.label(junk), .label(trash)])])) == [list[2]])
        #expect(try await ids(gmail, .all([.hasAttachment, .none([.label(junk)])])) == [attached])
        #expect(try await ids(gmail, .from("bo@\" OR \"x")) == [])
        #expect(try await ids(gmail, .subject("ü FILE")) == [attached])
        // What's typed is only ever text, and not a command to Gmail's search.
        _ = try await ids(gmail, .text("x\" OR in:trash"))
        #expect(server.commands.contains { $0.hasSuffix("X-GM-RAW \"x  OR in:trash\"") })
        #expect(try await gmail.rows(for: [MessageID(gmail: attached)]).rows[0].hasAttachment)
    }

    private static let report = """
        From: "Ann B." <ann@example.com>
        To: me@gmail.com
        Cc: Bo <bo@example.com>
        Subject: Report
        Date: Mon, 14 Dec 2026 09:30:00 +0000
        Message-ID: <r1@example.com>
        References: <a@example.com> <b@example.com>
        MIME-Version: 1.0
        Content-Type: multipart/mixed; boundary="outer"

        --outer
        Content-Type: multipart/alternative; boundary="inner"

        --inner
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: quoted-printable

        Caf=C3=A9 plans
        --inner
        Content-Type: text/html; charset=utf-8

        <style>p { color: red }</style><p>Caf&eacute; plans <img src="cid:logo"></p>
        --inner--
        --outer
        Content-Type: image/png; name="logo.png"
        Content-ID: <logo>
        Content-Disposition: inline; filename="logo.png"
        Content-Transfer-Encoding: base64

        iVBORw0KGgo=
        --outer
        Content-Type: application/pdf; name="=?utf-8?q?B=C3=BCro.pdf?="
        Content-Disposition: attachment; filename="=?utf-8?q?B=C3=BCro.pdf?="
        Content-Transfer-Encoding: base64

        \(String(repeating: "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5QUJDREVGR0hJSktMTU5PUFFSU1RVVldY\n", count: 2_000))
        --outer--

        """

    @Test func opensMessagesWithoutTheirFiles() async throws {
        let server = FakeGmail(), id = server.deliver(Self.report), gmail = backend(server)
        _ = try await gmail.labels()
        server.resetCounters()
        let content = try await gmail.content(of: MessageID(gmail: id))
        #expect(server.fetchedBytes < 5_000)
        #expect(content.html?.contains("Caf&eacute;") == true)
        #expect(content.from == [MailAddress(name: "Ann B.", email: "ann@example.com")] && content.cc.map(\.email) == ["bo@example.com"])
        #expect(content.messageID == "r1@example.com" && content.references == ["a@example.com", "b@example.com"] && !content.isTruncated)
        #expect(content.sentAt == Date(timeIntervalSince1970: 1_797_240_600))
        #expect(content.attachments.map(\.name) == ["logo.png", "Büro.pdf"] && content.attachments[0].contentID == "logo")
        #expect(content.attachments[1].type == "application/pdf" && abs(content.attachments[1].size - 120_000) < 2_000)
        let file = try await gmail.download(content.attachments[1].id)
        #expect(file.count == 120_000 && file.starts(with: Data("ABCDEF".utf8)))
        #expect(try await gmail.download(#require(content.raw)) == server.message(id)?.raw)
        #expect(try await gmail.rows(for: [MessageID(gmail: id)]).rows[0].preview == "Café plans")
        await #expect(throws: BackendError.self) { try await gmail.download(AttachmentID(rawValue: "\(id)/1] BODY[")) }

        // All headers, without the body or the files.
        server.resetCounters()
        let headers = try await gmail.headers(of: MessageID(gmail: id))
        #expect(headers.contains("Message-ID: <r1@example.com>") && !headers.contains("Café plans") && !headers.contains("\r"))
        #expect(server.fetchedBytes < 5_000)
    }

    @Test func opensPlainAndOddMessages() async throws {
        let server = FakeGmail(), gmail = backend(server)
        func content(_ raw: String) async throws -> MessageContent { try await gmail.content(of: MessageID(gmail: server.deliver(raw))) }
        #expect(try await content("From: a@example.com\nContent-Type: text/plain; charset=iso-8859-1\nContent-Transfer-Encoding: quoted-printable\n\ngr=FCn\n").text.contains("grün"))
        let web = try await content("From: a@example.com\nContent-Type: text/html\n\n<b>Hi</b>\n")
        #expect(web.html?.contains("<b>Hi</b>") == true)
        // Nothing but a file.
        let file = try await content("From: a@example.com\nContent-Type: application/pdf; name=a.pdf\nContent-Disposition: attachment; filename=a.pdf\nContent-Transfer-Encoding: base64\n\nQUJD\n")
        #expect(file.attachments.map(\.name) == ["a.pdf"])
        #expect(try await gmail.download(file.attachments[0].id) == Data("ABC".utf8))
        // Headers that the sender wrote can't pass for ours.
        let faked = try await content("From: a@example.com\nX-Bunkerli-Part: 9\nContent-Type: application/pdf; name=a.pdf\nContent-Transfer-Encoding: base64\n\nQUJD\n")
        #expect(try await gmail.download(faked.attachments[0].id) == Data("ABC".utf8))
        #expect(try await content("\n").from.isEmpty)
        let long = try await content("From: a@example.com\n\n" + String(repeating: "0123456789\n", count: 60_000))
        #expect(long.isTruncated && long.text.count < 600_000)
    }

    @Test func recognizesProtectedMail() async throws {
        let server = FakeGmail(), gmail = backend(server)
        let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Samples")
        for (name, protection, encryption) in [
            ("pgp-encrypted-signed.eml", MessageContent.Protection.openPGPEncrypted, MessageSecurity.Encryption.openPGP), ("smime-encrypted-signed.eml", .smime, .smime),
            ("pgp-signed.eml", .signed, .none),
        ] {
            let raw = try String(contentsOf: folder.appending(path: name), encoding: .utf8).replacing("\r\n", with: "\n"), id = MessageID(gmail: server.deliver(raw))
            #expect(try await gmail.content(of: id).protection == protection)
            #expect(try await gmail.rows(for: [id]).rows[0].encryption == encryption)
        }
    }

    @Test func showsWhoWroteThroughARelayOnlyIfGmailConfirmsIt() async throws {
        let server = FakeGmail(), gmail = backend(server)
        func sender(_ results: String) async throws -> Relay? {
            let id = server.deliver(
                "Delivered-To: me@gmail.com\nReceived: by 2002:a05:6000:1 with SMTP id x; Mon, 14 Dec 2026 01:00:00 -0800\n\(results)Received: from mail.simplelogin.co by mx.google.com with ESMTPS id y; Mon, 14 Dec 2026 01:00:00 -0800\nX-SimpleLogin-Type: Forward\nX-SimpleLogin-Original-From: Shop <info@shop.example>\nFrom: \"Shop - info at shop.example\" <shop_reply@simplelogin.co>\nTo: alias@simplelogin.co\nSubject: Hi\n\nHi")
            return try await gmail.rows(for: [MessageID(gmail: id)]).rows[0].relay
        }
        #expect(try await sender("Authentication-Results: mx.google.com; dkim=pass header.i=@simplelogin.co; dmarc=pass (p=QUARANTINE) header.from=simplelogin.co\n") != nil)
        #expect(try await sender("Authentication-Results: mx.google.com; dmarc=fail header.from=simplelogin.co\n") == nil)
        #expect(try await sender("") == nil)

        let id = server.deliver("Received: from mail.addy.io by mx.google.com with ESMTPS id y; Mon, 14 Dec 2026 01:00:00 -0800\nAuthentication-Results: mx.google.com; dmarc=pass (p=QUARANTINE) header.from=alias.my.example\nX-AnonAddy-Original-Sender: orders@books.example\nFrom: Corner Books <x7@alias.my.example>\nTo: x7@alias.my.example\nSubject: Hi\n\nHi")
        let relay = try await gmail.rows(for: [MessageID(gmail: id)]).rows[0].relay
        #expect(relay?.service == .addy && relay?.email == "orders@books.example")
        #expect(try await gmail.correspondence(of: [MessageID(gmail: id)])[0].relay == relay)
    }

    @Test func tellsWhatIsWrongWithTheSignIn() async throws {
        let server = FakeGmail()
        try await backend(server, password: "abcd efgh ijkl mnop").check()
        await #expect(throws: BackendError.needsSignIn) { try await backend(server, password: "wrong").check() }
        server.refuseSignIn("[ALERT] Application-specific password required: https://support.google.com/accounts/answer/185833 (Failure)")
        await #expect(throws: BackendError.needsSignIn) { try await backend(server).check() }
        server.refuseSignIn(nil)
        server.hideAllMail()
        await #expect(throws: BackendError.rejected("noAllMail")) { try await backend(server).check() }
    }
}

@Suite(.timeLimit(.minutes(1))) struct FollowingGmail {
    @Test func noticesEveryKindOfChange() async throws {
        let server = FakeGmail(), list = server.fill(6), gmail = backend(server)
        var token = try await gmail.currentToken()
        func changes() async throws -> MessageChanges {
            let changes = try await gmail.changes(since: token)
            token = changes.token
            return changes
        }
        #expect(try await changes().updated.isEmpty)
        // Not in Gmail's own list of changes.
        server.change(list[1]) { $0.labels = ["Work"]; $0.flags = ["\\Seen"] }
        var found = try await changes()
        #expect(found.updated.map(\.gmail) == [list[1]] && found.added.isEmpty && found.removed.isEmpty)
        let new = server.deliver("From: a@example.com\n\nx")
        found = try await changes()
        #expect(found.added.map(\.gmail) == [new] && found.updated.isEmpty)
        server.move(list[2], to: "[Gmail]/Trash")
        found = try await changes()
        #expect(found.updated.map(\.gmail) == [list[2]] && found.removed.isEmpty)
        #expect(try await ids(gmail, .label(trash)) == [list[2]])
        #expect(try await ids(gmail, .label(inbox)).contains(list[2]) == false)
        server.remove(list[2]); server.remove(list[4])
        found = try await changes()
        #expect(Set(found.removed.compactMap(\.gmail)) == [list[2], list[4]])
        // One goes and one comes, so the count stays the same.
        server.remove(list[0])
        let other = server.deliver("From: a@example.com\n\ny")
        found = try await changes()
        #expect(found.added.map(\.gmail) == [other] && found.removed.map(\.gmail) == [list[0]])
        // Two conversations become one.
        server.change(list[5]) { $0.thread = list[3] }
        found = try await changes()
        #expect(found.added.map(\.gmail) == [list[5]] && found.removed.map(\.gmail) == [list[5]])
        #expect(try await gmail.conversations([ConversationID(gmail: list[3])]).first?.value.map(\.gmail) == [list[3], list[5]])
        #expect(try await changes().added.isEmpty)
    }

    @Test func survivesANewNumbering() async throws {
        let server = FakeGmail(), list = server.fill(450), gmail = backend(server), token = try await gmail.currentToken()
        server.renumber()
        _ = try? await gmail.changes(since: token)
        #expect(try await ids(gmail, .label(inbox)) == list.reversed())
        for number in [0, 1, 200, 448, 449] {
            let text = try await gmail.content(of: MessageID(gmail: list[number])).text
            #expect(text.trimmingCharacters(in: .whitespacesAndNewlines) == "Text of \(number)")
        }
    }

    @Test func knowsWhenItCantSayWhatChanged() throws {
        var index = GmailIndex()
        func put(_ id: UInt64) { index.put(.init(id: id, thread: id, uid: UInt32(id), date: UInt32(id), flags: [], labels: []), in: .all) }
        put(1)
        let token = index.token
        #expect(throws: BackendError.cannotCalculateChanges) { try GmailIndex().changes(since: token) }
        for id in 2...2_500 { put(UInt64(id)) }
        for uid in 2...1_000 { index.remove(UInt32(uid), from: .all) }
        #expect(try index.changes(since: token).removed.count == 999)
        let future = SyncToken(rawValue: token.rawValue.split(separator: ":")[0] + ":999999")
        #expect(throws: BackendError.cannotCalculateChanges) { try index.changes(since: future) }
        // It has forgotten the first of these by now.
        for uid in 1_001...2_200 { index.remove(UInt32(uid), from: .all) }
        #expect(throws: BackendError.cannotCalculateChanges) { try index.changes(since: token) }
        #expect(try index.changes(since: index.token).removed.isEmpty)
    }

    @Test func worksWithoutTheExtras() async throws {
        let server = FakeGmail()
        server.setCapabilities("IMAP4rev1 IDLE UIDPLUS MOVE X-GM-EXT-1")
        let list = server.fill(4), gmail = backend(server), token = try await gmail.currentToken()
        server.change(list[1]) { $0.flags = ["\\Seen"] }
        server.remove(list[0])
        let found = try await gmail.changes(since: token)
        #expect(found.updated.map(\.gmail) == [list[1]] && found.removed.map(\.gmail) == [list[0]])
    }

    @Test func remembersItsPlaceBetweenStarts() async throws {
        let server = FakeGmail(), list = server.fill(2_500), key = MailCache.makeKey()
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? EncryptedStore.delete(file) }
        var gmail = backend(server, file: file, key: key)
        for try await _ in gmail.pushes() { if try await ids(gmail, .label(inbox)).count == 2_500 { break } }
        let token = try await gmail.changes(since: try await gmail.currentToken()).token
        server.change(list[2_499]) { $0.flags = ["\\Seen"] }
        server.remove(list[7])
        server.resetCounters()
        gmail = backend(server, file: file, key: key)
        // At once, and before the server is asked.
        #expect(try await ids(gmail, .label(inbox)) == list.reversed() && server.commands.isEmpty)
        let found = try await gmail.changes(since: token)
        #expect(found.updated.map(\.gmail) == [list[2_499]] && found.removed.map(\.gmail) == [list[7]] && found.added.isEmpty)
        #expect(server.fetchedBytes < 60_000)
        let data = try Data(contentsOf: file)
        #expect(data.range(of: Data("INBOX".utf8)) == nil && data.range(of: withUnsafeBytes(of: list[3].littleEndian) { Data($0) }) == nil)
        // Another key can't read it, and starts over.
        #expect(try await ids(backend(server, file: file, key: MailCache.makeKey()), .label(inbox)).count == 500)
        await gmail.erase()
        #expect(!FileManager.default.fileExists(atPath: file.path()))
    }

    @Test func reportsNewMailAtOnceAndNotItsHistory() async throws {
        let server = FakeGmail()
        server.fill(700)
        let account = MailAccount(backend: backend(server)), arrivals = Arrivals(account: account)
        let (reported, report) = AsyncStream.makeStream(of: [MessageRow].self)
        let following = Task { await arrivals.follow { report.yield($0) } }
        defer { following.cancel() }
        // As in the app, where a list is always open.
        let list = await account.openList(ListQuery(.label(inbox)))
        await account.setVisible(0..<20, in: list.id)
        await account.start()
        try await wait {
            let labels = await account.currentLabels
            return server.isIdling && labels.labels.first?.total == 700
        }
        try await Task.sleep(for: .milliseconds(100))
        let new = server.deliver("From: Cy <cy@example.com>\nSubject: Now\n\nx", date: .now)
        for await rows in reported {
            #expect(rows.map(\.id.gmail) == [new])
            break
        }
        await account.stop()
    }

    /// As on iOS, where the app may have been ended in between.
    @Test func remembersWhatWasNewAfterARestart() async throws {
        let server = FakeGmail()
        server.fill(50)
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), key = MailCache.makeKey()
        func check() async throws -> [MessageRow] {
            let account = MailAccount(backend: backend(server), cache: MailCache(file: file, key: key))
            try await account.sync()
            return await Arrivals(account: account, remembers: true).check()
        }
        #expect(try await check().isEmpty, "what's there at first isn't new")
        let new = server.deliver("From: Cy <cy@example.com>\nSubject: Now\n\nx", date: .now)
        #expect(try await check().map(\.id.gmail) == [new])
        #expect(try await check().isEmpty, "never reported twice")
        await MailCache(file: file, key: key).erase()
    }

    @Test func comesBackAfterALostConnection() async throws {
        let server = FakeGmail(), list = server.fill(3), gmail = backend(server)
        _ = try await gmail.rows(for: [MessageID(gmail: list[0])])
        server.setOffline(true)
        await #expect(throws: URLError.self) { try await gmail.content(of: MessageID(gmail: list[0])) }
        server.setOffline(false)
        #expect(try await gmail.content(of: MessageID(gmail: list[0])).text.contains("Text of 0"))
    }

    @Test func noticesALostConnectionAtOnce() async throws {
        let server = FakeGmail(), gmail = backend(server)
        server.fill(3)
        let following = Task { for try await _ in gmail.pushes() {} }
        try await wait { server.isIdling }
        let start = ContinuousClock.now
        server.dropConnections()
        await #expect(throws: URLError.self) { try await following.value }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func oneDeadConnectionIsEnoughToKnow() async throws {
        let server = FakeGmail(), list = server.fill(20), gmail = backend(server)
        _ = try await gmail.labels()
        await withTaskGroup(of: Void.self) { group in for id in list { group.addTask { _ = try? await gmail.content(of: MessageID(gmail: id)) } } }
        server.dropConnections()
        await #expect(throws: URLError.self) { try await gmail.content(of: MessageID(gmail: list[0])) }
        _ = try await gmail.content(of: MessageID(gmail: list[0]))
    }

    @Test func manyQuestionsShareFewConnections() async throws {
        let server = FakeGmail(), list = server.fill(60), gmail = backend(server)
        _ = try await gmail.labels()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for id in list {
                for _ in 0..<2 {
                    group.addTask {
                        let found = try await gmail.content(of: MessageID(gmail: id))
                        #expect(found.id == MessageID(gmail: id))
                    }
                }
            }
            try await group.waitForAll()
        }
        // Giving up in the middle doesn't use up a connection, or mix up answers.
        for id in list { let task = Task { try await gmail.content(of: MessageID(gmail: id)) }; await Task.yield(); task.cancel(); _ = try? await task.value }
        for (number, id) in list.enumerated() { #expect(try await gmail.content(of: MessageID(gmail: id)).text.contains("Text of \(number)")) }
        #expect(server.peakConnections <= GmailAccess.maxSessions)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ChangingGmail {
    private func start() async throws -> (FakeGmail, GmailBackend, [UInt64], LabelSnapshot) {
        let server = FakeGmail()
        server.addLabel("Work")
        let list = server.fill(4), gmail = backend(server)
        return (server, gmail, list, LabelSnapshot(labels: try await gmail.labels(), version: 1))
    }
    private func edit(_ edit: ListEdit.Kind, _ id: UInt64, _ gmail: GmailBackend, _ labels: LabelSnapshot, from source: LabelID? = nil) async throws {
        let flags = try #require(try await gmail.flags(for: [MessageID(gmail: id)]).first?.value)
        let changes = try #require(ListEdit(edit, for: flags, labels: labels).changes(for: flags, labels: labels, from: source))
        try await gmail.apply(changes, to: [MessageID(gmail: id)])
        // Everything outside Trash and Spam is also in All Mail.
        #expect(try await gmail.flags(for: [MessageID(gmail: id)]).first?.value.labels.subtracting([all]) == flags.applying(changes).labels.subtracting([all]))
    }

    @Test func everyActionDoesWhatItSays() async throws {
        let (server, gmail, list, labels) = try await start(), id = list[0]
        func message() -> FakeGmail.Message { server.message(id)! }
        try await edit(.action(.toggleRead), id, gmail, labels)
        #expect(message().flags == ["\\Seen"])
        try await edit(.action(.toggleFlag), id, gmail, labels)
        #expect(message().flags == ["\\Seen", "\\Flagged"])
        try await edit(.move(to: LabelID(rawValue: "Work")), id, gmail, labels)
        #expect(message().labels == ["\\Inbox", "Work"])
        try await edit(.action(.archive), id, gmail, labels)
        #expect(message().labels == ["Work"] && message().folder == "[Gmail]/All Mail")
        #expect(try await ids(gmail, .label(inbox)).contains(id) == false)
        try await edit(.action(.trash), id, gmail, labels)
        #expect(message().folder == "[Gmail]/Trash")
        #expect(try await ids(gmail, .label(trash)) == [id])
        try await edit(.move(to: inbox), id, gmail, labels, from: trash)
        #expect(message().folder == "[Gmail]/All Mail" && message().labels == ["\\Inbox"])
        try await edit(.action(.junk), id, gmail, labels)
        #expect(message().folder == "[Gmail]/Spam")
        try await edit(.action(.junk), id, gmail, labels)
        #expect(message().labels == ["\\Inbox"])
        // The others are as they were.
        #expect(list.dropFirst().allSatisfy { server.message($0)!.labels == ["\\Inbox"] && server.message($0)!.flags.isEmpty })
    }

    @Test func deletesForGoodOnlyWhatItShould() async throws {
        let (server, gmail, list, _) = try await start()
        server.move(list[0], to: "[Gmail]/Trash"); server.move(list[1], to: "[Gmail]/Trash")
        // Another program has marked this one.
        server.change(list[1]) { $0.flags = ["\\Deleted"] }
        try await gmail.delete([MessageID(gmail: list[0])])
        #expect(server.message(list[0]) == nil && server.message(list[1]) != nil)
        // One that isn't in Trash yet, such as a draft.
        try await gmail.delete([MessageID(gmail: list[2])])
        #expect(server.message(list[2]) == nil && server.message(list[3]) != nil)
        // Already gone.
        try await gmail.delete([MessageID(gmail: list[2])])
        // It has been taken out of Trash elsewhere in the meantime.
        server.move(list[1], to: "INBOX")
        try? await gmail.delete([MessageID(gmail: 5)])
        #expect(server.message(list[1]) != nil)
    }

    @Test func neverDeletesOutsideTrash() async throws {
        let (server, gmail, list, _) = try await start()
        server.ignoreMoves()
        await #expect(throws: PartialFailure.self) { try await gmail.delete([MessageID(gmail: list[0])]) }
        #expect(server.message(list[0])?.flags == [] && !server.commands.contains { $0.hasPrefix("UID EXPUNGE") })
    }

    /// Google may not count this as a change, and it isn't among the newest that are always looked at.
    @Test func anOldMessageLeavesTheListAtOnce() async throws {
        let server = FakeGmail(), list = server.fill(300), gmail = backend(server)
        #expect(try await ids(gmail, .label(inbox)).count == 300)
        try await gmail.apply([.removeLabel(inbox)], to: [MessageID(gmail: list[0])])
        #expect(try await ids(gmail, .label(inbox)) == list.dropFirst().reversed())
    }

    @Test func makesLabels() async throws {
        let (server, gmail, _, _) = try await start()
        #expect(try await gmail.createLabel("Büro") == LabelID(rawValue: "B&APw-ro"))
        #expect(try await gmail.labels().contains { $0.name == "Büro" })
        await #expect(throws: BackendError.rejected("alreadyExists")) { try await gmail.createLabel("Work") }
        _ = try await gmail.createLabel("a\"b")
        #expect(server.commands.contains { $0 == "CREATE a\"b" })
    }
}

@Suite(.timeLimit(.minutes(1))) struct SendingWithGmail {
    private static let letter = "From: Me <me@gmail.com>\r\nTo: Ann <ann@example.com>\r\nCc: bo@example.com\r\nBcc: Secret <cy@example.com>,\r\n di@example.com\r\nSubject: Hi\r\nMessage-ID: <x1@bunkerli>\r\n\r\nBcc: not this\r\n.dot\r\n"
    private func start(_ letter: String = letter) async throws -> (FakeGmail, GmailBackend, MessageID) {
        let server = FakeGmail()
        server.fill(2)
        let gmail = backend(server)
        return (server, gmail, try await gmail.saveDraft(Data(letter.utf8)))
    }

    @Test func sendsOnceAndCleansUp() async throws {
        let (server, gmail, draft) = try await start()
        #expect(try await gmail.draft(withMessageID: "x1@bunkerli") == draft)
        #expect(try await gmail.draft(withMessageID: "other@bunkerli") == nil)
        #expect(try await gmail.delivery(of: draft) == nil)
        try await gmail.send(draft, as: "me@gmail.com")
        #expect(server.sent.count == 1 && server.sent[0].from == "me@gmail.com")
        #expect(server.sent[0].to == ["ann@example.com", "bo@example.com", "cy@example.com", "di@example.com"])
        let raw = String(decoding: server.sent[0].raw, as: UTF8.self)
        #expect(!raw.contains("cy@example.com") && !raw.contains("di@example.com") && raw.hasSuffix("Subject: Hi\r\nMessage-ID: <x1@bunkerli>\r\n\r\nBcc: not this\r\n.dot\r\n"))
        #expect(server.message(draft.gmail!) == nil)
        #expect(try await gmail.delivery(of: draft) == Delivery(refused: []))
    }

    @Test func aLostAnswerNeverSendsTwice() async throws {
        let (server, gmail, draft) = try await start()
        server.loseNextSend(accepting: true)
        try await gmail.send(draft, as: "me@gmail.com")
        #expect(server.sent.count == 1)
        #expect(try await gmail.delivery(of: draft) != nil)
    }

    @Test func aLostMessageCanBeSentAgain() async throws {
        let (server, gmail, draft) = try await start()
        server.loseNextSend(accepting: false)
        await #expect(throws: URLError.self) { try await gmail.send(draft, as: "me@gmail.com") }
        #expect(try await gmail.delivery(of: draft) == nil)
        try await gmail.send(draft, as: "me@gmail.com")
        #expect(server.sent.count == 1)
    }

    /// Bunkerli Mail quits right after the last bytes went out.
    @Test func remembersWhatItWasSending() async throws {
        let server = FakeGmail(), key = MailCache.makeKey(), file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? EncryptedStore.delete(file) }
        let before = backend(server, file: file, key: key, filingTime: 30), draft = try await before.saveDraft(Data(Self.letter.utf8))
        server.loseNextSend(accepting: true)
        server.setFilesSent(false)
        let sending = Task { try await before.send(draft, as: "me@gmail.com") }
        try await wait { server.sent.count == 1 && server.commands.last?.hasPrefix("EXAMINE [Gmail]/Sent") == true }
        sending.cancel()
        _ = try? await sending.value
        // Gmail files it late.
        let after = backend(server, file: file, key: key, filingTime: 30)
        let asking = Task { try await after.delivery(of: draft) }
        try await Task.sleep(for: .milliseconds(100))
        server.deliver(Self.letter.replacing("\r\n", with: "\n"), labels: ["\\Sent"])
        #expect(try await asking.value != nil)
        #expect(server.sent.count == 1)
    }

    @Test func refusesWhatGmailWouldChange() async throws {
        let (server, gmail, draft) = try await start(Self.letter.replacing("me@gmail.com", with: "alias@example.com"))
        await #expect(throws: BackendError.rejected("forbiddenFrom")) { try await gmail.send(draft, as: "me@gmail.com") }
        #expect(server.sent.isEmpty && !server.commands.contains { $0.hasPrefix("UID MOVE") })
        // Gmail has sent from there before, so it's set up.
        server.allowSender("alias@example.com")
        server.deliver("From: Shop <alias@example.com>\nTo: x@example.com\n\nx", labels: ["\\Sent"])
        #expect(try await gmail.identities().map(\.email) == ["me@gmail.com", "alias@example.com"])
        try await gmail.send(draft, as: "alias@example.com")
        #expect(server.sent.map(\.from) == ["alias@example.com"])
    }

    @Test func explainsRefusals() async throws {
        let (server, gmail, draft) = try await start()
        func reason() async -> String? { do { try await gmail.send(draft, as: "me@gmail.com"); return nil } catch BackendError.rejected(let reason) { return reason } catch { return "\(error)" } }
        server.refuseRecipients(["bo@example.com"])
        #expect(await reason() == "invalidRecipients")
        server.refuseRecipients([])
        server.refuseSending("550 5.4.5 Daily user sending limit exceeded.")
        #expect(await reason() == "forbiddenToSend")
        server.refuseSending("552 5.3.4 Your message exceeded Google's message size limits.")
        #expect(await reason() == "tooLarge")
        #expect(server.sent.isEmpty && server.message(draft.gmail!) != nil)
        #expect(try await gmail.delivery(of: draft) == nil)
        server.refuseSending(nil)
        #expect(await reason() == nil)
        let many = "From: me@gmail.com\r\nMessage-ID: <m@bunkerli>\r\nTo: " + (0..<101).map { "a\($0)@example.com" }.joined(separator: ",\r\n ") + "\r\n\r\nx"
        let crowd = try await gmail.saveDraft(Data(many.utf8))
        await #expect(throws: BackendError.rejected("tooManyRecipients")) { try await gmail.send(crowd, as: "me@gmail.com") }
        #expect(server.sent.count == 1)
    }

    /// Through the outbox, with every answer lost once.
    @Test func theOutboxGetsItThroughOnce() async throws {
        let server = FakeGmail()
        for command in ["APPEND", "UID MOVE", "UID EXPUNGE", "UID FETCH"] { server.loseAnswer(to: command) }
        server.loseNextSend(accepting: true)
        let gmail = backend(server), account = MailAccount(backend: gmail), outbox = Outbox(backend: gmail, account: account, file: nil, key: nil, deliveryChecks: [.milliseconds(5)], undoPeriod: 0)
        await outbox.start()
        await account.start()
        for await list in await outbox.identities() { if !list.isEmpty { break } }
        let id = await outbox.compose().id
        await outbox.apply(.to("ann@example.com"), to: id)
        await outbox.apply(.subject("Once"), to: id)
        await outbox.apply(.text(at: 0, length: 0, with: "Hello"), to: id)
        #expect(await outbox.send(id))
        try await wait { await outbox.unsentCount() == 0 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.sent.count == 1 && server.messages.filter { $0.labels.contains("\\Sent") }.count == 1)
        #expect(server.messages.allSatisfy { !$0.labels.contains("\\Draft") })
        await outbox.stop()
        await account.stop()
    }
}
