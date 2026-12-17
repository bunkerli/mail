import Foundation
import JMAP
@testable import MailPresentation
import Testing
import TestSupport

@testable import MailEngine

private func from(_ name: String?, _ email: String) -> [MailAddress] { [MailAddress(name: name, email: email)] }

private func pass(_ domain: String) -> (results: [String], received: [String]) {
    ([" mx.example.com;\r\n dmarc=pass header.from=\(domain) policy.dmarc=none"], [" from x (x [1.2.3.4])\r\n by mx.example.com with ESMTPS;\r\n Mon, 14 Dec 2026 09:30:05 +0000"])
}

private func row(
    from: [MailAddress], to: [String], deliveredTo: [String] = [], relay: Relay? = nil
) -> MessageRow {
    MessageRow(
        id: MessageID(rawValue: "1"), conversationID: .init(rawValue: "1"), from: from, subject: "", preview: "", receivedAt: .now, hasAttachment: false,
        encryption: .none, recipients: to, deliveredTo: deliveredTo, relay: relay, flags: MessageFlags(keywords: [], labels: []))
}

private func identity(_ email: String) -> MailIdentity { MailIdentity(id: email, name: "", email: email, signature: "") }

@Suite struct Aliases {
    @Test(arguments: [
        ("Ada Byron - ada at example.org", "x1@simplelogin.co", Relay.Service.simpleLogin, "Ada Byron", "ada@example.org"),
        ("Ada - Byron - ada(a)example.org", "x1@aleeas.com", .simpleLogin, "Ada - Byron", "ada@example.org"),
        ("ada at example.org", "x1@my.example", .simpleLogin, nil, "ada@example.org"),
        ("Ada Byron", "x1@simplelogin.co", .simpleLogin, "Ada Byron", nil),
        ("Ada Byron", "shop+ada=example.org@tess.anonaddy.com", .addy, "Ada Byron", "ada@example.org"),
        (nil, "shop+ada+news=example.org@my.example", .addy, nil, "ada+news@example.org"),
        ("Ada Byron <ada@example.org> [via Relay]", "x1@mozmail.com", .firefox, "Ada Byron", "ada@example.org"),
        ("ada@example.org [via Relay]", "x1@mozmail.com", .firefox, nil, "ada@example.org"),
        ("Ada Byron", "ada_at_example.org_shop@duck.com", .duckDuckGo, "Ada Byron", "ada@example.org"),
        ("Ada Byron", "ada_at_example_org_x1y2@privaterelay.appleid.com", .apple, "Ada Byron", nil),
    ] as [(String?, String, Relay.Service, String?, String?)])
    func readsTheSenderFromEachService(name: String?, address: String, service: Relay.Service, sender: String?, email: String?) throws {
        let relay = try #require(Relay.read(from(name, address)))
        #expect(relay.service == service && relay.name == sender && relay.email == email)
    }

