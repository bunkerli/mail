import Foundation
import Network
import Testing

@testable import JMAP

/// Sends one canned response per connection over a real loopback socket.
private final class LoopbackServer: Sendable {
    let listener: NWListener
    let requests: AsyncStream<String>

    init(response: String, closes: Bool = true) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let (requests, continuation) = AsyncStream.makeStream(of: String.self)
        self.requests = requests
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                continuation.yield(String(decoding: data ?? Data(), as: UTF8.self))
                // Only a final message closes a TCP connection.
                connection.send(
                    content: Data(response.utf8), contentContext: closes ? .finalMessage : .defaultMessage,
                    completion: .contentProcessed { _ in })
            }
        }
        let (ready, started) = AsyncStream.makeStream(of: Void.self)
        listener.stateUpdateHandler = { if case .ready = $0 { started.yield() } }
        listener.start(queue: .global())
        for await _ in ready { break }
    }

    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/")! }
    deinit { listener.cancel() }
}

@Suite(.timeLimit(.minutes(1))) struct RealHTTP {
    private static let events =
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n: hi\r\n\r\nevent: state\r\ndata: {}\r\n\r\n"
    private static let expected = [": hi", "", "event: state", "data: {}", ""]

    /// Push depends on this: events must arrive at once, not when a buffer fills or the connection ends.
    @Test func deliversEventsWhileTheConnectionStaysOpen() async throws {
        let server = try await LoopbackServer(response: Self.events, closes: false)
        let (lines, response) = try await URLSessionTransport().lines(for: URLRequest(url: server.url))
        #expect(response.statusCode == 200)
        var received: [String] = []
        for try await line in lines {
            received.append(line)
            if received.count == Self.expected.count { break }
        }
        #expect(received == Self.expected)
    }

    @Test func streamEndsWhenTheServerCloses() async throws {
        let server = try await LoopbackServer(response: Self.events)
        let (lines, _) = try await URLSessionTransport().lines(for: URLRequest(url: server.url))
        var received: [String] = []
        for try await line in lines { received.append(line) }
        #expect(received == Self.expected)
    }

    /// For servers that nobody chose, such as a recipient's mail domain.
    @Test func stopsReadingAtALimit() async throws {
        let body = String(repeating: "x", count: 100_000)
        let response = "HTTP/1.1 200 OK\r\nContent-Length: 100000\r\nConnection: close\r\n\r\n" + body
        let first = try await LoopbackServer(response: response)
        let (data, answer) = try await URLSessionTransport().data(for: URLRequest(url: first.url), limit: 100_000)
        #expect(answer.statusCode == 200 && data == Data(body.utf8))
        let server = try await LoopbackServer(response: response)
        await #expect(throws: URLError.self) { try await URLSessionTransport().data(for: URLRequest(url: server.url), limit: 99_999) }
        let target = try await LoopbackServer(response: response)
        let redirecting = try await LoopbackServer(response: "HTTP/1.1 302 Found\r\nLocation: \(target.url)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        #expect(try await URLSessionTransport().data(for: URLRequest(url: redirecting.url), limit: 100).1.statusCode == 302)
    }

    @Test func neverFollowsRedirectsOrStoresCookies() async throws {
        let target = try await LoopbackServer(response: "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        let server = try await LoopbackServer(
            response: "HTTP/1.1 302 Found\r\nLocation: \(target.url)\r\nSet-Cookie: a=b\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        let transport = URLSessionTransport()
        var request = URLRequest(url: server.url)
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        for _ in 0..<2 {
            let (_, response) = try await transport.data(for: request)
            #expect(response.statusCode == 302)
        }
        var iterator = server.requests.makeAsyncIterator()
        _ = await iterator.next()
        let second = try #require(await iterator.next())
        #expect(second.contains("Bearer secret"))
        #expect(!second.lowercased().contains("cookie:"))
    }
}
