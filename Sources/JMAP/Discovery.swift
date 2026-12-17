import Foundation

public struct DiscoveredServer: Sendable, Equatable {
    public let sessionURL: URL
    /// The server handed us to a different host. Confirm it with the user before sending credentials.
    public let isOnDifferentHost: Bool
}

public enum Discovery {
    /// Finds the session URL for a domain through `/.well-known/jmap` (RFC 8620 §2.2).
    /// Sends no credentials, so it's safe to follow redirects here.
    public static func find(
        domain: String, transport: some HTTPTransport = URLSessionTransport()
    ) async throws -> DiscoveredServer {
        let start = try URLPolicy.url("https://\(domain)/.well-known/jmap")
        var url = start
        for _ in 0..<5 {
            let (_, response) = try await transport.data(for: URLRequest(url: url))
            switch response.statusCode {
            case 301, 302, 303, 307, 308:
                guard let location = response.value(forHTTPHeaderField: "Location") else {
                    throw JMAPError.malformedResponse("redirect without Location")
                }
                url = try URLPolicy.url(location, relativeTo: url)
            case 200, 401, 403:
                // The session needs sign-in, so "unauthorized" still means we found it.
                let moved = url.host()?.lowercased() != start.host()?.lowercased()
                return DiscoveredServer(sessionURL: url, isOnDifferentHost: moved)
            default:
                throw JMAPError.http(status: response.statusCode)
            }
        }
        throw JMAPError.tooManyRedirects
    }
}
