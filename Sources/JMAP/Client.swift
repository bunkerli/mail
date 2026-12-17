import Foundation
import Synchronization

public protocol CredentialProvider: Sendable {
    /// The full `Authorization` header value.
    func authorization() async throws -> String
    /// Called once after the server rejects `rejected`. Returns a new value to retry with, or
    /// `nil` if the user has to sign in again.
    func renew(rejected: String) async throws -> String?
}

public struct StaticCredential: CredentialProvider {
    private let header: String

    public static func bearer(_ token: String) -> Self { Self(header: "Bearer " + token) }
    public static func basic(user: String, password: String) -> Self {
        Self(header: "Basic " + Data("\(user):\(password)".utf8).base64EncodedString())
    }

    public func authorization() async throws -> String { header }
    public func renew(rejected: String) async throws -> String? { nil }
}

/// A password that can be replaced while the account is in use.
public final class PasswordCredential: CredentialProvider {
    private let user: String
    private let password: Mutex<String>

    public init(user: String, password: String) { self.user = user; self.password = Mutex(password) }

    public func replace(with new: String) { password.withLock { $0 = new } }
    public func authorization() async throws -> String {
        try await StaticCredential.basic(user: user, password: password.withLock { $0 }).authorization()
    }
    public func renew(rejected: String) async throws -> String? {
        let current = try await authorization()
        return current == rejected ? nil : current
    }
}

