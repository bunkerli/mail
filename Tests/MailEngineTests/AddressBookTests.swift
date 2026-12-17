import Foundation
import JMAP
import Testing
import TestSupport

@testable import MailEngine
@testable import MailPresentation

nonisolated(nonsending) private func wait(until condition: () async -> Bool) async throws {
    while await !condition() { try await Task.sleep(for: .milliseconds(2)) }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct KnownAddresses {
    let server = FakeJMAPServer(messages: 0)
    private static let confirmed = "Received: from mx.example.com (mail.example.net) by mx.example.com; now\r\n"

    /// `date` is the day in December.
    private func mail(_ id: String, _ from: String, _ to: String, cc: String = "", sent: Bool = false, day: Int = 10, results: String = "") {
        let raw = "\(Self.confirmed)\(results)From: \(from)\r\nTo: \(to)\r\nCc: \(cc)\r\nSubject: Hi\r\nContent-Type: text/plain\r\n\r\nHello"
        server.deliver("alias" + id, Data(raw.utf8), from: from, type: "text/plain", text: "Hello", receivedAt: "2026-12-\(day < 10 ? "0" : "")\(day)T09:30:05Z")
        server.setMailboxes("alias" + id, [sent ? "sent" : "inbox"])
    }

    private func start(aliases: AliasSettings = .init()) async throws -> SessionModel {
        server.addSendingLabels()
        server.setIdentities([["id": "i1", "name": "Me", "email": "me@example.com"], ["id": "i2", "name": "Shop", "email": "sales@example.com"]])
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        let account = MailAccount(backend: JMAPBackend(client: client)), keys = KeyStore(storage: nil)
        let session = SessionModel(keys: keys), outbox = Outbox(backend: JMAPBackend(client: client), account: account, undoPeriod: 0)
        session.add(AccountSession(account: account, outbox: outbox, keys: keys, email: "me@example.com", aliases: aliases))
        try await wait { await account.aliasRules.isUser("sales@example.com") && session.accounts[0].identities.count >= 2 }
        await session.accounts[0].addressBook.refresh()
        return session
    }
    private func find(_ text: String, in session: SessionModel) async -> [AddressSuggestion] {
        await AddressBook.suggestions(for: text, in: session.accounts.map(\.addressBook))
    }
    private func compose(_ session: SessionModel) async throws -> ComposeModel {
        let id = try #require(await session.compose()), model = try #require(session.composers[id])
        try await wait { model.from != nil }
        return model
    }

    @Test func findsPeopleByNameAndAddress() async throws {
        mail("1", "me@example.com", "\"Byron; Ada\" <ada@example.org>", cc: "Zoë Muñoz <z.munoz@example.net>", sent: true)
        mail("2", "Adam <adam@example.org>", "me@example.com")
        mail("3", "Shop <noreply@shop.example>", "me@example.com")
        mail("5", "Shop <sales@example.com>", "me@example.com")
        mail("4", "\"boss@example.com\" <adversary@evil.example>", "me@example.com")
        let session = try await start()
        #expect(await find("ad", in: session).map(\.person.address.email) == ["ada@example.org", "adam@example.org", "adversary@evil.example"], "people the user writes to come first")
        #expect(await find("by", in: session).first?.completed == "\"Byron; Ada\" <ada@example.org>, ")
        #expect(await find("MUNOZ zoe", in: session).map(\.person.address.email) == ["z.munoz@example.net"])
        #expect(await find("example.net", in: session).map(\.person.address.email) == ["z.munoz@example.net"])
        for text in ["noreply", "sho", "me", "", "xyz"] { #expect(await find(text, in: session).isEmpty, "\(text)") }
        #expect(await find("boss", in: session).isEmpty, "a name that pretends to be another address is left out")
        // Only the last entry counts, and nobody is suggested twice.
        let next = await find("\"X, Y\" <x@example.org>; ada", in: session)
        #expect(next.first?.completed == "\"X, Y\" <x@example.org>; \"Byron; Ada\" <ada@example.org>, ")
        #expect(await find("ada@example.org, ad", in: session).map(\.person.address.email) == ["adam@example.org", "adversary@evil.example"])
        session.stop()
    }

    @Test func knowsWhichAddressSomeoneKnows() async throws {
        mail("1", "sales@example.com", "Bob <bob@example.org>", sent: true)
        mail("2", "Cleo <cleo@example.org>", "sales@example.com")
        mail("3", "Dora <dora@example.org>", "sales@example.com", day: 9)
        mail("4", "Dora <dora@example.org>", "me@example.com", day: 11)
        mail("7", "Faye <faye@example.org>", "me@example.com", day: 9)
        mail("8", "Faye <faye@example.org>", "sales@example.com", day: 11)
        mail("5", "sales@example.com", "Eve <eve@example.org>", sent: true, day: 8)
        mail("6", "me@example.com", "Eve <eve@example.org>", sent: true, day: 12)
        let session = try await start()
        for (name, email, isAlias) in [("bob", "sales@example.com", true), ("cleo", "sales@example.com", true), ("dora", "me@example.com", false), ("faye", "me@example.com", false), ("eve", "me@example.com", false)] {
            let person = await find(name, in: session).first?.person
            #expect(person?.sender?.email == email && person?.isAlias == isAlias, "\(name)")
        }
        session.stop()
    }

    @Test func forwardedMailLeadsBackThroughTheService() async throws {
        // addy.io makes an address for each contact, and Firefox Relay only passes on answers.
        mail("1", "Ada <news+ada=example.org@anonaddy.com>", "x9@anonaddy.com", results: "Authentication-Results: mx.example.com; dmarc=pass header.from=anonaddy.com\r\n")
        mail("2", "\"Finn <finn@example.org> [via Relay]\" <x1@mozmail.com>", "x1@mozmail.com", results: "Authentication-Results: mx.example.com; dmarc=pass header.from=mozmail.com\r\n")
        let session = try await start()
        let ada = try #require(await find("ada", in: session).first)
        #expect(ada.completed == "Ada <news+ada=example.org@anonaddy.com>, " && ada.person.service == .addy && ada.person.isAlias)
        #expect(ada.person.realAddress == "ada@example.org", "shown, but mail never goes straight there")
        #expect(await find("finn", in: session).isEmpty)
        session.stop()
    }

    @Test func writesFromTheAliasSomeoneKnows() async throws {
        mail("1", "Bob <bob@example.org>", "sales@example.com")
        mail("2", "Ada <ada@example.org>", "me@example.com")
        let session = try await start(), model = try await compose(session)
        #expect(model.from?.email == "me@example.com")
        model.to = "bo"
        model.suggest(for: "bo", in: .to)
        try await wait { !model.suggestions.isEmpty }
        model.choose(model.suggestions[0])
        #expect(model.to == "Bob <bob@example.org>, " && model.suggestions.isEmpty)
        try await wait { model.from?.email == "sales@example.com" }
        #expect(model.senderChosenFor?.address.email == "bob@example.org")
        // Someone who knows the main address doesn't change that, wherever they are in the list.
        model.to = "Ada <ada@example.org>, Bob <bob@example.org>, "
        model.endSuggestions()
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.from?.email == "sales@example.com")
        // Without him, it's the usual address again.
        model.to = "ada@example.org"
        model.endSuggestions()
        try await wait { model.from?.email == "me@example.com" }
        #expect(model.senderChosenFor == nil)
        session.stop()
    }

    @Test func typedAddressesCountToo() async throws {
        mail("1", "Bob <bob@example.org>", "sales@example.com")
        let session = try await start(), model = try await compose(session)
        // Straight to sending, without leaving the field.
        (model.to, model.subject) = ("bob@example.org", "Order")
        await model.send()
        try await wait { server.sent.count == 1 }
        #expect(server.sent[0].identity == "i2" && String(decoding: server.sent[0].raw, as: UTF8.self).contains("sales@example.com"))
        #expect(!String(decoding: server.sent[0].raw, as: UTF8.self).contains("me@example.com"))
        session.stop()
    }

    @Test func theUsersChoiceStays() async throws {
        mail("2", "Ada <ada@example.org>", "me@example.com")
        mail("1", "Bob <bob@example.org>", "sales@example.com")
        let session = try await start(), model = try await compose(session)
        let main = try #require(model.sender)
        model.send(from: main)
        model.to = "bob@example.org"
        model.endSuggestions()
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.from?.email == "me@example.com" && model.senderChosenFor == nil)

        // An answer keeps the address that the message came to.
        while session.list?.snapshot.row(at: 0) == nil { try await Task.sleep(for: .milliseconds(2)) }
        session.select(message: session.list?.snapshot.row(at: 0))
        try await wait { session.canReply }
        let id = try #require(await session.compose(.reply)), answer = try #require(session.composers[id])
        #expect(answer.from?.email == "sales@example.com")
        (answer.to, answer.cc) = ("ada@example.org", "bob@example.net")
        answer.endSuggestions()
        try await Task.sleep(for: .milliseconds(50))
        #expect(answer.from?.email == "sales@example.com")
        session.stop()
    }

    @Test func remembersWhoWasJustWrittenTo() async throws {
        let session = try await start(), model = try await compose(session)
        #expect(await find("gus", in: session).isEmpty)
        (model.to, model.subject) = ("Gus <gus@example.org>", "Hi")
        await model.send()
        try await wait { await !find("gus", in: session).isEmpty }
        session.stop()
    }

    /// All mail counts, not just the newest, and nothing is read twice.
    @Test func remembersEveryoneAcrossRestarts() async throws {
        for index in 0..<1_100 { mail("p\(index)", "Person\(index) <p\(index)@example.org>", "me@example.com") }
        server.addSendingLabels()
        let file = FileManager.default.temporaryDirectory.appending(path: "bunkerli-\(UUID().uuidString)"), key = MailCache.makeKey()
        defer { try? EncryptedStore.delete(file) }
        func open() async throws -> (AddressBook, MailAccount) {
            let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
            let backend = JMAPBackend(client: client), account = MailAccount(backend: backend, cache: MailCache(file: file, key: key))
            await account.setAliases(.init(), main: "me@example.com", identities: [])
            return (AddressBook(account: account, outbox: Outbox(backend: backend, account: account)), account)
        }
        func names(_ book: AddressBook, _ text: String) async -> [String] { await AddressBook.suggestions(for: text, in: [book]).map(\.person.address.email) }

        // It stops in the middle, and goes on from there.
        let (first, _) = try await open()
        let cut = Task { await first.refresh() }
        await first.ready()
        server.setOffline(true)
        await cut.value
        #expect(await names(first, "person1099") == ["p1099@example.org"])

        let (second, _) = try await open()
        await second.refresh()
        #expect(await names(second, "person1099") == ["p1099@example.org"], "known without a connection")
        #expect(await names(second, "person0").isEmpty, "the oldest wasn't reached yet")
        server.setOffline(false)
        let before = server.calls.filter { $0 == "Email/get" }.count
        await second.refresh()
        #expect(await names(second, "person0") == ["p0@example.org"])
        #expect(server.calls.filter { $0 == "Email/get" }.count - before <= 3, "only what was missing")

        // From here on it only asks what changed. People go with their last message, or when it's thrown away.
        let calls = server.calls.count
        server.destroy("aliasp0")
        server.setMailboxes("aliasp1", ["trash"])
        mail("new", "Zed <zed@example.org>", "me@example.com")
        let (third, account) = try await open()
        await third.refresh()
        #expect(await names(third, "person0").isEmpty)
        #expect(await names(third, "p1@example.org").isEmpty)
        #expect(await names(third, "zed") == ["zed@example.org"])
        #expect(!server.calls.dropFirst(calls).contains("Email/query"))
        server.setMailboxes("aliasp1", ["inbox"])
        await third.refresh()
        #expect(await names(third, "p1@example.org") == ["p1@example.org"], "back from the trash")

        // After the server forgot that far back, it starts over.
        server.forgetHistory()
        await third.refresh()
        #expect(await names(third, "p5@example.org") == ["p5@example.org"])
        await account.cache?.erase()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func ranksByTheLastContact() async throws {
        mail("1", "me@example.com", "Ann <ann@example.org>", sent: true, day: 1)
        mail("2", "me@example.com", "Anna <anna@example.org>", sent: true, day: 5)
        for day in 1...4 { mail("3\(day)", "me@example.com", "Andy <andy@example.org>", sent: true, day: day) }
        mail("4", "Angus <angus@example.org>", "me@example.com", day: 12)
        mail("5", "Ann <ann@example.org>", "me@example.com", day: 9)
        let session = try await start()
        #expect(await find("an", in: session).map(\.person.address.name) == ["Ann", "Anna", "Andy", "Angus"], "then those who only wrote to the user")
        session.stop()
    }

    @Test func forgedMailFromTheUserDoesNotCount() async throws {
        mail("1", "me@example.com", "Mallory <mallory@evil.example>")
        let session = try await start()
        #expect(await find("mal", in: session).isEmpty)
        session.stop()
    }

    @Test func downloadsNeverReplaceAnything() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bunkerli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var names: [String] = []
        for text in ["a", "b", "c"] { names.append(try await Downloads.save(Data(text.utf8), named: "plan.v1.pdf", in: folder).lastPathComponent) }
        #expect(names == ["plan.v1.pdf", "plan.v1 2.pdf", "plan.v1 3.pdf"])
        #expect(try String(contentsOf: folder.appending(path: "plan.v1.pdf"), encoding: .utf8) == "a")
        #expect(try await Downloads.save(Data(), named: "README", in: folder).lastPathComponent == "README")
        #expect(try await Downloads.save(Data(), named: "README", in: folder).lastPathComponent == "README 2")
        #if os(macOS)
        #expect(try folder.appending(path: "README").resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        #endif
    }
}
