import Foundation
import MailEngine
import Observation

/// One window for writing a message. The fields live here while they're being typed in, and each
/// change is passed on to the outbox, which does everything else.
@MainActor @Observable
public final class ComposeModel: Identifiable {
    private enum Step: Sendable { case change(Outbox.Change), move(AccountSession), reached(CheckedContinuation<Void, Never>) }

    /// An address to write from, in one of the accounts.
    public struct Sender: Hashable, Identifiable {
        public let account: AccountStyle
        public let identity: MailIdentity
        public var id: Self { self }
    }

    public enum Recipients: Sendable { case to, cc, bcc }

    public let id: UUID
    /// What the text starts with. The view owns the text after that and reports changes to it.
    public let initialText: String
    /// Answers an encrypted message, which isn't quoted.
    public let leavesOutOriginal: Bool

    /// Where it's sent from. A new message moves along when an address in another account is chosen.
    public private(set) var account: AccountSession
    public private(set) var from: MailIdentity?
    public var to: String { didSet { if to != oldValue { pass(.to(to)) } } }
    public var cc: String { didSet { if cc != oldValue { pass(.cc(cc)) } } }
    public var bcc: String { didSet { if bcc != oldValue { pass(.bcc(bcc)) } } }
    public var subject: String { didSet { if subject != oldValue { pass(.subject(subject)) } } }

    /// People to choose from for what's being typed, and the field it's in.
    public private(set) var suggestions: [AddressSuggestion] = []
    public private(set) var suggestionField: Recipients?
    /// Who the sender's address was chosen for, if Bunkerli Mail did that.
    public private(set) var senderChosenFor: KnownAddress?

    public private(set) var status = DraftStatus()
    /// The window has nothing left to do and should close.
    public private(set) var isFinished = false
    public private(set) var isSending = false

    private var outbox: Outbox { account.outbox }
    @ObservationIgnored private let isMovable: Bool
    @ObservationIgnored private let accounts: () -> [AccountSession]
    @ObservationIgnored private let steps: AsyncStream<Step>.Continuation
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false
    /// Only for a new message, and only until the user chooses an address.
    @ObservationIgnored private var mayChooseSender: Bool
    @ObservationIgnored private var usualSender: Sender?
    @ObservationIgnored private var suggesting: Task<Void, Never>?
    @ObservationIgnored private var loadingPeople: Task<Void, Never>?
    @ObservationIgnored private var typing: (text: String, field: Recipients)?

