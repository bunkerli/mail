import AppKit
import MailEngine
import MailPresentation
import MailUI
import Network
import SwiftUI
import UserNotifications

@main
struct BunkerliMailApp: App {
    @NSApplicationDelegateAdaptor private var delegate: Delegate
    private var model: AppModel { delegate.model }

    var body: some Scene {
        Window("Bunkerli Mail", id: "mail") {
            MailWindow(app: model).modifier(WindowOpener(delegate: delegate))
        }
        .defaultSize(width: 1180, height: 720)
        .commands { MailCommands(app: model) }

        WindowGroup("New Message", id: ComposeWindow.id, for: UUID.self) { ComposeWindow(app: model, id: $0.wrappedValue) }
            .defaultSize(width: 680, height: 560)
            // After a restart, unfinished messages are among the drafts.
            .restorationBehavior(.disabled)
            .commandsRemoved()

        Window("Preview", id: PreviewWindow.id) { PreviewWindow(app: model) }
            .defaultSize(width: 720, height: 800)
            .restorationBehavior(.disabled)
            .commandsRemoved()

        Settings { SettingsView(app: model) }
    }
}

/// Lets the delegate bring the mail window back after it was closed.
private struct WindowOpener: ViewModifier {
    let delegate: Delegate
    @Environment(\.openWindow) private var openWindow
    func body(content: Content) -> some View { content.onAppear { delegate.openMail = { openWindow(id: "mail") } } }
}

/// Keeps new mail coming at once, also while there's no window, after sleep and on another network.
@MainActor
private final class StayingConnected {
    private let paths = NWPathMonitor()
    private var tasks: [Task<Void, Never>] = []
    private var activity: (any NSObjectProtocol)?

    func start(_ model: AppModel) {
        tasks = [
            // Otherwise macOS slows Bunkerli Mail down while its window is closed or covered ("App Nap"). The Mac may still sleep.
            Task { [weak self] in
                for await isNeeded in Observations({ model.announcesMail }) { self?.stayAwake(isNeeded) }
            },
            Task {
                for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification).map({ _ in }) { model.connectionChanged() }
            },
            Task { [paths] in
                // The first is how things are. After that, several can come for one change, so wait for the last.
                var known: NWPath?, waiting: Task<Void, Never>?
                for await path in paths {
                    defer { known = path }
                    guard let known, known != path else { continue }
                    waiting?.cancel()
                    guard path.status == .satisfied else { continue }
                    waiting = Task {
                        try? await Task.sleep(for: .seconds(1))
                        if !Task.isCancelled { model.connectionChanged() }
                    }
                }
            },
        ]
    }

    private func stayAwake(_ isNeeded: Bool) {
        if isNeeded, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting for new mail")
        } else if !isNeeded, let old = activity {
            ProcessInfo.processInfo.endActivity(old)
            activity = nil
        }
    }
}

/// Owns the model, because Bunkerli Mail keeps running without a window. Saves unfinished messages before the app quits, and shows what's new in notifications and on the Dock icon.
@MainActor
private final class Delegate: NSObject, NSApplicationDelegate, MailNotifier, UNUserNotificationCenterDelegate {
    let model = AppModel()
    var openMail: () -> Void = {}
    private var counting: Task<Void, Never>?
    private let staying = StayingConnected()

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        model.notifier = self
        staying.start(model)
        Task { await model.start(development: Self.developmentAccounts, testKeys: Self.developmentKeys) }
        counting = Task { [model] in
            for await count in Observations({ model.unreadCount }) { NSApp.dockTile.badgeLabel = count > 0 ? count.formatted() : nil }
        }
    }

    /// New mail still arrives without a window.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { openMail() }
        return true
    }

    /// Whoever is looking at Bunkerli Mail has seen them.
    func applicationDidBecomeActive(_ notification: Notification) { UNUserNotificationCenter.current().removeAllDeliveredNotifications() }

    // MARK: - Notifications

    func requestPermission() async -> Bool { (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false }

    /// macOS doesn't show them while Bunkerli Mail is in front.
    func show(_ notifications: [MailNotification]) {
        for notification in notifications {
            let content = UNMutableNotificationContent()
            content.title = notification.title
            content.body = notification.body
            content.sound = notification.id == notifications.last?.id ? .default : nil
            if let message = notification.message { content.userInfo = ["account": message.account.rawValue, "message": message.id.rawValue] }
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: notification.id, content: content, trigger: nil))
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let details = response.notification.request.content.userInfo
        let account = details["account"] as? String, message = details["message"] as? String
        await open(account, message)
    }

    private func open(_ account: String?, _ message: String?) async {
        NSApp.activate()
        openMail()
        guard let account, let message else { return }
        // A click may have started the app, so it may take a moment.
        for _ in 0..<100 where model.session == nil { try? await Task.sleep(for: .milliseconds(100)) }
        await model.session?.reveal(MessageKey(account: AccountID(rawValue: account), id: MessageID(rawValue: message)))
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await model.prepareToQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Made-up keys that open the sample mail.
    private static var developmentKeys: [Data] {
        #if DEBUG
        (ProcessInfo.processInfo.environment["BUNKERLI_DEV_KEYS"] ?? "").split(separator: ",").compactMap { Data(base64Encoded: String($0)) }
        #else
        []
        #endif
    }

    /// Lets `scripts/run_app.sh` sign in to the local test server. Not part of release builds.
    private static var developmentAccounts: [StoredAccount] {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        guard let url = environment["BUNKERLI_DEV_URL"].flatMap(URL.init(string:)) else { return [] }
        let cacheKey = environment["BUNKERLI_DEV_CACHE_KEY"].flatMap { Data(base64Encoded: $0) }
        func account(_ suffix: String, _ id: AccountID, _ name: String, _ color: AccountColor) -> StoredAccount? {
            guard let user = environment["BUNKERLI_DEV_USER" + suffix], let password = environment["BUNKERLI_DEV_PASSWORD" + suffix], !user.isEmpty
            else { return nil }
            return StoredAccount(id: id, sessionURL: url, user: user, password: password, cacheKey: cacheKey, name: name, color: color)
        }
        return [account("", .first, "Home", .blue), account("_2", AccountID(rawValue: "second"), "Studio", .orange)].compactMap { $0 }
        #else
        return []
        #endif
    }
}
