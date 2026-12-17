import Foundation
import MailCrypto

/// Keys found for one address, apart from those the user has added.
struct FoundKeys: Codable, Sendable, Equatable {
    /// Published by the mail domain.
    var published: Data?
    var publishedCheckedAt: Date?
    /// Came along with a message (Autocrypt).
    var received: Data?
    var receivedAt: Date?
    /// Signed a message that was checked, and has been vouched for by a trusted authority.
    var certificate: Data?
    var certificateAt: Date?
}

/// Whether a message goes out encrypted, as far as anyone needs to know.
public enum EncryptionStatus: Sendable, Equatable {
    public enum Obstacle: Sendable, Equatable {
        /// The user has no key to read their own copy with.
        case noOwnKey
        case noKey(for: [String])
        /// Some can only read one kind of encrypted mail, some only the other.
        case noCommonKind
        /// S/MIME would show everyone who the hidden recipients are.
        case hiddenRecipients
    }

    /// There are no recipients yet, or their keys are still being looked for.
    case undecided
    case encrypted(hidesSubject: Bool)
    case notEncrypted(Obstacle)
}

/// Which recipients could be sent encrypted mail, whether or not this message will be.
public struct RecipientKeys: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        /// Only the first few of each.
        public var names: [String] = [], missing: [String] = []
        public var found = 0, total = 0
    }
    public var to = Field(), cc = Field(), bcc = Field()
    public init() {}
}

/// What it takes to encrypt one message.
enum EncryptionPlan: Sendable {
    case undecided
    case none(EncryptionStatus.Obstacle)
    case openPGP(recipients: [Data], hidden: [Data], own: KeyStore.Own)
    case smime(recipients: [Data], own: KeyStore.Own)

    func status(of draft: Draft) -> EncryptionStatus {
        switch self {
        case .undecided: .undecided
        case .none(let obstacle): .notEncrypted(obstacle)
        case .openPGP: .encrypted(hidesSubject: true)
        case .smime: .encrypted(hidesSubject: draft.hidesSubject)
        }
    }

    var isEncrypted: Bool { switch self { case .openPGP, .smime: true; case .undecided, .none: false } }
}

