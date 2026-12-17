import Foundation

public enum JMAPError: Error, Sendable, Equatable {
    /// The URL isn't `https` (or loopback `http`).
    case insecureURL(String)
    case invalidURL(String)
    case unauthorized
    case rateLimited(retryAfter: TimeInterval?)
    case http(status: Int)
    /// A request-level problem (RFC 8620 §3.6.1), such as an unknown capability.
    case problem(type: String, detail: String?)
    case method(MethodError)
    case missingResponse(callId: String)
    case malformedResponse(String)
    case noMailAccount
    case tooManyRedirects
}

/// A method-level error (RFC 8620 §3.6.2).
public struct MethodError: Error, Decodable, Sendable, Equatable {
    public let type: String
    public let description: String?

    public init(type: String, description: String? = nil) {
        self.type = type
        self.description = description
    }

    public var isCannotCalculateChanges: Bool { type == "cannotCalculateChanges" }
}

/// Why one object in a `/set` call was rejected (RFC 8620 §5.3).
public struct SetError: Error, Decodable, Sendable, Equatable {
    public let type: String
    public let description: String?
}

struct ProblemDetails: Decodable {
    let type: String
    let detail: String?
}