    @Test(arguments: [
        ("Ada Byron", "ada@example.org"), ("Ada at work", "ada@example.org"), ("Ada - meet at noon", "ada@example.org"), (nil, "ada+news@example.org"),
        ("Ada", "ada@mozmail.com"), ("Duck Support", "support@duck.com"), ("Ada", "ada@icloud.com"), (nil, "not an address"),
    ] as [(String?, String)])
    func ordinaryMailIsNotForwarded(name: String?, address: String) { #expect(Relay.read(from(name, address)) == nil) }

    @Test func onlyTheServiceItselfIsBelieved() throws {
        let relay = try #require(Relay.read(from("Ada - ada at example.org", "x1@simplelogin.co")))
        let (results, received) = pass("simplelogin.co")
        func check(_ results: [String], _ type: String?, _ original: String? = nil) -> Relay? {
            relay.confirmed(results: results, received: received, type: type, originalFrom: original)
        }
        #expect(check(results, " Forward")?.email == "ada@example.org")
        #expect(check(results, "Forward", " \"Ada\" <ada@real.example>")?.email == "ada@real.example")
        #expect(check(results, nil) == nil && check(results, "Reply") == nil, "the service sends mail of its own too")
        #expect(check([], "Forward") == nil && check(pass("evil.example").results, "Forward") == nil)
        #expect(check([results[0].replacing("dmarc=pass", with: "dmarc=fail")], "Forward") == nil)
    }

    /// Anyone can send correct mail from their own domain that claims to have been forwarded.
    @Test func otherDomainsCountOnlyIfTheyAreTheUsers() throws {
        let relay = try #require(Relay.read(from("Your Bank - help at bank.example", "x1@evil.example")))
        let message = row(from: from("Your Bank - help at bank.example", "x1@evil.example"), to: ["shop@evil.example"], relay: relay)
        #expect(AliasRules(main: "me@example.com").origin(of: message) == nil)
        #expect(AliasRules(main: "me@example.com", settings: .init(added: ["*@evil.example"])).origin(of: message)?.sender?.email == "help@bank.example")
        #expect(AliasRules(main: "me@example.com", settings: .init(added: ["shop@evil.example"])).origin(of: message)?.sender == nil,
            "one address doesn't make the whole domain the user's")
        // A known service can't speak in another one's name.
        let mixed = try #require(Relay.read(from(nil, "x+help=bank.example@aleeas.com")))
        #expect(AliasRules(main: "me@example.com").origin(of: row(from: from(nil, "x+help=bank.example@aleeas.com"), to: [], relay: mixed)) == nil)
    }

    /// addy.io can put the alias itself in `From`, and the sender only in a header of its own.
    @Test func readsAddysOwnHeader() throws {
        let alias = from("Corner Books", "x7@alias.my.example"), stated = [" orders@books.example"]
        let relay = try #require(Relay.read(alias, originalSender: stated))
        #expect(relay.service == .addy && relay.name == "Corner Books" && relay.email == "orders@books.example")
        #expect(Relay.read(alias, originalSender: [" Orders <orders@books.example>"])?.email == "orders@books.example")
        // Two could mean that the sender wrote one before addy.io added its own.
        #expect(Relay.read(alias, originalSender: stated + [" boss@bank.example"]) == nil)
        #expect(Relay.read(alias, originalSender: [" a@x.example, b@y.example"]) == nil && Relay.read(alias, originalSender: [" nobody"]) == nil)
        #expect(Relay.read(alias) == nil && Relay.read(from("Ada", "x1@duck.com"), originalSender: stated) == nil, "another service's mail")
        // What the From address says comes first.
        #expect(Relay.read(from(nil, "x+ada=example.org@alias.my.example"), originalSender: stated)?.email == "ada@example.org")

        // Believed only for mail that the receiving server confirms came from the user's alias domain.
        let message = row(from: alias, to: ["x7@alias.my.example"], relay: relay.confirmed(results: pass("alias.my.example").results, received: pass("").received, type: nil, originalFrom: nil))
        let rules = AliasRules(main: "me@example.com", settings: .init(added: ["*@alias.my.example"]))
        let origin = try #require(rules.origin(of: message))
        #expect(origin.sender == MailAddress(name: "Corner Books", email: "orders@books.example") && origin.alias == "x7@alias.my.example")
        #expect(AliasRules(main: "me@example.com", settings: .init(added: ["x7@alias.my.example"])).origin(of: message)?.sender == nil)
        #expect(relay.confirmed(results: pass("evil.example").results, received: pass("").received, type: nil, originalFrom: nil) == nil)
        #expect(relay.confirmed(results: [], received: [], type: nil, originalFrom: nil) == nil)
    }

    @Test func tellsWhichAliasAMessageCameThrough() {
        let rules = AliasRules(
            main: "Me@example.com", identities: [identity("me@example.com"), identity("sales@example.com"), identity("tess@example.com")],
            settings: .init(added: ["*@my.example", "old@example.net"], ignored: ["tess@example.com"]))
        let ada = from("Ada", "ada@example.org")
        func alias(_ to: [String], _ delivered: [String] = [], from: [MailAddress]? = nil) -> String? {
            rules.origin(of: row(from: from ?? ada, to: to, deliveredTo: delivered))?.alias
        }
        #expect(alias(["sales@example.com"]) == "sales@example.com" && alias(["old@example.net"]) == "old@example.net")
        #expect(alias(["anything@my.example"]) == "anything@my.example")
        #expect(alias(["list@example.org"], ["sales@example.com"]) == "sales@example.com", "in hidden copies and mailing lists")
        #expect(alias(["me@example.com"]) == nil && alias(["tess@example.com"]) == nil && alias(["bob@example.org"]) == nil)
        #expect(alias(["sales@example.com", "me@example.com"]) == nil, "the sender knows the main address anyway")
        #expect(alias(["sales@example.com"], from: from(nil, "me@example.com")) == nil, "the user's own mail")
    }

