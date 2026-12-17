import Foundation

/// The HTTP layer, replaceable in tests. Implementations must not follow redirects.
public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Streams a response line by line. Empty lines are kept, because they end an event.
    func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, any Error>, HTTPURLResponse)
}

/// Keeps no cookies, cache or stored credentials.
public final class URLSessionTransport: NSObject, HTTPTransport, URLSessionTaskDelegate {
    private static let maxLineBytes = 1 << 20

    private let session: URLSession

    public override init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse else { throw JMAPError.malformedResponse("not HTTP") }
        return (data, http)
    }

    /// Gives up on a response longer than `limit` bytes, for servers nobody signed in to.
    public func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse else { throw JMAPError.malformedResponse("not HTTP") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return (data, http)
    }

    public func lines(
        for request: URLRequest
    ) async throws -> (AsyncThrowingStream<String, any Error>, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse else { throw JMAPError.malformedResponse("not HTTP") }
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: String.self)
        // `bytes.lines` drops empty lines, so split by hand.
        let task = Task {
            do {
                var line: [UInt8] = []
                for try await byte in bytes {
                    if byte == UInt8(ascii: "\n") {
                        if line.last == UInt8(ascii: "\r") { line.removeLast() }
                        continuation.yield(String(decoding: line, as: UTF8.self))
                        line.removeAll(keepingCapacity: true)
                    } else {
                        guard line.count < Self.maxLineBytes else {
                            throw JMAPError.malformedResponse("event line too long")
                        }
                        line.append(byte)
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return (stream, http)
    }

    // A redirect could carry the Authorization header to another host.
    public func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

enum URLPolicy {
    static func url(_ string: String, relativeTo base: URL? = nil) throws -> URL {
        guard let url = URL(string: string, relativeTo: base)?.absoluteURL, let host = url.host(), !host.isEmpty
        else { throw JMAPError.invalidURL(string) }
        let isLoopback = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
        switch url.scheme?.lowercased() {
        case "https": return url
        case "http" where isLoopback: return url
        default: throw JMAPError.insecureURL(string)
        }
    }

    /// Expands `{name}` placeholders (RFC 6570 level 1).
    static func expand(_ template: String, _ values: [String: String]) -> String {
        var unreserved = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: "\0"..."\u{7f}"))
        unreserved.insert(charactersIn: "-._~")
        return values.reduce(template) { result, pair in
            let encoded = pair.value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
            return result.replacing("{\(pair.key)}", with: encoded)
        }
    }
}
