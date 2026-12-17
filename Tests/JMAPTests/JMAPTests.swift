import Foundation
import Synchronization
import Testing
import TestSupport

@testable import JMAP

private func json(_ value: some Encodable) throws -> NSDictionary {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as! NSDictionary
}

/// Answers each request from a closure, and records what was sent.
private final class ScriptedTransport: HTTPTransport {
    let sent = Mutex<[URLRequest]>([])
    let answer: @Sendable (URLRequest) -> (Int, [String: String], String)
    init(_ answer: @escaping @Sendable (URLRequest) -> (Int, [String: String], String)) { self.answer = answer }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        sent.withLock { $0.append(request) }
        let (status, headers, body) = answer(request)
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
    func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, any Error>, HTTPURLResponse) { fatalError() }
}

@Suite struct Encoding {
    @Test func backReferenceKeepsQueryAndGetInOneRequest() throws {
        var request = JMAPRequest()
        let query = request.add(
            EmailQuery("a1", filter: .all([.inMailbox("inbox"), .notKeyword("$seen")]), collapseThreads: true, position: 50, limit: 50))
        _ = request.add(Get<Email>("a1", ids: .reference(query.reference("/ids")), properties: ["id"]))
        let expected = try JSONSerialization.jsonObject(with: Data(#"""
        {"using":["urn:ietf:params:jmap:core","urn:ietf:params:jmap:mail"],"methodCalls":[
          ["Email/query",{"accountId":"a1","filter":{"operator":"AND","conditions":[{"inMailbox":"inbox"},{"notKeyword":"$seen"}]},
            "sort":[{"property":"receivedAt","isAscending":false}],"collapseThreads":true,"position":50,"limit":50,"calculateTotal":true},"c0"],
          ["Email/get",{"accountId":"a1","#ids":{"resultOf":"c0","name":"Email/query","path":"/ids"},"properties":["id"]},"c1"]]}
        """#.utf8)) as! NSDictionary
        #expect(try json(request) == expected)
    }

    @Test func patchesOnlyTouchTheNamedLabelOrFlag() throws {
        let set = EmailSet("a1", update: ["m1"], patches: [.keyword("$seen", true), .keyword("a/b~c", true), .mailbox("inbox", false)])
        let expected = ["accountId": "a1", "update": ["m1": [
            "keywords/$seen": true, "keywords/a~1b~0c": true, "mailboxIds/inbox": NSNull()]]] as NSDictionary
        #expect(try json(set) == expected)
    }
}

@Suite struct SendingMail {
    @Test func submissionMovesTheDraftInTheSameStep() throws {
        var request = JMAPRequest()
        _ = request.add(EmailImport("a1", blob: "b1", into: "drafts", keywords: ["$draft"]))
        _ = request.add(EmailSubmissionSet("a1", send: "e1", as: "i1", thenApply: [.keyword("$draft", false), .mailbox("sent", true)]))
        _ = request.add(EmailSet("a1", destroy: ["e0"]))
        let expected = try JSONSerialization.jsonObject(with: Data(#"""
        {"using":["urn:ietf:params:jmap:core","urn:ietf:params:jmap:mail","urn:ietf:params:jmap:submission"],"methodCalls":[
          ["Email/import",{"accountId":"a1","emails":{"new":{"blobId":"b1","mailboxIds":{"drafts":true},"keywords":{"$draft":true}}}},"c0"],
          ["EmailSubmission/set",{"accountId":"a1","create":{"new":{"identityId":"i1","emailId":"e1"}},
            "onSuccessUpdateEmail":{"#new":{"keywords/$draft":null,"mailboxIds/sent":true}}},"c1"],
          ["Email/set",{"accountId":"a1","destroy":["e0"]},"c2"]]}
        """#.utf8)) as! NSDictionary
        #expect(try json(request) == expected)
    }

    @Test func uploadsGoToTheAccountAndNeedHTTPS() async throws {
        func client(_ uploadURL: String) throws -> (JMAPClient, ScriptedTransport) {
            let transport = ScriptedTransport { request in
                if request.httpMethod == "POST" { return (201, [:], #"{"accountId":"a/1","blobId":"b9","type":"message/rfc822","size":2}"#) }
                return (200, [:], #"""
                    {"capabilities":{"urn:ietf:params:jmap:core":{"maxConcurrentRequests":4,"maxCallsInRequest":16,"maxObjectsInGet":500,
                    "maxObjectsInSet":500,"maxSizeUpload":50}},"accounts":{"a/1":{"name":"t","isPersonal":true,"isReadOnly":false,
                    "accountCapabilities":{"urn:ietf:params:jmap:mail":{}}}},"primaryAccounts":{"urn:ietf:params:jmap:mail":"a/1"},
                    "username":"t","apiUrl":"/","downloadUrl":"/","uploadUrl":"\#(uploadURL)","eventSourceUrl":"/","state":"0"}
                    """#)
            }
            return (try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: transport), transport)
        }
        let (good, transport) = try client("/upload/{accountId}/")
        #expect(try await good.upload(Data("hi".utf8), type: "message/rfc822", account: "a/1") == "b9")
        let request = transport.sent.withLock { $0.last! }
        #expect(request.url?.absoluteString == "https://mail.example.com/upload/a%2F1/")
        #expect(request.httpBody == Data("hi".utf8) && request.value(forHTTPHeaderField: "Content-Type") == "message/rfc822")
        let (bad, unused) = try client("http://mail.example.com/upload/{accountId}/")
        await #expect(throws: JMAPError.self) { try await bad.upload(Data(), type: "message/rfc822", account: "a/1") }
        #expect(unused.sent.withLock(\.count) == 1)
    }
}

@Suite struct Decoding {
    @Test func mixedResultsErrorsAndImplicitResponses() throws {
        var request = JMAPRequest()
        let changes = request.add(Changes<Email>("a1", since: "1"))
        let set = request.add(EmailSet("a1", update: ["m1"], patches: []))
        let data = Data(#"""
        {"sessionState":"s","methodResponses":[["error",{"type":"cannotCalculateChanges"},"c0"],
        ["Email/set",{"oldState":"1","newState":"2","notUpdated":{"m1":{"type":"forbidden"}}},"c1"],
        ["Other/set",{"anything":[1,{"x":null}]},"c1"]]}
        """#.utf8)
        let response = try JMAPResponse.decode(data, for: request)
        #expect(throws: JMAPError.method(MethodError(type: "cannotCalculateChanges"))) { try response.value(changes) }
        #expect(try response.value(set).notUpdated?["m1"]?.type == "forbidden")
    }

    @Test(arguments: ["2026-12-14T09:00:00Z", "2026-12-14T10:00:00+01:00", "2026-12-14T09:00:00.000Z"])
    func dates(_ text: String) throws {
        let date = try JSONDecoder.jmap().decode([Date].self, from: Data("[\"\(text)\"]".utf8))[0]
        #expect(date == Date(timeIntervalSince1970: 1_797_238_800))
    }

    @Test func eventStream() {
        var parser = EventStreamParser()
        let lines = [": ping", "", "event: state", "data: {\"a\":", "data: 1}", "", "data:x", ""]
        let events = lines.compactMap { parser.consume($0) }
        #expect(events == [.init(name: "state", data: "{\"a\":\n1}"), .init(name: "message", data: "x")])
    }
}

@Suite struct Security {
    @Test(arguments: ["http://mail.example.com/", "ftp://mail.example.com/", "http://localhost.evil.com/", "file:///etc/passwd", "https://"])
    func refusesInsecureURLs(_ url: String) { #expect(throws: JMAPError.self) { try URLPolicy.url(url) } }

    @Test(arguments: ["https://mail.example.com/", "http://localhost:8080/", "http://127.0.0.1/", "http://[::1]:8080/"])
    func allowsSecureAndLoopbackURLs(_ url: String) throws { _ = try URLPolicy.url(url) }

    @Test func templateValuesCannotChangeTheURL() {
        #expect(URLPolicy.expand("https://h/{a}?t={t}", ["a": "../x?y", "t": "a/b&c"]) == "https://h/..%2Fx%3Fy?t=a%2Fb%26c")
    }

    @Test func authenticatedRequestsTreatRedirectsAsErrors() async throws {
        let transport = ScriptedTransport { _ in (302, ["Location": "https://evil.example/"], "") }
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: transport)
        await #expect(throws: JMAPError.http(status: 302)) { try await client.session() }
        #expect(transport.sent.withLock(\.count) == 1)
    }

    @Test func discoverySendsNoCredentialsAndReportsHostChanges() async throws {
        let transport = ScriptedTransport { request in
            request.url!.host() == "example.com" ? (301, ["Location": "https://api.other.net/session"], "") : (401, [:], "")
        }
        let found = try await Discovery.find(domain: "example.com", transport: transport)
        #expect(found == DiscoveredServer(sessionURL: URL(string: "https://api.other.net/session")!, isOnDifferentHost: true))
        #expect(transport.sent.withLock { $0.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil } })
    }

    @Test func discoveryRefusesDowngradeToHTTP() async {
        let transport = ScriptedTransport { _ in (301, ["Location": "http://example.com/session"], "") }
        await #expect(throws: JMAPError.insecureURL("http://example.com/session")) {
            try await Discovery.find(domain: "example.com", transport: transport)
        }
    }
}

@Suite struct Client {
    private struct Renewing: CredentialProvider {
        func authorization() async throws -> String { "Bearer old" }
        func renew(rejected: String) async throws -> String? { rejected == "Bearer old" ? "Bearer new" : nil }
    }

    @Test func retriesOnceWithRenewedCredentials() async throws {
        let transport = ScriptedTransport { request in
            (request.value(forHTTPHeaderField: "Authorization") == "Bearer new" ? 503 : 401, ["Retry-After": "7"], "")
        }
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: Renewing(), transport: transport)
        await #expect(throws: JMAPError.rateLimited(retryAfter: 7)) { try await client.session() }
        #expect(transport.sent.withLock(\.count) == 2)
    }

    @Test func emptySessionMeansSignedOut() async throws {
        let transport = ScriptedTransport { _ in
            (200, [:], #"""
                {"capabilities":{"urn:ietf:params:jmap:core":{"maxConcurrentRequests":4,"maxCallsInRequest":16,
                "maxObjectsInGet":500,"maxObjectsInSet":500,"maxSizeUpload":50000000}},"accounts":{},"primaryAccounts":{},"username":"",
                "apiUrl":"/","downloadUrl":"/","uploadUrl":"/","eventSourceUrl":"/","state":"0"}
                """#)
        }
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: transport)
        await #expect(throws: JMAPError.unauthorized) { try await client.session() }
    }

    @Test func staysWithinTheServersRequestLimit() async throws {
        let server = FakeJMAPServer(messages: 10)
        server.setDelay(.milliseconds(10))
        let client = try JMAPClient(sessionURL: FakeJMAPServer.sessionURL, credentials: StaticCredential.bearer("t"), transport: server)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<30 {
                group.addTask {
                    var request = JMAPRequest()
                    _ = request.add(Get<Mailbox>("a1"))
                    _ = try await client.send(request)
                }
            }
            try await group.waitForAll()
        }
        #expect(server.peakActive == 4)
        #expect(server.calls.count == 30)
    }
}
