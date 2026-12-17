import Foundation

/// Who a message is from and who got it, and nothing else about it.
public struct Correspondence: Sendable {
    let id: MessageID
    let from: [MailAddress]
    /// Everyone it went to, also in Cc and Bcc.
    let to: [MailAddress]
    let deliveredTo: [String]
    let relay: Relay?
    let date: Date
    let flags: MessageFlags
}

/// Someone to write to.
public struct KnownAddress: Sendable, Equatable {
    /// Where mail to them goes. If a forwarding service hides the user from them, that's the service's
    /// address for them, never their own.
    public let address: MailAddress
    /// Their own address, if a forwarding service says what it is.
    public let realAddress: String?
    public let service: Relay.Service?
    /// The address of the user's that they know, if it's one to write from.
    public let sender: MailIdentity?
    /// That address, also if the user can't write from it any more.
    public let knows: String?
    /// They know the user only by an alias.
    public let isAlias: Bool
    public let account: AccountID
}

/// A way to complete what's being typed.
public struct AddressSuggestion: Sendable, Equatable {
    public let person: KnownAddress
    /// What comes before it in the field, and stays.
    public let before: String
    /// The whole field after choosing it.
    public let completed: String
}

/// The people in one account's mail, from all of it.
///
/// The first time, it goes through the whole mailbox in the background, newest mail first, and reads only
/// the addresses. After that it follows what changes. The result is kept encrypted in the cache. Someone
/// is forgotten together with the last message that names them, and nothing typed is sent to a server.
public actor AddressBook {
    enum Limits {
        static let messagesPerPage = 500, recipientsPerMessage = 100, noted = 200
        /// Enough to start suggesting people while the rest loads.
        static let enough = 1_000
        /// Beyond this many, the oldest are read from the server again after each start.
        static let saved = 500_000
        static let suggestions = 6, queryLength = 100, fieldLength = 20_000, fieldAddresses = 100
        static let changeRounds = 50
        /// Servers limit how much they answer in a minute, and this isn't urgent.
        static let pause: Duration = .milliseconds(150)
        static let delay: Duration = .seconds(3), betweenChanges: Duration = .seconds(5)
    }

    /// What's kept of a message. The addresses are in lowercase and usable.
    struct Message: Codable, Equatable {
        let id: MessageID
        let date: Date
        /// Among the sent mail. A message elsewhere that claims to be from the user may be a forgery.
        let isSent: Bool
        let from: MailAddress
        let to: [MailAddress]
        let deliveredTo: [String]
        let relay: Relay?
    }

    struct Position: Codable, Equatable {
        /// Everything up to this point in the server's history is included.
        var token: SyncToken?
        var pages = 0
        /// All mail has been looked through, not just the newest.
        var isComplete = false
    }

    private struct Person {
        let known: KnownAddress
        let rank: Rank
        /// Every word that can be typed to find them, without accents.
        let words: [String]
    }

    /// People the user has written to come first, and within that whoever there was mail with last.
    fileprivate struct Rank: Comparable {
        let isWrittenTo: Bool
        let date: Date
        let email: String
        static func < (a: Rank, b: Rank) -> Bool {
            if a.isWrittenTo != b.isWrittenTo { return a.isWrittenTo }
            return a.date == b.date ? a.email < b.email : a.date > b.date
        }
    }

    private let backend: any MailBackend
    private let account: MailAccount
    private let outbox: Outbox
    private var position = Position()
    private var messages: [MessageID: (message: Message, page: Int)] = [:]
    private var pages: [[MessageID]] = []
    private var unsaved: Set<Int> = []
    /// Each address and name is kept once, however many messages it's in.
    private var strings: Set<String> = []
    /// Sent from here, perhaps a moment ago. It may be among the sent mail too.
    private var noted: [Message] = []

    private var people: [String: Person] = [:]
    private var ranked: [Person] = []
    private var builtWith: (rules: AliasRules, identities: [MailIdentity])?
    private var hasRestored = false
    private var isReady = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var refreshing: Task<Void, Never>?

    public init(account: MailAccount, outbox: Outbox) {
        backend = outbox.backend; self.account = account; self.outbox = outbox
    }

    var messageCount: Int { messages.count }

    // MARK: - Collecting

    /// Keeps up with the mailbox until it's cancelled.
    public func follow() async {
        // Let the mail on screen load first.
        try? await Task.sleep(for: Limits.delay)
        for await _ in await account.moves() {
            guard !Task.isCancelled else { return }
            await refresh()
            try? await Task.sleep(for: Limits.betweenChanges)
        }
    }

    /// Brings it up to date with the server. Without a connection, what's there stays.
    public func refresh() async {
        let task = refreshing ?? Task(priority: .utility) {
            defer { refreshing = nil }
            await restore()
            try? await update()
            becomeReady()
        }
        refreshing = task
        await task.value
    }

    /// Waits until there's something to suggest, or no way to get it.
    public func ready() async {
        if !isReady {
            if refreshing == nil { Task { await refresh() } }
            await withCheckedContinuation { waiting.append($0) }
        }
        await build()  // So the first key press doesn't have to wait for it.
    }

    private func becomeReady() {
        isReady = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    private func restore() async {
        guard !hasRestored else { return }
        hasRestored = true
        guard let cache = account.cache, var saved = await cache.peoplePosition() else { return }
        for number in 0..<saved.pages {
            let page = await cache.people(page: number)
            // Without it, some messages are missing, so look through the list again.
            if page == nil { saved.isComplete = false }
            pages.append([])
            for message in page ?? [] { insert(message, page: number) }
        }
        position = saved
        unsaved = []
        if saved.isComplete || messages.count >= Limits.enough { becomeReady() }
    }

    private func update() async throws {
        var labels = await account.currentLabels
        if labels.labels.isEmpty { labels = LabelSnapshot(labels: try await backend.labels(), version: 1) }
        do { try await catchUp(labels) } catch BackendError.cannotCalculateChanges {
            // The same ids may belong to other messages now.
            (position, messages, pages, strings, unsaved) = (Position(), [:], [], [], [])
        }
        guard !position.isComplete else { return }
        if position.token == nil { position.token = try await backend.currentToken() }
        let ids = try await allMessages(labels), known = Set(ids)
        remove(messages.keys.filter { !known.contains($0) })
        for chunk in ids.filter({ messages[$0] == nil }).chunked(Limits.messagesPerPage) {
            try await load(chunk, labels)
            await save()
            if messages.count >= Limits.enough { becomeReady() }
            try await Task.sleep(for: Limits.pause)
        }
        position.isComplete = true
        await save()
        try await catchUp(labels)
    }

    /// Applies what happened since the last time.
    private func catchUp(_ labels: LabelSnapshot) async throws {
        var rounds = 0
        while let since = position.token {
            rounds += 1
            guard rounds <= Limits.changeRounds else { throw BackendError.cannotCalculateChanges }
            let changes = try await backend.changes(since: since)
            remove(changes.removed)
            // Those that were only changed may have moved to the trash, or back.
            for chunk in Array(Set(changes.updated).subtracting(changes.removed).union(changes.added)).chunked(Limits.messagesPerPage) { try await load(chunk, labels) }
            position.token = changes.token
            if changes.token != since || !unsaved.isEmpty { await save() }
            if !changes.hasMore { return }
        }
    }

    /// The ids of everything but drafts, trash and junk, newest first.
    private func allMessages(_ labels: LabelSnapshot) async throws -> [MessageID] {
        let hidden = [MailLabel.Role.trash, .junk, .drafts].compactMap(labels.id(of:)).map(ListQuery.Filter.label)
        let query = ListQuery(hidden.isEmpty ? .all([]) : .none(hidden), groupsConversations: false)
        var ids: [MessageID] = []
        for attempt in 1...3 {
            ids = []
            var version: String?, isSteady = true
            while true {
                let window = try await backend.window(of: query, offset: ids.count, limit: 5_000)
                if let version, version != window.version { isSteady = false }
                version = window.version
                ids += window.ids
                if window.ids.isEmpty || ids.count >= window.total { break }
            }
            // If something came or went in between, a message may have slipped through.
            if isSteady || attempt == 3 { break }
        }
        return ids
    }

    private func load(_ ids: [MessageID], _ labels: LabelSnapshot) async throws {
        let hidden = [MailLabel.Role.trash, .junk, .drafts].compactMap(labels.id(of:)), sent = labels.id(of: .sent)
        var missing = Set(ids)
        for item in try await backend.correspondence(of: ids) {
            guard !item.flags.keywords.contains(Keyword.draft), !hidden.contains(where: item.flags.labels.contains),
                let from = item.from.first.flatMap(usable)
            else { continue }
            missing.remove(item.id)
            let isSent = sent.map(item.flags.labels.contains) ?? false
            let message = Message(
                id: item.id, date: item.date, isSent: isSent, from: from,
                // Names are only needed from what the user wrote.
                to: item.to.prefix(Limits.recipientsPerMessage).compactMap { usable(isSent ? $0 : MailAddress(name: nil, email: $0.email)) },
                deliveredTo: item.deliveredTo.map(shared), relay: item.relay)
            guard messages[item.id]?.message != message else { continue }
            remove([item.id])
            if pages.last.map({ $0.count >= Limits.messagesPerPage }) ?? true { pages.append([]) }
            insert(message, page: pages.count - 1)
        }
        remove(Array(missing))
    }

    private func insert(_ message: Message, page: Int) {
        messages[message.id] = (message, page)
        pages[page].append(message.id)
        unsaved.insert(page)
        builtWith = nil
    }

    private func remove(_ ids: [MessageID]) {
        for (page, ids) in Dictionary(grouping: ids.filter { messages[$0] != nil }, by: { messages[$0]!.page }) {
            let gone = Set(ids)
            pages[page].removeAll(where: gone.contains)
            for id in ids { messages[id] = nil }
            unsaved.insert(page)
            builtWith = nil
        }
    }

    private func save() async {
        guard let cache = account.cache else { return unsaved = [] }
        let last = Limits.saved / Limits.messagesPerPage
        position.pages = min(pages.count, last)
        var changed: [Int: [Message]] = [:]
        for page in unsaved where page < last { changed[page] = pages[page].compactMap { messages[$0]?.message } }
        unsaved = []
        var saved = position
        if pages.count > last { saved.isComplete = false }
        // The position may only be saved together with what it stands for, so try these again next time.
        if await !cache.save(people: changed, saved) { unsaved.formUnion(changed.keys) }
    }

    private func shared(_ text: String) -> String { strings.insert(text).memberAfterInsert }

    private func usable(_ address: MailAddress) -> MailAddress? {
        AddressList.normalized(address.email).map { MailAddress(name: Self.name(address).map(shared), email: shared($0.lowercased())) }
    }

    /// Remembers who a message was just sent to, before it's among the sent mail.
    public func note(from: MailIdentity?, to fields: [String]) {
        guard let from else { return }
        let people = fields.flatMap { AddressList.parse(String($0.prefix(Limits.fieldLength))).addresses }.compactMap(usable)
        let message = Message(
            id: MessageID(rawValue: ""), date: .now, isSent: true, from: MailAddress(name: nil, email: from.email.lowercased()), to: people, deliveredTo: [], relay: nil)
        noted = (noted + [message]).suffix(Limits.noted)
        builtWith = nil
    }

    // MARK: - People

    private struct Found {
        /// The newest name counts, and one that the user wrote more than one that they chose themselves.
        var name: (text: String, isSent: Bool, date: Date)?
        var lastWritten: Date?, last = Date.distantPast
        /// The user's address in the newest message to them.
        var writtenFrom: String?
        /// Which of the user's addresses they've written to.
        var knowsMain = false, knows: (address: String, date: Date)?
        var origin: (AliasOrigin, date: Date)?

        mutating func add(name new: String?, isSent: Bool, _ date: Date) {
            guard let new else { return }
            if let name, (name.isSent && !isSent) || (name.isSent == isSent && name.date >= date) { return }
            name = (new, isSent, date)
        }
    }

    private func build() async {
        let rules = await account.aliasRules, identities = await outbox.currentIdentities()
        if let builtWith, builtWith.rules == rules, builtWith.identities == identities { return }
        var found: [String: Found] = [:]
        for (message, _) in messages.values { Self.add(message, to: &found, rules) }
        for message in noted { Self.add(message, to: &found, rules) }

        var bySender: [String: MailIdentity?] = [:]
        people = [:]
        people.reserveCapacity(found.count)
        for (email, person) in found {
            let service = person.origin?.0.service
            // Whoever has the main address may go on getting mail from it.
            let knows = person.writtenFrom ?? (person.knowsMain ? rules.mainAddress : person.knows?.address)
            let sender: MailIdentity? = knows.flatMap { address in
                if let known = bySender[address] { return known }
                let identity = identities.first { $0.owns(address) }.map { MailIdentity(id: $0.id, name: $0.name, email: address, signature: $0.signature) }
                bySender[address] = identity
                return identity
            }
            // With a service, only its own word for who this is counts.
            let name = service == nil ? person.name?.text : person.origin?.0.sender.flatMap(Self.name) ?? person.name.flatMap { $0.isSent ? $0.text : nil }
            let real = service == nil ? nil : person.origin?.0.sender?.email.lowercased()
            // Nobody reads answers there. If the user has written to one all the same, it's still suggested.
            if person.lastWritten == nil, Self.isAutomatic(real ?? email) { continue }
            let known = KnownAddress(
                address: MailAddress(name: name, email: email), realAddress: real == email ? nil : real, service: service,
                sender: sender, knows: knows ?? person.origin?.0.alias, isAlias: knows.map(rules.isAlias) ?? (service != nil), account: account.id)
            // The service's own address says nothing that anyone would type.
            let address = real ?? email, parts = address.split(separator: "@", maxSplits: 1).map(String.init)
            let words = Self.folded(name ?? "").split { !$0.isLetter && !$0.isNumber }.map(String.init)
                + parts[0].split { ".-_+".contains($0) }.map(String.init) + [address] + parts.suffix(1)
            people[email] = Person(known: known, rank: Rank(isWrittenTo: person.lastWritten != nil, date: person.last, email: email), words: words)
        }
        ranked = people.values.sorted { $0.rank < $1.rank }
        builtWith = (rules, identities)
    }

    private static func add(_ message: Message, to found: inout [String: Found], _ rules: AliasRules) {
        let from = message.from.email, date = message.date
        if message.isSent {
            guard rules.isUser(from) else { return }
            for address in message.to where !rules.isUser(address.email) && Relay.canStart(with: address.email) {
                var person = found[address.email] ?? Found()
                person.add(name: address.name, isSent: true, date)
                if person.lastWritten.map({ $0 <= date }) ?? true { (person.lastWritten, person.writtenFrom) = (date, from) }
                person.last = max(person.last, date)
                found[address.email] = person
            }
            return
        }
        guard !rules.isUser(from), Relay.canStart(with: from) else { return }
        let recipients = message.to.map(\.email)
        let origin = rules.origin(from: from, to: recipients, deliveredTo: message.deliveredTo, through: message.relay)
        guard origin?.service != .firefox else { return }
        var person = found[from] ?? Found()
        person.last = max(person.last, date)
        if let origin, origin.service != nil {
            if person.origin.map({ $0.date < date }) ?? true { person.origin = (origin, date) }
        } else {
            person.add(name: message.from.name, isSent: false, date)
            let mine = (recipients + message.deliveredTo).filter(rules.isUser)
            if mine.contains(rules.mainAddress) { person.knowsMain = true }
            if let address = mine.first, person.knows.map({ $0.date < date }) ?? true { person.knows = (address, date) }
        }
        found[from] = person
    }

    /// `nil` if it only repeats an address, or pretends to be another one.
    private static func name(_ address: MailAddress) -> String? {
        guard let given = address.name, !given.isEmpty else { return nil }
        let visible = given.unicodeScalars.filter { ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
        let name = String(String.UnicodeScalarView(visible)).trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)
        return name.isEmpty || name.contains("@") ? nil : String(name)
    }

    private static func isAutomatic(_ email: String) -> Bool {
        let user = email.prefix { $0 != "@" }.filter { !"-_.".contains($0) }
        return ["noreply", "donotreply", "mailerdaemon", "postmaster", "bounce", "notification", "newsletter", "unsubscribe"].contains { user.contains($0) }
    }

    fileprivate static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// The best ones only, as there's no room for more.
    private func matches(_ query: [String], without taken: Set<String>) async -> [(KnownAddress, Rank)] {
        await build()
        return ranked.lazy.filter { person in
            !taken.contains(person.known.address.email) && query.allSatisfy { word in person.words.contains { $0.hasPrefix(word) } }
        }
        .prefix(Limits.suggestions).map { ($0.known, $0.rank) }
    }

    private func person(_ email: String) async -> KnownAddress? {
        await build()
        return people[email]?.known
    }

    // MARK: - Several accounts together

    /// People whose name or address starts with the last thing in the field. The first book is the one of
    /// the account being written from, and knows best how the user and they know each other.
    @concurrent
    public static func suggestions(for field: String, in books: [AddressBook]) async -> [AddressSuggestion] {
        guard field.utf8.count <= Limits.fieldLength else { return [] }
        let (before, typed) = AddressList.splitLast(field)
        guard !typed.isEmpty, typed.count <= Limits.queryLength, !typed.contains("<") else { return [] }
        let query = folded(typed).split { $0.isWhitespace || $0 == "\"" }.map(String.init)
        guard !query.isEmpty else { return [] }
        let taken = Set(AddressList.parse(before).addresses.map { $0.email.lowercased() })
        var found: [(KnownAddress, Rank)] = [], seen: Set<String> = []
        for book in books {
            for match in await book.matches(query, without: taken) where seen.insert(match.0.address.email).inserted { found.append(match) }
        }
        found.sort { $0.1 < $1.1 }
        return found.prefix(Limits.suggestions).map { person, _ in
            AddressSuggestion(person: person, before: before, completed: before + AddressList.format([person.address]) + ", ")
        }
    }

    /// Who decides which address a new message comes from: the first recipient who knows the user only by
    /// an alias, so that the others don't give it away. Otherwise it's simply the first one.
    @concurrent
    public static func decidesSender(among fields: [String], in books: [AddressBook]) async -> KnownAddress? {
        let emails = fields.flatMap { AddressList.parse(String($0.prefix(Limits.fieldLength))).addresses }.prefix(Limits.fieldAddresses).map { $0.email.lowercased() }
        var first: KnownAddress?
        for (index, email) in emails.enumerated() {
            for book in books {
                guard let known = await book.person(email) else { continue }
                if known.isAlias, known.sender != nil { return known }
                if index == 0, known.sender != nil { first = known }
                break
            }
        }
        return first
    }
}
