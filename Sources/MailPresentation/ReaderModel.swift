import Foundation
import MailEngine
import Observation

/// One message in the reading pane. Its row says who wrote it, when and to whom, and the contents load when
/// it's opened.
@MainActor @Observable
public final class MessageModel: Identifiable {
    public nonisolated let id: MessageKey
    public fileprivate(set) var row: MessageRow
    public private(set) var isOpen = false
    public private(set) var contents: ReadableMessage?
    /// Its contents couldn't be loaded so far. It goes on trying.
    public private(set) var isHeldUp = false
    /// The user asked for this message's images. Forgotten once another row is selected.
    public var showsRemoteImages = false
    /// WebKit has drawn its contents, which takes a moment. Until then something stands in for them.
    public var isDrawn = false
    /// All of its headers, once asked for. `""` while they load, and `nil` if they couldn't be.
    public private(set) var headers: String??
    @ObservationIgnored private let session: AccountSession
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ row: MessageRow, in session: AccountSession) {
        id = row.key
        self.row = row
        self.session = session
    }

    /// Nothing of it is missing on screen.
    public var isReady: Bool { !isOpen || isDrawn }

    /// Opens or closes it, when there are others around it.
    public func toggle() {
        isOpen.toggle()
        if isOpen { load() } else { isDrawn = false }
    }

    fileprivate func open() {
        isOpen = true
        if contents == nil { load() }
    }

    /// Tries until it works, at once when the connection is back.
    public func load() {
        guard task == nil else { return }
        task = Task {
            defer { task = nil }
            var pause = Duration.seconds(1)
            while true {
                do {
                    let message = try await session.opener.open(row)
                    guard !Task.isCancelled else { return }
                    (contents, isHeldUp) = (message, false)
                    break
                } catch {
                    // A message that's already on screen is better than none.
                    guard !Task.isCancelled, contents == nil else { return }
                    isHeldUp = true
                    await session.reconnection(within: pause)
                    guard !Task.isCancelled else { return }
                    pause = min(pause * 2, .seconds(30))
                }
            }
            if row.isUnread, isOpen { try? await session.account.apply([.markRead(true)], to: [row.id]) }
        }
    }

    fileprivate func stop() { task?.cancel() }

    /// Opens it again if different keys could make a difference.
    fileprivate func keysChanged() {
        guard let contents, contents.security.encryption != .none || contents.security.signature != .none else { return }
        load()
    }

    /// Fetches the headers for "Show All Headers", once.
    public func loadHeaders() async {
        if case .some(.some) = headers { return }
        headers = .some("")
        let found = try? await session.account.headers(of: row.id)
        headers = .some(found)
    }

    public func download(_ attachment: MessageContent.Attachment) async throws -> Data {
        if let data = await contents?.localData(of: attachment) { return data }
        return try await session.account.download(attachment.id)
    }
}

/// What the reading pane shows for one selected row. It starts with what the list knows, and the rest is added
/// to it.
@MainActor @Observable
public final class ReaderPage: Identifiable {
    /// Counts up, so newer ones are greater.
    public nonisolated let id: Int
    /// Newest first. The engine limits how many there are, and `earlier` says how many it left out.
    public fileprivate(set) var messages: [MessageModel]
    public fileprivate(set) var earlier: Int
    /// Mail that came in above what the user is reading, until they've been there.
    public private(set) var arrived: Set<MessageKey> = []
    /// There's only one message, or only one that the user knows of.
    public private(set) var isAlone: Bool
    /// The message that was at the top before others were put above it, until the view has scrolled along.
    @ObservationIgnored public var held: MessageKey?
    /// The message that it was opened with. It may not be the newest any more.
    public let shown: MessageKey
    /// Its first moment has passed. Until then, what would move when a text arrives stays out of sight,
    /// because that's usually right away.
    public private(set) var isSettled = false
    /// The message before it was on white, also in dark mode. Staying on that until the text is here avoids a flash.
    public let startsOnWhite: Bool
    /// How many more messages the list knows of that are still on their way.
    public private(set) var awaited = 0
    fileprivate let session: AccountSession, conversation: Int
    /// What the row in the list stood for. None of it is news, also if it turns up late.
    private let expected: Set<MessageKey>
    /// The whole conversation has been here.
    private var isWhole = false
    /// The messages that the user will want to read have been opened.
    private var hasOpened = false
    /// When the newest message was received that was there at first. Anything older isn't new.
    private var newest = Date.distantPast
    private static let maxOpen = 10
    private static var count = 0

    fileprivate init(_ row: MessageRow, _ session: AccountSession, _ conversation: Int, after last: ReaderPage?) {
        Self.count += 1
        id = Self.count
        (messages, earlier, isAlone, shown, expected) = ([], 0, false, row.key, Set(row.keys))
        (self.session, self.conversation) = (session, conversation)
        startsOnWhite = last.map { $0.only?.contents?.document.isOnWhite ?? $0.startsOnWhite } ?? false
    }

    /// The one to show while `isAlone`.
    public var only: MessageModel? { messages.first { !arrived.contains($0.id) } ?? messages.first }

    /// The user is at the top, where new mail is.
    public func showArrived() {
        held = nil
        if !arrived.isEmpty { arrived = [] }
        updateIsAlone()
    }

    public func settle() { if !isSettled { isSettled = true } }

    /// Nothing is missing. Costs the same for every mailbox, as the number of messages is limited.
    public var isReady: Bool { awaited == 0 && messages.allSatisfy(\.isReady) }