/// Talks to one JMAP server. Handles the session, sign-in and request limits; holds no mail.
public actor JMAPClient {
    private let sessionURL: URL
    private let credentials: any CredentialProvider
    private let transport: any HTTPTransport

    private var cachedSession: Session?
    private var loadingSession: Task<Session, any Error>?
    /// The last `sessionState` seen in a response. Only a change in it means the session is stale,
    /// since some servers report a value that differs from the session document's own.
    private var lastSessionState: String?
    private let gate = RequestGate(limit: 4)

    public init(
        sessionURL: URL, credentials: any CredentialProvider,
        transport: any HTTPTransport = URLSessionTransport()
    ) throws {
        self.sessionURL = try URLPolicy.url(sessionURL.absoluteString)
        self.credentials = credentials
        self.transport = transport
    }

    public func session() async throws -> Session {
        if let cachedSession { return cachedSession }
        if let loadingSession { return try await loadingSession.value }
        let task = Task {
            let data = try await self.authorized(URLRequest(url: self.sessionURL))
            let session = try JSONDecoder.jmap().decode(Session.self, from: data)
            // Stalwart answers requests without sign-in with an empty session instead of a 401.
            if session.accounts.isEmpty, session.username.isEmpty { throw JMAPError.unauthorized }
            return session
        }
        loadingSession = task
        defer { loadingSession = nil }
        let session = try await task.value
        cachedSession = session
        gate.setLimit(max(1, session.limits.maxConcurrentRequests))
        return session
    }

    public func mailAccount() async throws -> Id<Account> {
        guard let id = try await session().primaryAccount(for: .mail) else { throw JMAPError.noMailAccount }
        return id
    }

    public func send(_ request: JMAPRequest) async throws -> JMAPResponse {
        let session = try await session()
        var http = URLRequest(url: try URLPolicy.url(session.apiUrl, relativeTo: sessionURL))
        http.httpMethod = "POST"
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        http.httpBody = try JSONEncoder().encode(request)

        await gate.enter()
        defer { gate.leave() }
        let data = try await authorized(http)
        let response = try await Self.decode(data, for: request)
        if let lastSessionState, lastSessionState != response.sessionState { cachedSession = nil }
        lastSessionState = response.sessionState
        return response
    }

    /// Downloads raw bytes: a whole message (RFC 5322) or a single attachment.
    public func download(
        _ blobId: Id<Blob>, account: Id<Account>, name: String = "blob", type: String = "application/octet-stream"
    ) async throws -> Data {
        let url = URLPolicy.expand(try await session().downloadUrl, [
            "accountId": account.rawValue, "blobId": blobId.rawValue, "name": name, "type": type,
        ])
        return try await authorized(URLRequest(url: try URLPolicy.url(url, relativeTo: sessionURL)))
    }

    /// Sends raw bytes to the server, to use in a later method call.
    public func upload(_ data: Data, type: String, account: Id<Account>) async throws -> Id<Blob> {
        struct Response: Decodable { let blobId: Id<Blob> }
        let url = URLPolicy.expand(try await session().uploadUrl, ["accountId": account.rawValue])
        var request = URLRequest(url: try URLPolicy.url(url, relativeTo: sessionURL))
        request.httpMethod = "POST"
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        return try JSONDecoder.jmap().decode(Response.self, from: try await authorized(request)).blobId
    }

    /// Server push over an event stream (RFC 8620 §7.3). Ends when the connection drops, and the
    /// caller decides when to reconnect.
    ///
    /// With `URLSession`, this returns only when the first event or ping arrives, not on connecting.
    public func stateChanges(
        types: [String], pingSeconds: Int = 30
    ) async throws -> AsyncThrowingStream<StateChange, any Error> {
        let url = URLPolicy.expand(try await session().eventSourceUrl, [
            "types": types.joined(separator: ","), "closeafter": "no", "ping": String(pingSeconds),
        ])
        var request = URLRequest(url: try URLPolicy.url(url, relativeTo: sessionURL))
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        // With regular pings, a longer silence means the connection is dead.
        request.timeoutInterval = TimeInterval(pingSeconds * 2 + 30)

        let transport = transport
        let lines = try await withAuthorization(request) { request in
            try await transport.lines(for: request)
        }
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: StateChange.self)
        let task = Task {
            var parser = EventStreamParser()
            do {
                for try await line in lines {
                    guard let event = parser.consume(line), event.name == "state" else { continue }
                    continuation.yield(try JSONDecoder.jmap().decode(StateChange.self, from: Data(event.data.utf8)))
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    // MARK: - HTTP

    private func authorized(_ request: URLRequest) async throws -> Data {
        let transport = transport
        return try await withAuthorization(request) { try await transport.data(for: $0) }
    }

    private func withAuthorization<Body: Sendable>(
        _ request: URLRequest, perform: @Sendable (URLRequest) async throws -> (Body, HTTPURLResponse)
    ) async throws -> Body {
        var request = request
        let header = try await credentials.authorization()
        request.setValue(header, forHTTPHeaderField: "Authorization")
        var (body, response) = try await perform(request)
        if response.statusCode == 401, let renewed = try await credentials.renew(rejected: header) {
            request.setValue(renewed, forHTTPHeaderField: "Authorization")
            (body, response) = try await perform(request)
        }
        switch response.statusCode {
        case 200..<300: return body
        case 401: throw JMAPError.unauthorized
        case 429, 503:
            let delay = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            throw JMAPError.rateLimited(retryAfter: delay)
        default:
            if let data = body as? Data, let problem = try? JSONDecoder().decode(ProblemDetails.self, from: data) {
                throw JMAPError.problem(type: problem.type, detail: problem.detail)
            }
            throw JMAPError.http(status: response.statusCode)
        }
    }

    /// Decodes off the actor, so a large response doesn't hold up other requests.
    @concurrent
    private static func decode(_ data: Data, for request: JMAPRequest) async throws -> JMAPResponse {
        try JMAPResponse.decode(data, for: request)
    }
}

/// Holds back requests beyond the server's `maxConcurrentRequests`.
final class RequestGate: Sendable {
    private struct State {
        var limit: Int
        var active = 0
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state: Mutex<State>

    init(limit: Int) { state = Mutex(State(limit: limit)) }

    func setLimit(_ limit: Int) { state.withLock { $0.limit = limit } }

    func enter() async {
        await withCheckedContinuation { continuation in
            let mayProceed = state.withLock { state in
                guard state.active >= state.limit else {
                    state.active += 1
                    return true
                }
                state.waiting.append(continuation)
                return false
            }
            if mayProceed { continuation.resume() }
        }
    }

    func leave() {
        // A waiter takes over the slot directly, so `active` stays the same.
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.waiting.isEmpty, state.active <= state.limit else {
                state.active -= 1
                return nil
            }
            return state.waiting.removeFirst()
        }
        next?.resume()
    }
}
