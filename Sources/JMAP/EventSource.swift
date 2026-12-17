import Foundation

/// Which data types changed, per account (RFC 8620 §7.1).
public struct StateChange: Decodable, Sendable, Equatable {
    public let changed: [Id<Account>: [String: String]]
}

/// Parses `text/event-stream` lines into events.
struct EventStreamParser {
    struct Event: Equatable { var name: String; var data: String }

    private var name = ""
    private var data: [Substring] = []

    /// Returns an event when `line` completes one.
    mutating func consume(_ line: String) -> Event? {
        if line.isEmpty {
            defer { name = ""; data = [] }
            return data.isEmpty ? nil : Event(name: name.isEmpty ? "message" : name, data: data.joined(separator: "\n"))
        }
        if line.hasPrefix(":") { return nil }
        let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        var value = parts.count > 1 ? parts[1] : ""
        if value.hasPrefix(" ") { value.removeFirst() }
        switch parts[0] {
        case "event": name = String(value)
        case "data": data.append(value)
        default: break
        }
        return nil
    }
}
