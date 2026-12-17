import Foundation

public protocol JMAPMethod: Encodable, Sendable {
    associatedtype Response: Decodable & Sendable
    static var name: String { get }
    static var capabilities: [Capability] { get }
}

/// Points at part of an earlier call's result in the same request (RFC 8620 §3.7),
/// so that dependent calls need only one round trip.
public struct ResultReference: Encodable, Sendable, Equatable {
    public let resultOf: String
    public let name: String
    public let path: String
}

public enum Argument<Value: Encodable & Sendable>: Sendable {
    case value(Value)
    case reference(ResultReference)
}

extension KeyedEncodingContainer where Key == AnyKey {
    mutating func encode<Value>(_ argument: Argument<Value>, name: String) throws {
        switch argument {
        case .value(let value): try encode(value, forKey: AnyKey(name))
        case .reference(let reference): try encode(reference, forKey: AnyKey("#" + name))
        }
    }
}

/// Refers to one call in a request, and recovers its typed result from the response.
public struct CallHandle<Method: JMAPMethod>: Sendable {
    let callId: String

    public func reference(_ path: String) -> ResultReference {
        ResultReference(resultOf: callId, name: Method.name, path: path)
    }
}

/// One HTTP request carrying a batch of method calls.
public struct JMAPRequest: Encodable, Sendable {
    struct Call: Sendable {
        let name: String
        let id: String
        let arguments: any Encodable & Sendable
        let decode: @Sendable (inout any UnkeyedDecodingContainer) throws -> any Sendable
    }

    private(set) var calls: [Call] = []
    private var using: Set<Capability> = [.core]

    public init() {}

    public mutating func add<Method: JMAPMethod>(_ method: Method) -> CallHandle<Method> {
        let id = "c\(calls.count)"
        calls.append(Call(name: Method.name, id: id, arguments: method) { container in
            try container.decode(Method.Response.self)
        })
        using.formUnion(Method.capabilities)
        return CallHandle(callId: id)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        try c.encode(using.map(\.rawValue).sorted(), forKey: "using")
        var list = c.nestedUnkeyedContainer(forKey: "methodCalls")
        for call in calls {
            var item = list.nestedUnkeyedContainer()
            try item.encode(call.name)
            try item.encode(call.arguments)
            try item.encode(call.id)
        }
    }
}

public struct JMAPResponse: Sendable {
    public let sessionState: String
    let results: [String: Result<any Sendable, MethodError>]

    /// Returns the typed result of a call, or throws the method error the server gave for it.
    public func value<Method: JMAPMethod>(_ handle: CallHandle<Method>) throws -> Method.Response {
        switch results[handle.callId] {
        case .success(let value):
            guard let typed = value as? Method.Response else {
                throw JMAPError.malformedResponse(Method.name)
            }
            return typed
        case .failure(let error): throw JMAPError.method(error)
        case nil: throw JMAPError.missingResponse(callId: handle.callId)
        }
    }

    static func decode(_ data: Data, for request: JMAPRequest) throws -> JMAPResponse {
        let decoder = JSONDecoder.jmap()
        decoder.userInfo[.calls] = Dictionary(uniqueKeysWithValues: request.calls.map { ($0.id, $0) })
        let envelope = try decoder.decode(Envelope.self, from: data)
        var results: [String: Result<any Sendable, MethodError>] = [:]
        for item in envelope.methodResponses {
            guard let result = item.result else { continue }
            results[item.callId] = result
        }
        return JMAPResponse(sessionState: envelope.sessionState, results: results)
    }

    private struct Envelope: Decodable {
        let sessionState: String
        let methodResponses: [Item]
    }

    /// `[name, arguments, callId]`. The call id comes last but decides how to decode the
    /// arguments, so it's read first with a second container over the same array.
    private struct Item: Decodable {
        let callId: String
        /// `nil` for an extra response the caller didn't ask for, such as an implicit `Email/set`.
        let result: Result<any Sendable, MethodError>?

        init(from decoder: any Decoder) throws {
            var probe = try decoder.unkeyedContainer()
            let name = try probe.decode(String.self)
            _ = try probe.decode(Skipped.self)
            callId = try probe.decode(String.self)

            var container: any UnkeyedDecodingContainer = try decoder.unkeyedContainer()
            _ = try container.decode(String.self)
            let calls = decoder.userInfo[.calls] as? [String: Call] ?? [:]
            if name == "error" {
                result = .failure(try container.decode(MethodError.self))
            } else if let call = calls[callId], call.name == name {
                result = .success(try call.decode(&container))
            } else {
                result = nil
            }
        }
    }

    private typealias Call = JMAPRequest.Call
    private struct Skipped: Decodable { init(from decoder: any Decoder) throws {} }
}

extension CodingUserInfoKey {
    fileprivate static let calls = CodingUserInfoKey(rawValue: "jmap.calls")!
}

extension JSONDecoder {
    static func jmap() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(text, strategy: .iso8601) { return date }
            if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                return date
            }
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Not an RFC 3339 date"))
        }
        return decoder
    }
}
