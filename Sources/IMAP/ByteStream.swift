import Foundation
import Network

/// A connection that carries bytes both ways. Replaced in tests.
public protocol ByteStream: Sendable {
    func send(_ data: Data) async throws
    /// Waits for more. `nil` once the other side has closed the connection.
    func receive() async throws -> Data?
    /// Ends the connection at once. Anything still waiting on it fails.
    func close()
}

public protocol ByteStreamOpener: Sendable {
    func open(host: String, port: UInt16) async throws -> any ByteStream
}

/// Always encrypted, with the certificate checked by the system. There's no way to turn that off, and no
/// falling back to an open connection.
public struct TLSOpener: ByteStreamOpener {
    public init() {}

    public func open(host: String, port: UInt16) async throws -> any ByteStream {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 15
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 60
        tcp.noDelay = true
        let connection = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .init(tls: tls, tcp: tcp))
        let stream = TLSStream(connection)
        try await stream.start()
        return stream
    }
}

final class TLSStream: ByteStream {
    private let connection: NWConnection

    init(_ connection: NWConnection) { self.connection = connection }

    func start() async throws {
        let (states, continuation) = AsyncStream.makeStream(of: NWConnection.State.self)
        connection.stateUpdateHandler = { continuation.yield($0) }
        connection.start(queue: .global(qos: .userInitiated))
        for await state in states {
            switch state {
            case .ready:
                connection.stateUpdateHandler = nil
                return
            // Waiting means there's no way to the server right now. Whoever asked tries again later.
            case .failed, .cancelled, .waiting:
                connection.stateUpdateHandler = nil
                connection.cancel()
                throw URLError(.cannotConnectToHost)
            default: continue
            }
        }
        connection.cancel()
        throw CancellationError()
    }

    func send(_ data: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if error == nil { done.resume() } else { done.resume(throwing: URLError(.networkConnectionLost)) }
                })
            }
        } onCancel: { connection.cancel() }
    }

    func receive() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data?, any Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { data, _, isComplete, error in
                    if let data, !data.isEmpty { done.resume(returning: data) }
                    else if error != nil { done.resume(throwing: URLError(.networkConnectionLost)) }
                    else if isComplete { done.resume(returning: nil) }
                    else { done.resume(returning: Data()) }
                }
            }
        } onCancel: { connection.cancel() }
    }

    func close() { connection.cancel() }
}

/// Reads lines and counted bytes from a stream. Belongs to one conversation at a time.
actor LineReader {
    private static let maxLine = 1 << 20

    private let stream: any ByteStream
    private var buffer = Data()
    /// How much of `buffer` has been read already.
    private var position = 0
    private var isWaiting = false

    init(_ stream: any ByteStream) { self.stream = stream }

    /// The next line without its end.
    func line(timeout: Duration) async throws -> Data {
        var searched = position
        while true {
            if let end = buffer[(buffer.startIndex + searched)...].firstIndex(of: 0x0a) {
                var line = buffer[(buffer.startIndex + position)..<end]
                position = end - buffer.startIndex + 1
                if line.last == 0x0d { line = line.dropLast() }
                return Data(line)
            }
            searched = buffer.count
            guard buffer.count - position <= Self.maxLine else { throw URLError(.cannotParseResponse) }
            let before = position
            try await fill(timeout)
            searched -= before - position
        }
    }

    func bytes(_ count: Int, timeout: Duration) async throws -> Data {
        while buffer.count - position < count { try await fill(timeout) }
        let start = buffer.startIndex + position
        position += count
        return Data(buffer[start..<(start + count)])
    }

    private func fill(_ timeout: Duration) async throws {
        if position > 0, position == buffer.count || position > 1 << 20 {
            buffer = Data(buffer.dropFirst(position))
            position = 0
        }
        // Closing is the one thing that reliably ends a wait on a connection that has gone quiet.
        let limit = Task { [stream] in
            try await Task.sleep(for: timeout)
            stream.close()
        }
        defer { limit.cancel() }
        guard let data = try await stream.receive() else { throw URLError(.networkConnectionLost) }
        buffer.append(data)
    }
}
