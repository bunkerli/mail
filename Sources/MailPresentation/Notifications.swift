import Foundation
import MailEngine

/// How much a notification shows. Anyone who can see the screen can read it, and macOS keeps it for a while.
public enum NotificationDetail: String, Sendable, CaseIterable { case off, sender, subject }

/// Never has anything from a message's body.
public struct MailNotification: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let body: String
    /// What to open. `nil` if it's about several messages.
    public let message: MessageKey?

    /// More than this at once become a single one, as after a night without a connection.
    static let separate = 3

    static func make(for rows: [MessageRow], _ detail: NotificationDetail) -> [MailNotification] {
        guard detail != .off, let first = rows.first else { return [] }
        if rows.count > separate {
            var names: [String] = []
            for row in rows { if let name = name(row), !names.contains(name) { names.append(name) } }
            let more = names.count > separate ? " and others" : ""
            return [MailNotification(
                id: "several " + first.key.account.rawValue, title: "\(rows.count) new messages", body: names.prefix(separate).joined(separator: ", ") + more, message: nil)]
        }
        // The newest goes last, so it ends up on top.
        return rows.reversed().map { row in
            MailNotification(
                id: "\(row.account.rawValue) \(row.id.rawValue)", title: name(row) ?? "New message",
                body: detail == .sender ? "New message" : row.subject.isEmpty ? "No subject" : line(row.subject), message: row.key)
        }
    }

    private static func name(_ row: MessageRow) -> String? { row.sender.map { line($0.displayName) }.flatMap { $0.isEmpty ? nil : $0 } }

    /// The sender chooses these, so keep them to one short line.
    private static func line(_ text: String) -> String {
        let visible = text.unicodeScalars.map { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format ? " " : Character($0) }
        return String(String(visible).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(150))
    }
}

/// Shows notifications. The app has the real one, because it only works in an app.
@MainActor
public protocol MailNotifier: AnyObject {
    /// Asks the user once. After that, it's up to the System Settings.
    func requestPermission() async -> Bool
    func show(_ notifications: [MailNotification])
}
