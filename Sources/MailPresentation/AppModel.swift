import Foundation
import IMAP
import JMAP
import MailEngine
import Observation

/// The user's accounts: adding them, changing how they look, and removing them.
@MainActor @Observable
public final class AppModel {
    public enum State { case starting, settingUp, ready }
    public enum SignInProblem: Error, Equatable {
        case wrongPassword, notFound, insecure, unreachable, alreadyAdded
        /// Google takes only app passwords from mail programs.
        case needsAppPassword
        /// Gmail is set up to keep "All Mail" from mail programs.
        case hidesAllMail
        /// The address leads to another company's server, which the user should confirm first.
        case confirmHost(String)
    }

    /// Where things are kept, and how to reach servers. Replaced in tests.
    struct Environment {
        var storage: any AccountStorage = CredentialStore()
        var keys: any KeyStorage = KeychainKeyStorage()
        var transport: any HTTPTransport = URLSessionTransport()
        var streams: any ByteStreamOpener = TLSOpener()
        var directory: (any KeyDirectory)? = WebKeyDirectory()
        var cacheFile: (AccountID) -> URL? = { try? MailCache.defaultFile(for: $0) }
        var outboxFile: (AccountID) -> URL? = { try? Outbox.defaultFile(for: $0) }
        var indexFile: (AccountID) -> URL? = { try? GmailBackend.defaultFile(for: $0) }
        var files = AttachmentFiles.shared
        /// How long a sent message can be taken back, in seconds.
        var undoPeriod: TimeInterval = 10
        /// iOS may start the app before the device is unlocked, when the Keychain can't be read yet.
        #if os(iOS)
        var waitsForUnlock = true
        #else
        var waitsForUnlock = false
        #endif
        /// Choices that aren't secret.
        var settings = UserDefaults.standard
    }

    public private(set) var state = State.starting { didSet { if state != oldValue { requestNotifications() } } }
    public private(set) var accounts: [StoredAccount] = []
    /// Everything on screen once there's an account.
    public private(set) var session: SessionModel?
    public private(set) var isSigningIn = false
    public private(set) var problem: SignInProblem?
    public private(set) var keys: KeysModel
    /// Which part of the settings is open.
    public enum SettingsPart: Sendable { case general, accounts, keys }
    public var settingsPart = SettingsPart.accounts
    /// Shows a conversation as one row of the message list.
    public var groupsConversations: Bool {
        didSet {
            environment.settings.set(groupsConversations, forKey: Self.groupingKey)
            session?.groupsConversations = groupsConversations
        }
    }
    private static let groupingKey = "groupsConversations"

    public var messageColors: MessageColors {
        didSet {
            environment.settings.set(messageColors.rawValue, forKey: Self.colorsKey)
            session?.messageColors = messageColors
        }
    }
    private static let colorsKey = "messageColors"

    public var notificationDetail: NotificationDetail {
        didSet {
            environment.settings.set(notificationDetail.rawValue, forKey: Self.notificationKey)
            requestNotifications()
        }
    }
    private static let notificationKey = "notifications"
    /// The user has turned them off for Bunkerli Mail in the System Settings.
    public private(set) var areNotificationsBlocked = false
    @ObservationIgnored public weak var notifier: (any MailNotifier)? { didSet { requestNotifications() } }

    public var showsUnreadCount: Bool { didSet { environment.settings.set(showsUnreadCount, forKey: Self.countKey) } }
    private static let countKey = "showsUnreadCount"
    /// For the Dock icon.
    public var unreadCount: Int { showsUnreadCount ? session?.unreadCount ?? 0 : 0 }

    /// Only once there's an account, when it's clear what it's for.
    private func requestNotifications() {
        guard case .ready = state, notificationDetail != .off, let notifier else { return }
        Task { areNotificationsBlocked = await !notifier.requestPermission() }
    }

    private func arrived(_ rows: [MessageRow]) { notifier?.show(MailNotification.make(for: rows, notificationDetail)) }