    fileprivate func update(_ snapshot: ConversationSnapshot) {
        let known = Dictionary(messages.map { ($0.id, $0) }) { first, _ in first }, first = messages.first?.id
        let new = snapshot.messages.reversed().map { row in
            guard let model = known[row.key] else { return MessageModel(row, in: session) }
            if model.row != row { model.row = row }
            return model
        }
        let isNowWhole = snapshot.isComplete && !isWhole
        if isNowWhole { isWhole = true }
        if earlier != snapshot.earlier { earlier = snapshot.earlier }
        if new.map(\.id) != messages.map(\.id) { place(new, known: known) }
        let left = isWhole || snapshot.problem != nil ? 0 : max(0, expected.count - messages.count)
        if awaited != left { awaited = left }

        // Its text takes longest, so don't wait for the rest first.
        if first == nil { messages.first { $0.id == shown }?.open() }
        if isNowWhole || !hasOpened && snapshot.problem != nil {
            hasOpened = true
            openFirst(below: first)
        }
        // A message that's the only one left has nothing around it to stay closed for.
        if hasOpened, messages.count == 1, earlier == 0, !messages[0].isOpen { messages[0].toggle() }
    }

    private func place(_ new: [MessageModel], known: [MessageKey: MessageModel]) {
        guard let first = messages.first?.id else {
            messages = new
            newest = new.map(\.row.receivedAt).max() ?? .distantPast
            return updateIsAlone()
        }
        // Drafts aren't news, and neither is what the user sent, which is never unread.
        let news = new.filter {
            known[$0.id] == nil && !expected.contains($0.id) && $0.row.receivedAt >= newest && $0.row.isUnread && !$0.row.isDraft
        }.map(\.id)
        if new.first?.id != first, new.contains(where: { $0.id == first }) { held = first }
        let left = Set(new.map(\.id))
        messages.forEach { if !left.contains($0.id) { $0.stop() } }
        messages = new
        let unseen = new.count == 1 ? [] : arrived.union(news).intersection(left)
        if arrived != unseen { arrived = unseen }
        updateIsAlone()
    }

    private func updateIsAlone() {
        // A message that fills the pane stays as it is until the user wants to see the new ones. One whose
        // conversation is still on its way doesn't fill it, so that it needn't move when the others come.
        let new = earlier == 0 && messages.count - (isAlone ? arrived.count : 0) == 1 && (isAlone || isWhole || expected.count <= 1)
        if isAlone != new { isAlone = new }
    }

    /// Opens what the user will want to read: the message they chose, everything new, and the newest. If the
    /// page is already being read, what turned up above `first` stays closed, so that it doesn't push it down.
    private func openFirst(below first: MessageKey? = nil) {
        let unread = Set(messages.filter(\.row.isUnread).prefix(Self.maxOpen).map(\.id))
        let newest = messages.first { !$0.row.isDraft } ?? messages.first
        let above = first.flatMap { first in messages.firstIndex { $0.id == first } } ?? 0
        for (index, model) in messages.enumerated() where unread.contains(model.id) || model.id == shown || model.id == newest?.id {
            // An answer to the newest one needs its contents.
            if index >= above { model.open() } else if model.id == newest?.id, model.contents == nil { model.load() }
        }
    }

    fileprivate func stop() { messages.forEach { $0.stop() } }
}

/// Shows the selected message, with the rest of its conversation if the list groups them. It's there as soon as
/// it's chosen, with what's already on this device. Only what isn't has to load.
@MainActor @Observable
public final class ReaderModel {
    public enum State { case empty, loading, loaded(ReadableMessage) }

    public private(set) var page: ReaderPage?
    public var messages: [MessageModel] { page?.messages ?? [] }
    public var earlier: Int { page?.earlier ?? 0 }
    public var shown: MessageKey? { page?.shown }

    @ObservationIgnored private var task: Task<Void, Never>?

    /// The newest message, which is the one to answer. An unfinished draft doesn't count, and neither does
    /// mail that the user hasn't seen yet.
    public var newest: MessageModel? {
        let seen = messages.filter { page?.arrived.contains($0.id) != true }
        return seen.first { !$0.row.isDraft } ?? seen.first
    }

    /// How far the message to answer is.
    public var state: State { newest.map { $0.contents.map(State.loaded) ?? .loading } ?? .empty }

    func open(_ row: MessageRow, in session: AccountSession, _ query: ListQuery) {
        task?.cancel()
        task = Task { [weak self] in
            let conversation = await session.account.openConversation(row, in: query)
            await self?.follow(conversation, row, session)
            await session.account.closeConversation(conversation.id)
        }
    }

    /// The first snapshot is what's in memory, so it's there at once. Nothing here may wait for the server.
    private func follow(_ conversation: MailAccount.OpenConversation, _ row: MessageRow, _ session: AccountSession) async {
        guard !Task.isCancelled else { return }
        let new = ReaderPage(row, session, conversation.id, after: page)
        for await snapshot in conversation.snapshots {
            // Another message may have been chosen.
            guard !Task.isCancelled else { break }
            new.update(snapshot)
            guard page !== new else { continue }
            page?.stop()
            page = new
        }
    }

    func close() {
        task?.cancel()
        page?.stop()
        if page != nil { page = nil }
    }

    public func showEarlier() {
        guard let page else { return }
        Task { await page.session.account.showEarlier(in: page.conversation) }
    }

    func keysChanged() { messages.forEach { $0.keysChanged() } }
}