    init(_ draft: Draft, in account: AccountSession, accounts: @escaping () -> [AccountSession] = { [] }) {
        id = draft.id
        initialText = draft.text
        leavesOutOriginal = draft.leavesOutOriginal
        isMovable = draft.isMovable
        mayChooseSender = draft.isMovable && draft.to.isEmpty && draft.cc.isEmpty && draft.bcc.isEmpty
        from = draft.from
        to = draft.to
        cc = draft.cc
        bcc = draft.bcc
        subject = draft.subject
        self.account = account
        self.accounts = accounts
        let (stream, steps) = AsyncStream.makeStream(of: Step.self)
        self.steps = steps
        // One at a time and in order, because each text change builds on the one before.
        Task.detached { [weak self, id, outbox = account.outbox] in
            var outbox = outbox
            for await step in stream {
                switch step {
                case .change(let change): await outbox.apply(change, to: id)
                case .move(let other):
                    let moved = await outbox.move(id, to: other.outbox)
                    if moved { outbox = other.outbox }
                    await self?.finishMove(to: moved ? other : nil)
                case .reached(let continuation): continuation.resume()
                }
            }
        }
        follow()
        // The addresses may not be known yet when the first message is written.
        if from == nil {
            waiting = Task { [weak self] in
                for await identities in await account.outbox.identities() where !identities.isEmpty {
                    guard let self, self.from == nil else { return }
                    self.from = identities[0]
                    self.pass(.from(identities[0]))
                    await self.chooseSender()
                    return
                }
            }
        }
        loadingPeople = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for book in self?.books ?? [] { group.addTask { await book.ready() } }
            }
            guard let self, !Task.isCancelled else { return }
            // The user may have been faster.
            await self.chooseSender()
            if let typing = self.typing { self.suggest(for: typing.text, in: typing.field) }
        }
    }

    deinit {
        steps.finish()
        following?.cancel()
        waiting?.cancel()
        suggesting?.cancel()
        loadingPeople?.cancel()
    }

    private func follow() {
        following?.cancel()
        following = Task { [weak self, id, outbox] in
            for await status in await outbox.status(of: id) {
                guard let self, !Task.isCancelled else { return }
                self.status = status
            }
        }
    }

    // MARK: - Sender

    /// Only addresses in the same account if the message answers another one there.
    public var senders: [Sender] {
        let all = (isMovable ? accounts() : [account]).flatMap { account in
            account.identities.lazy.filter { !$0.email.hasPrefix("*") }.prefix(100).map { Sender(account: account.style, identity: $0) }
        }
        guard let sender, !all.contains(sender) else { return all }
        return [sender] + all  // Any address at a domain may be allowed, and those aren't all listed.
    }

    public var sender: Sender? { from.map { Sender(account: account.style, identity: $0) } }

    /// The user chose this one, so it stays.
    public func send(from new: Sender) {
        mayChooseSender = false
        senderChosenFor = nil
        use(new)
    }

    /// Any change made after this goes to the new account.
    private func use(_ new: Sender) {
        guard new != sender else { return }
        if new.account.id != account.id {
            guard isMovable, !isMoving, !status.isAddingFiles, let other = accounts().first(where: { $0.id == new.account.id }) else { return }
            isMoving = true
            steps.yield(.move(other))
        }
        from = new.identity
        pass(.from(new.identity))
    }

    public private(set) var isMoving = false

    private func finishMove(to other: AccountSession?) {
        isMoving = false
        if let other {
            account = other
            follow()
            Task { await chooseSender() }  // The recipients may have changed on the way.
        } else if let old = account.identities.first {
            // It stayed where it was, so it needs an address from there. Don't try again by itself.
            mayChooseSender = false
            senderChosenFor = nil
            from = old
            pass(.from(old))
        }
    }

    // MARK: - Recipients

    /// The book of the account it's sent from comes first.
    private var books: [AddressBook] { [account.addressBook] + accounts().filter { $0.id != account.id }.map(\.addressBook) }

    private func text(_ field: Recipients) -> String {
        switch field {
        case .to: to
        case .cc: cc
        case .bcc: bcc
        }
    }

    /// Call when the user typed at the end of a field.
    public func suggest(for text: String, in field: Recipients) {
        suggesting?.cancel()
        typing = (text, field)
        suggesting = Task { [books] in
            let found = await AddressBook.suggestions(for: text, in: books)
            if !Task.isCancelled { (suggestions, suggestionField) = (found, found.isEmpty ? nil : field) }
        }
        if text.last == "," || text.last == ";" { Task { await chooseSender() } }
    }

    /// Call when the user leaves the field, or wants no suggestions.
    public func endSuggestions(leaving: Bool = true) {
        suggesting?.cancel()
        (typing, suggestions, suggestionField) = (nil, [], nil)
        if leaving { Task { await chooseSender() } }
    }

    public func choose(_ suggestion: AddressSuggestion) {
        guard let field = suggestionField else { return }
        // Another key may have been pressed since it was found, but not another recipient added.
        guard text(field).hasPrefix(suggestion.before.trimmingCharacters(in: .whitespaces)) else { return endSuggestions(leaving: false) }
        switch field {
        case .to: to = suggestion.completed
        case .cc: cc = suggestion.completed
        case .bcc: bcc = suggestion.completed
        }
        endSuggestions()
    }

    /// Writes from the address that the recipients know, so that an alias stays one.
    private func chooseSender() async {
        guard mayChooseSender, from != nil, !isFinished else { return }
        let fields = [to, cc, bcc]
        let known = await AddressBook.decidesSender(among: fields, in: books)
        // Something changed in the meantime, and that will lead here again.
        guard mayChooseSender, !isMoving, !status.isAddingFiles, [to, cc, bcc] == fields else { return }
        if usualSender == nil { usualSender = sender }
        if let known, let identity = known.sender, let other = known.account == account.id ? account : accounts().first(where: { $0.id == known.account }) {
            use(Sender(account: other.style, identity: identity))
            senderChosenFor = sender == usualSender ? nil : known
        } else if let usualSender {
            use(usualSender)
            senderChosenFor = nil
        }
    }

    /// Reports an edit. Costs no more than the edit itself, however long the text is.
    public func textChanged(at position: Int, length: Int, to replacement: String) {
        pass(.text(at: position, length: length, with: replacement))
    }

    public func attach(_ files: [URL]) {
        Task {
            // The message may be on its way to another account.
            await catchUp()
            await outbox.attach(files, to: id)
        }
    }

    public func attach(_ copies: [Outbox.FileCopy]) {
        Task {
            await catchUp()
            await outbox.attach(copies, to: id)
        }
    }

    public func remove(_ attachment: Draft.Attachment) {
        Task {
            await catchUp()
            await outbox.removeAttachment(attachment.id, from: id)
        }
    }

    public func send() async {
        guard !isSending, !isFinished else { return }
        isSending = true
        defer { isSending = false }
        await chooseSender()
        let chosen = from
        await catchUp()
        // It couldn't move to the other account, and the user hasn't seen that yet.
        guard from == chosen else { return }
        if await outbox.send(id) {
            isFinished = true
            await account.addressBook.note(from: from, to: [to, cc, bcc])
        }
    }

    public func discard() async {
        isFinished = true
        await catchUp()
        await outbox.discard(id)
    }

    /// Call when the window closes, for whatever reason. Keeps unfinished messages as drafts.
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        if !isFinished {
            await catchUp()
            await outbox.close(id)
        }
        steps.finish()
    }

    /// Waits until the outbox has everything that was typed.
    func catchUp() async {
        await withCheckedContinuation { continuation in
            if case .terminated = steps.yield(.reached(continuation)) { continuation.resume() }
        }
    }

    private func pass(_ change: Outbox.Change) { steps.yield(.change(change)) }
}

/// Puts labels on one message and takes them off.
@MainActor @Observable
public final class LabelPickerModel {
    public private(set) var choices: LabelChoices?
    public var text = "" { didSet { if text != oldValue { update() } } }
    @ObservationIgnored private let labels: LabelSnapshot
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var version: UInt64 = 0

    public init(labels: LabelSnapshot) {
        self.labels = labels
        update()
    }

    private func update() {
        task?.cancel()
        version += 1
        task = Task { [labels, text, version] in
            let found = await LabelChoices.make(from: labels, matching: text, version: version)
            if !Task.isCancelled { choices = found }
        }
    }
}