    @ObservationIgnored private var environment: Environment
    @ObservationIgnored private var caches: [AccountID: MailCache] = [:]
    @ObservationIgnored private var credentials: [AccountID: PasswordCredential] = [:]
    @ObservationIgnored private var gmail: [AccountID: (access: GmailAccess, backend: GmailBackend)] = [:]
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var starting: Task<Void, Never>?
    /// The app was out of sight, so its connections may have ended.
    @ObservationIgnored private var wasAway = false

    public convenience init() { self.init(environment: Environment()) }

    init(environment: Environment) {
        self.environment = environment
        groupsConversations = environment.settings.object(forKey: Self.groupingKey) as? Bool ?? true
        messageColors = environment.settings.string(forKey: Self.colorsKey).flatMap(MessageColors.init) ?? .adjusted
        notificationDetail = environment.settings.string(forKey: Self.notificationKey).flatMap(NotificationDetail.init) ?? .subject
        showsUnreadCount = environment.settings.object(forKey: Self.countKey) as? Bool ?? true
        keys = KeysModel(store: KeyStore(storage: environment.keys))
    }

    /// Opens the saved accounts, or else `development` ones, which aren't saved. With those, the user's
    /// own keys stay out of reach too, and `testKeys` are used instead.
    public func start(development: [StoredAccount] = [], testKeys: [Data] = []) async {
        guard case .starting = state else { return }
        // On iOS, opening the app and a check in the background can come at the same time.
        let task = starting ?? Task { await open(development, testKeys) }
        starting = task
        await task.value
        starting = nil
    }

    private func open(_ development: [StoredAccount], _ testKeys: [Data]) async {
        // In case it couldn't clean up last time.
        await environment.files.removeAll()
        var saved: [StoredAccount] = []
        if development.isEmpty {
            do { saved = try await environment.storage.load() } catch let error as KeychainError where error.isLocked && environment.waitsForUnlock {
                // Coming to the front tries again.
                return
            } catch {
                // Saving over accounts that can't be read right now would lose them.
                environment.storage = NoStorage()
            }
            if saved.contains(where: { $0.cacheKey == nil }) {
                let before = saved
                for index in saved.indices where saved[index].cacheKey == nil { saved[index].cacheKey = MailCache.makeKey() }
                // A key that can't be saved would make the cache unreadable next time.
                do { try await environment.storage.save(saved) } catch { saved = before }
            }
        } else {
            let testStore = KeyStore(storage: nil)
            for file in testKeys { try? await testStore.importFile(file) }
            keys = KeysModel(store: testStore)
            environment.storage = NoStorage()
            // These accounts write to made-up people, so don't go looking for them.
            environment.directory = nil
            environment.cacheFile = { try? MailCache.defaultFile(for: $0, isDevelopment: true) }
            environment.outboxFile = { try? Outbox.defaultFile(for: $0, isDevelopment: true) }
            environment.indexFile = { try? GmailBackend.defaultFile(for: $0, isDevelopment: true) }
            saved = development
        }
        session = SessionModel(keys: keys.store, groupsConversations: groupsConversations)
        session?.messageColors = messageColors
        for account in saved { open(account) }
        state = accounts.isEmpty ? .settingUp : .ready
    }

    /// Call when the user is done with the first screen.
    public func finishSetup() { if !accounts.isEmpty { state = .ready } }

    // MARK: - Accounts

    public var suggestedColor: AccountColor { .unused(by: accounts.map(\.color)) }

    /// Signs in to another account. `server` is a domain, such as `example.com`, or the full address of
    /// the JMAP session, and is ignored for Gmail. Returns the new account, or `nil` if there's a `problem`.
    public func add(
        _ kind: StoredAccount.Kind = .jmap, email: String, password: String, server: String = "", user: String = "", name: String = "", color: AccountColor? = nil,
        confirmedHost: String? = nil
    ) async -> AccountID? {
        guard !isSigningIn else { return nil }
        isSigningIn = true
        problem = nil
        defer { isSigningIn = false }
        do {
            let email = email.trimmingCharacters(in: .whitespacesAndNewlines), user = user.trimmingCharacters(in: .whitespacesAndNewlines)
            let domain = email.split(separator: "@").dropFirst().last.map(String.init) ?? ""
            let url = kind == .gmail ? StoredAccount.gmailURL : try await Self.sessionURL(for: server.isEmpty ? domain : server, confirmedHost: confirmedHost)
            var account = StoredAccount(
                id: accounts.contains { $0.id == .first } ? .new() : .first, kind: kind, sessionURL: url, user: user.isEmpty || kind == .gmail ? email : user,
                password: password, cacheKey: MailCache.makeKey(), email: email, name: name.isEmpty ? nil : name, color: color ?? suggestedColor)
            if accounts.contains(where: { $0.sessionURL == url && $0.user.caseInsensitiveCompare(account.user) == .orderedSame }) {
                throw SignInProblem.alreadyAdded
            }
            try await check(account)
            do { try await environment.storage.save(accounts + [account]) } catch { account.cacheKey = nil }
            open(account)
            return account.id
        } catch {
            problem = Self.problem(error, kind)
            return nil
        }
    }