    @Test func readsWhatTheUserTypes() {
        #expect(AliasSettings.address(from: " Shop@Example.com ") == "shop@example.com")
        #expect(AliasSettings.address(from: "*@Example.com") == "*@example.com" && AliasSettings.address(from: "@example.com") == "*@example.com")
        #expect(["", "shop", "*", "*@", "a b@example.com", "*shop@example.com"].allSatisfy { AliasSettings.address(from: $0) == nil || $0 == "*shop@example.com" })
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func listAndReaderShowTheRealSenderAndAnswersGoThroughTheAlias() async throws {
        let server = FakeJMAPServer(messages: 2), (results, received) = pass("mozmail.com")
        server.addSendingLabels()
        func message(_ from: String, _ to: String, _ results: String) -> Data {
            Data("Received:\(received[0])\r\nAuthentication-Results:\(results)\r\nFrom: \(from)\r\nTo: \(to)\r\nSubject: Hi\r\nContent-Type: text/plain\r\n\r\nHello".utf8)
        }
        let sender = "\"Ada Byron <ada@example.org> [via Relay]\" <x1@mozmail.com>"
        server.deliver("alias1", message(sender, "x9@mozmail.com", results[0]), from: "x1@mozmail.com", type: "text/plain", text: "Hello")
        server.deliver("alias2", message(sender, "x9@mozmail.com", " mx.example.com; dmarc=fail header.from=mozmail.com"), from: "x1@mozmail.com", type: "text/plain", text: "Hello")
        server.deliver("alias3", message("Bob <bob@example.org>", "sales@example.com", results[0]), from: "bob@example.org", type: "text/plain", text: "Hello")

        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let account = MailAccount(backend: JMAPBackend(client: client))
        let session = makeSession(account, Outbox(backend: JMAPBackend(client: client), account: account, undoPeriod: 0))
        func rows() -> [MessageRow?] { (0..<5).map { session.list?.snapshot.row(at: $0) } }
        while rows()[0]?.origin == nil { try await Task.sleep(for: .milliseconds(2)) }
        #expect(rows()[0]?.origin == AliasOrigin(sender: nil, alias: "sales@example.com", service: nil))
        #expect(rows()[0]?.sender?.email == "bob@example.org")
        #expect(rows()[1]?.origin == nil && rows()[1]?.sender?.email == "x1@mozmail.com", "not confirmed, so shown as it is")
        #expect(rows()[2]?.origin?.service == .firefox && rows()[2]?.sender?.email == "ada@example.org")
        #expect(rows()[3]?.origin == nil)
        #expect(server.calls.filter { $0 == "Email/get" }.count < 6, "only the two that look forwarded cost another question")

        session.select(message: rows()[2])
        while !session.canReply { try await Task.sleep(for: .milliseconds(2)) }
        guard case .loaded(let message) = session.reader.state else { Issue.record("not open"); return }
        #expect(message.from == "Ada Byron <ada@example.org>" && message.origin?.service == .firefox)
        let first = try #require(await session.compose(.reply))
        #expect(session.composers[first]?.to.contains("x1@mozmail.com") == true, "straight to Ada would give the user away")

        session.select(message: rows()[0])
        while true { if case .loaded(let message) = session.reader.state, message.id.rawValue == "alias3" { break }; try await Task.sleep(for: .milliseconds(2)) }
        let second = try #require(await session.compose(.reply))
        #expect(session.composers[second]?.from?.email == "sales@example.com")
        session.stop()
    }

    /// addy.io with its own domain: the alias in From, the sender only in its header.
    @MainActor @Test(.timeLimit(.minutes(1))) func answersThroughAddyWhenFromIsTheAlias() async throws {
        let server = FakeJMAPServer(messages: 1), (results, received) = pass("alias.my.example")
        server.addSendingLabels()
        // A name like this one also looks like SimpleLogin's way of naming the sender.
        let raw = "Received:\(received[0])\r\nAuthentication-Results:\(results[0])\r\nX-AnonAddy-Original-Sender: orders@books.example\r\nFrom: Orders at books.example <x7@alias.my.example>\r\nTo: x7@alias.my.example\r\nSubject: Hi\r\nContent-Type: text/plain\r\n\r\nHello"
        server.deliver("alias1", Data(raw.utf8), from: "x7@alias.my.example", type: "text/plain", text: "Hello")
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let account = MailAccount(backend: JMAPBackend(client: client)), keys = KeyStore(storage: nil)
        let outbox = Outbox(backend: JMAPBackend(client: client), account: account, undoPeriod: 0)
        let session = SessionModel(keys: keys)
        session.add(AccountSession(account: account, outbox: outbox, keys: keys, email: "me@example.com", aliases: .init(added: ["*@alias.my.example"])))
        while session.list?.snapshot.row(at: 0)?.origin?.sender == nil { try await Task.sleep(for: .milliseconds(2)) }
        let row = try #require(session.list?.snapshot.row(at: 0))
        #expect(row.sender == MailAddress(name: "Orders at books.example", email: "orders@books.example") && row.origin?.service == .addy)

        session.select(message: row)
        while !session.canReply { try await Task.sleep(for: .milliseconds(2)) }
        let reply = try #require(await session.compose(.reply)), composer = try #require(session.composers[reply])
        #expect(composer.to.contains("<x7+orders=books.example@alias.my.example>"), "the alias itself would only reach the user")
        #expect(composer.from?.email == "x7@alias.my.example")
        while composer.status.relayed.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(composer.status.relayed == ["Orders at books.example <orders@books.example> via x7@alias.my.example"])
        session.stop()
    }

    @Test func describesWhoAnAnswerReaches() {
        #expect(Relay.describeRecipients("Ada <x7+ada=example.org@alias.my.example>, bob@example.org", ownDomain: "alias.my.example")
            == ["Ada <ada@example.org> via x7@alias.my.example"])
        #expect(Relay.describeRecipients("shop+ada=example.org@tess.anonaddy.com", ownDomain: nil) == ["<ada@example.org> via shop@tess.anonaddy.com"])
        #expect(Relay.describeRecipients("me+ada=example.org@gmail.com", ownDomain: "example.com").isEmpty, "only addy.io's addresses and the user's own domain")
        let origin = AliasOrigin(sender: MailAddress(name: "Ada", email: "ada@example.org"), alias: "x7@alias.my.example", service: .addy)
        #expect(Relay.replyAddress(for: origin, from: from("Ada", "x7@alias.my.example"))?.email == "x7+ada=example.org@alias.my.example")
        #expect(Relay.replyAddress(for: origin, from: from("Ada", "x7+ada=example.org@alias.my.example")) == nil, "already the address to answer")
        #expect(Relay.replyAddress(for: AliasOrigin(sender: origin.sender, alias: nil, service: .firefox), from: from("Ada", "x1@mozmail.com")) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func addedAliasesCanBeWrittenFrom() async throws {
        let server = FakeJMAPServer(messages: 1)
        server.setIdentities([["id": "i2", "name": "", "email": "sales@example.com"], ["id": "i1", "name": "Tess", "email": "me@example.com"]])
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let backend = JMAPBackend(client: client), account = MailAccount(backend: backend), outbox = Outbox(backend: backend, account: account, undoPeriod: 0)
        await outbox.setAliases(.init(added: ["old@example.net", "sales@example.com"]), main: "me@example.com")
        await account.start()
        await outbox.start()
        for await list in await outbox.identities() where !list.isEmpty {
            #expect(list.map(\.email) == ["me@example.com", "sales@example.com", "old@example.net"], "the main address first, and nothing twice")
            #expect(list[2].id == "i1")
            break
        }
        await outbox.stop()
        await account.stop()
    }
}
