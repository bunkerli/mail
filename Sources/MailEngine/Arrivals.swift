import Foundation

/// Notices new mail in an account's inbox while Bunkerli Mail runs. It looks at the newest messages each time mail
/// comes or goes, so it also finds what arrived while there was no connection.
public actor Arrivals {
    static let checked = 30

    /// What was in the inbox when it was last looked at.
    struct Seen: Codable, Equatable {
        var ids: Set<MessageID> = []
        /// Anything older was moved to the inbox, and isn't new.
        var newest = Date.distantPast
    }

    private let account: MailAccount
    /// iOS ends apps, and then starts them again to look for mail. So what was seen has to outlast that.
    private let remembers: Bool
    private var seen: Seen?

    public init(account: MailAccount, remembers: Bool = false) {
        self.account = account
        self.remembers = remembers
    }

    /// Calls `report` with new unread messages, newest first, until it's cancelled. What's there at first
    /// isn't new.
    public func follow(_ report: @Sendable ([MessageRow]) async -> Void) async {
        for await _ in await account.moves() {
            let new = await check()
            guard !Task.isCancelled else { return }
            if !new.isEmpty { await report(new) }
        }
    }

    /// Looks for new unread messages once. None is ever returned twice.
    public func check() async -> [MessageRow] {
        if seen == nil, remembers, let saved = await account.cache?.seen(), seen == nil { seen = saved }
        guard let inbox = await account.currentLabels.id(of: .inbox), let rows = try? await account.newest(Self.checked, in: inbox) else { return [] }
        let new = seen.map { seen in rows.filter { !seen.ids.contains($0.id) && $0.receivedAt >= seen.newest && $0.isUnread && !$0.isDraft } } ?? []
        let old = seen ?? Seen()
        let next = Seen(ids: (old.ids.count < 1_000 ? old.ids : []).union(rows.map(\.id)), newest: max(old.newest, rows.first?.receivedAt ?? .distantPast))
        guard next != seen else { return new }
        seen = next
        if remembers { await account.cache?.save(next) }
        return new
    }
}