/// Finds the keys of the people the user writes to, and decides whether a message can be encrypted.
///
/// Keys the user added come first, then what the recipient's own domain publishes, and then what came
/// with their mail. Nobody else is asked. Nothing here may ever hold up reading or unencrypted mail.
public actor KeyFinder {
    private struct Keys { var openPGP: Data?, smime: Data? }

    private static let day: TimeInterval = 86_400

    nonisolated let store: KeyStore
    private let cache: MailCache?
    private let directory: (any KeyDirectory)?
    private let now: @Sendable () -> Date
    /// Used when there's no cache, and to avoid reading it all the time.
    private var known: [String: FoundKeys] = [:]
    private var failedAt: [String: Date] = [:]
    private var lookups: [String: Task<Void, Never>] = [:]

    public init(store: KeyStore, cache: MailCache?, directory: (any KeyDirectory)? = WebKeyDirectory()) {
        self.init(store: store, cache: cache, directory: directory, now: { .now })
    }

    init(store: KeyStore, cache: MailCache?, directory: (any KeyDirectory)?, now: @escaping @Sendable () -> Date) {
        self.store = store; self.cache = cache; self.directory = directory; self.now = now
    }

    // MARK: - Deciding

    /// Waits up to `limit` for keys that haven't been looked up yet. Looks nothing up if it's `nil`.
    func plan(for draft: Draft, waitingUpTo limit: Duration?) async -> EncryptionPlan {
        let lists = [draft.to, draft.cc, draft.bcc].map(AddressList.parse)
        let visible = Self.unique(lists[0].addresses + lists[1].addresses)
        let hidden = Self.unique(lists[2].addresses).filter { !visible.contains($0) }
        guard lists.allSatisfy(\.invalid.isEmpty), !(visible + hidden).isEmpty, let from = draft.from else { return .undecided }
        let own = await store.own(for: from.email)
        // Without a key of their own, the user couldn't read what they sent.
        guard own.openPGP != nil || own.smime != nil else { return .none(.noOwnKey) }
        if own.openPGP != nil, let limit { await lookUp(visible + hidden, waitingUpTo: limit) }

        var keys: [String: Keys] = [:]
        for address in visible + hidden { keys[address] = await self.keys(of: address) }
        var problems: [[String]] = []
        if let secret = own.openPGP {
            let missing = (visible + hidden).filter { keys[$0]?.openPGP == nil }
            if missing.isEmpty {
                return .openPGP(
                    recipients: visible.compactMap { keys[$0]?.openPGP } + [secret.key], hidden: hidden.compactMap { keys[$0]?.openPGP }, own: own)
            }
            problems.append(missing)
        }
        if let identity = own.smime {
            let missing = (visible + hidden).filter { keys[$0]?.smime == nil }
            if missing.isEmpty {
                guard hidden.isEmpty else { return .none(.hiddenRecipients) }
                return .smime(recipients: visible.compactMap { keys[$0]?.smime } + [identity.certificate], own: own)
            }
            problems.append(missing)
        }
        // Name those who can't be reached either way, if there are any.
        let always = problems.dropFirst().reduce(problems[0]) { left, right in left.filter(right.contains) }
        return .none(always.isEmpty ? .noCommonKind : .noKey(for: always))
    }

    /// Looks for the keys of everyone the message is for, also if the user has none of their own yet.
    func recipientKeys(for draft: Draft, waitingUpTo limit: Duration) async -> RecipientKeys {
        let lists = [draft.to, draft.cc, draft.bcc].map { AddressList.parse($0).addresses }
        await lookUp(Self.unique(lists.flatMap { $0 }), waitingUpTo: limit)
        var result = RecipientKeys()
        for (list, field) in zip(lists, [\RecipientKeys.to, \.cc, \.bcc]) {
            var seen: Set<String> = []
            for address in list.prefix(200) where seen.insert(address.email.lowercased()).inserted {
                let keys = await keys(of: address.email.lowercased())
                let name = String(address.displayName.prefix(60))
                result[keyPath: field].total += 1
                if keys.openPGP != nil || keys.smime != nil {
                    result[keyPath: field].found += 1
                    if result[keyPath: field].names.count < 5 { result[keyPath: field].names.append(name) }
                } else if result[keyPath: field].missing.count < 5 {
                    result[keyPath: field].missing.append(name)
                }
            }
        }
        return result
    }

    private static func unique(_ addresses: [MailAddress]) -> [String] {
        var seen: Set<String> = []
        return addresses.map { $0.email.lowercased() }.filter { seen.insert($0).inserted }
    }

    private func keys(of address: String) async -> Keys {
        let added = await store.certificates(for: address)
        let found = await self.found(address)
        return Keys(
            openPGP: added.openPGP ?? [found.published, found.received].compactMap { $0 }.first { OpenPGP.canEncrypt(to: $0) },
            smime: added.smime ?? found.certificate.flatMap { SMIME.canEncrypt(to: $0) ? $0 : nil })
    }

    private func found(_ address: String) async -> FoundKeys {
        if let keys = known[address] { return keys }
        let saved = await cache?.keys(of: address) ?? FoundKeys()
        // Something may have been learned while the cache was being read.
        if let keys = known[address] { return keys }
        known[address] = saved
        return saved
    }

    private func save(_ address: String, _ change: (inout FoundKeys) -> Void) async {
        _ = await found(address)
        change(&known[address, default: FoundKeys()])
        if let cache, let keys = known[address] { await cache.save(keys, of: address) }
    }

    // MARK: - Looking up

    private func lookUp(_ addresses: [String], waitingUpTo limit: Duration) async {
        guard let directory else { return }
        var tasks: [Task<Void, Never>] = []
        // More recipients than this are a mailing, and one without a key settles it.
        for address in addresses.prefix(50) where await needsLookup(address) {
            if let running = lookups[address] { tasks.append(running); continue }
            let task = Task {
                await ask(directory, for: address)
                lookups[address] = nil
            }
            lookups[address] = task
            tasks.append(task)
        }
        guard !tasks.isEmpty else { return }
        // Slow ones carry on without anyone waiting, and count next time.
        let (finished, signal) = AsyncStream.makeStream(of: Void.self)
        let all = Task { [tasks] in
            for task in tasks { await task.value }
            signal.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            signal.finish()
        }
        for await _ in finished {}
        timer.cancel()
        all.cancel()
    }

    private func needsLookup(_ address: String) async -> Bool {
        if await store.certificates(for: address).openPGP != nil { return false }
        if let failed = failedAt[address], now().timeIntervalSince(failed) < 600 { return false }
        let found = await self.found(address)
        guard let checked = found.publishedCheckedAt else { return true }
        return now().timeIntervalSince(checked) > (found.published == nil ? Self.day : 7 * Self.day)
    }

    private func ask(_ directory: any KeyDirectory, for address: String) async {
        do {
            let answer = try await directory.openPGPKey(for: address)
            let key = await Self.usableKey(in: answer, for: address)
            failedAt[address] = nil
            let time = now()
            await save(address) { found in
                found.published = key
                found.publishedCheckedAt = time
            }
        } catch {
            // What was found before stays, so cutting the connection can't turn encryption off.
            failedAt[address] = now()
        }
    }

    /// Domains may answer with anything, so the key has to name the address and be usable.
    @concurrent
    private static func usableKey(in answer: Data?, for address: String) async -> Data? {
        guard let answer, let keys = try? OpenPGP.readKeys(answer, password: "") else { return nil }
        return keys.first { $0.names.compactMap(KeyStore.email).contains(address) && OpenPGP.canEncrypt(to: $0.data) }?.data
    }

    // MARK: - Learning

    /// Remembers the key or certificate that came with a message the user opened.
    func learn(from message: MessageContent, certificate: Data?) async {
        guard message.from.count == 1, let sender = AddressList.normalized(message.from[0].email)?.lowercased() else { return }
        // A message can claim any date. One from the future would keep out every later key.
        let date = min(message.sentAt ?? .distantPast, now())
        let before = await found(sender)
        if let key = message.senderKey, key != before.received, date >= before.receivedAt ?? .distantPast,
            let usable = await Self.usableKey(in: key, for: sender) {
            await save(sender) { found in
                found.received = usable
                found.receivedAt = date
            }
        }
        if let certificate, certificate != before.certificate, date >= before.certificateAt ?? .distantPast, SMIME.canEncrypt(to: certificate) {
            await save(sender) { found in
                found.certificate = certificate
                found.certificateAt = date
            }
        }
    }
}