    /// Uses a new password from now on. Returns whether the server accepts it.
    public func changePassword(of id: AccountID, to password: String) async -> Bool {
        guard !isSigningIn, let index = accounts.firstIndex(where: { $0.id == id }) else { return false }
        isSigningIn = true
        problem = nil
        defer { isSigningIn = false }
        var account = accounts[index]
        account.password = password
        do { try await check(account) } catch {
            problem = Self.problem(error, account.kind)
            return false
        }
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return false }
        accounts[index].password = password
        credentials[id]?.replace(with: password)
        gmail[id]?.access.replace(with: password)
        save()
        await session?.account(id)?.reconnect()
        return true
    }

    public func clearProblem() { problem = nil }

    /// Changes an account's name, color or aliases.
    public func update(_ id: AccountID, _ change: (inout StoredAccount) -> Void) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        var account = accounts[index]
        change(&account)
        guard account != accounts[index] else { return }
        let changesAliases = account.aliases != accounts[index].aliases
        accounts[index] = account
        if let open = session?.account(id) {
            if open.style != account.style || open.sidebarSettings != account.sidebar {
                open.style = account.style
                open.sidebarSettings = account.sidebar
                session?.labelsChanged()
            }
            if changesAliases { open.setAliases(account.aliases) }
        }
        save()
    }

    /// Puts an account in another place, in the sidebar and everywhere else.
    public func moveAccount(_ id: AccountID, to destination: Int) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        let account = accounts.remove(at: index)
        accounts.insert(account, at: max(0, min(destination, accounts.count)))
        session?.arrange(accounts.map(\.id))
        save()
    }

    /// Messages that removing the account would lose.
    public func unsentCount(in id: AccountID) async -> Int { await session?.unsentCount(in: id) ?? 0 }

    /// Deletes everything that's on this device from an account. The mail stays on the server.
    public func remove(_ id: AccountID) async {
        guard accounts.contains(where: { $0.id == id }) else { return }
        let outbox = session?.account(id)?.outbox
        await session?.remove(id)
        await caches.removeValue(forKey: id)?.erase()
        await outbox?.erase()
        await gmail.removeValue(forKey: id)?.backend.erase()
        credentials[id] = nil
        accounts.removeAll { $0.id == id }
        identitiesChanged()
        problem = nil
        if accounts.isEmpty { state = .settingUp }
        try? await environment.storage.save(accounts)
    }

    private func open(_ account: StoredAccount) {
        let backend: any MailBackend
        switch account.kind {
        case .jmap:
            let credential = PasswordCredential(user: account.user, password: account.password)
            guard let client = try? JMAPClient(sessionURL: account.sessionURL, credentials: credential, transport: environment.transport) else { return }
            credentials[account.id] = credential
            backend = JMAPBackend(client: client)
        case .gmail:
            let access = GmailAccess(user: account.user, password: account.password, opener: environment.streams)
            let new = GmailBackend(access: access, file: environment.indexFile(account.id), key: account.cacheKey)
            gmail[account.id] = (access, new)
            backend = new
        }
        var cache: MailCache?
        if let key = account.cacheKey, let file = environment.cacheFile(account.id) { cache = MailCache(file: file, key: key) }
        caches[account.id] = cache
        let mail = MailAccount(id: account.id, backend: backend, cache: cache)
        let finder = KeyFinder(store: keys.store, cache: cache, directory: environment.directory)
        let outbox = Outbox(backend: backend, account: mail, keys: finder, file: environment.outboxFile(account.id), key: account.cacheKey,
            undoPeriod: environment.undoPeriod)
        let open = AccountSession(
            account: mail, outbox: outbox, keys: keys.store, email: account.email, style: account.style, aliases: account.aliases)
        open.onIdentities = { [weak self] in self?.identitiesChanged() }
        open.onArrivals = { [weak self] in self?.arrived($0) }
        open.sidebarSettings = account.sidebar
        open.onSidebarSettings = { [weak self] settings in self?.update(account.id) { $0.sidebar = settings } }
        accounts.append(account)
        session?.add(open)
    }

    /// Offers the user's addresses for new keys.
    private func identitiesChanged() { keys.identities = (session?.accounts ?? []).flatMap { $0.identities.prefix(100) } }

    /// Waits a moment, because a name changes with every key press.
    private func save() {
        guard saving == nil else { return }
        saving = Task {
            try? await Task.sleep(for: .milliseconds(500))
            saving = nil
            try? await environment.storage.save(accounts)
        }
    }

    /// Waits until the last change is saved. Call before the app quits.
    public func prepareToQuit() async {
        await session?.prepareToQuit()
        await environment.files.removeAll()
        if saving != nil { try? await environment.storage.save(accounts) }
    }

    /// iOS suspends apps shortly after the user leaves them, and may end them without a word. So this saves
    /// everything, and sends what was waiting in case the user took it back. A preview may still be open.
    public func enterBackground() async {
        wasAway = true
        await session?.prepareToQuit()
        if saving != nil { try? await environment.storage.save(accounts) }
    }

    /// Call whenever the app comes to the front.
    public func enterForeground() {
        if case .starting = state { Task { await start() } }
        guard wasAway else { return }
        wasAway = false
        session?.wake()
    }

    /// Call after the device slept or moved to another network. Connections end then without anyone noticing.
    public func connectionChanged() { session?.wake() }

    /// Whether the user wants to hear about new mail while Bunkerli Mail is out of sight.
    public var announcesMail: Bool { !accounts.isEmpty && (notificationDetail != .off || showsUnreadCount) }

    /// Looks for new mail while the app is out of sight, as far as the system allows.
    public func checkInBackground() async {
        wasAway = true
        await start()
        await session?.checkForNews()
        if saving != nil { try? await environment.storage.save(accounts) }
    }

    // MARK: - Signing in

    private func check(_ account: StoredAccount) async throws {
        if account.kind == .gmail {
            let access = GmailAccess(user: account.user, password: account.password, opener: environment.streams)
            defer { Task { await access.disconnect() } }
            return try await GmailBackend(access: access).check()
        }
        let credential = StaticCredential.basic(user: account.user, password: account.password)
        _ = try await JMAPClient(sessionURL: account.sessionURL, credentials: credential, transport: environment.transport).mailAccount()
    }

    private static func sessionURL(for server: String, confirmedHost: String?) async throws -> URL {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if server.contains("://") {
            guard let url = URL(string: server) else { throw SignInProblem.notFound }
            return url
        }
        let found = try await Discovery.find(domain: server)
        if found.isOnDifferentHost, let host = found.sessionURL.host(), host != confirmedHost {
            throw SignInProblem.confirmHost(host)
        }
        return found.sessionURL
    }

    private static func problem(_ error: any Error, _ kind: StoredAccount.Kind) -> SignInProblem {
        switch error {
        case BackendError.needsSignIn: .needsAppPassword
        case BackendError.rejected("noAllMail"): .hidesAllMail
        case _ where kind == .gmail && !(error is SignInProblem): .unreachable
        case let problem as SignInProblem: problem
        case JMAPError.unauthorized: .wrongPassword
        case JMAPError.insecureURL: .insecure
        case is URLError: .unreachable
        default: .notFound
        }
    }
}

private struct NoStorage: AccountStorage {
    func load() async throws -> [StoredAccount] { [] }
    func save(_ accounts: [StoredAccount]) async throws { throw CancellationError() }
}
