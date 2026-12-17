import BackgroundTasks
import MailEngine
import MailPresentation
import MailUI
import SwiftUI
import UserNotifications

@main
struct BunkerliMailApp: App {
    @UIApplicationDelegateAdaptor private var delegate: Delegate
    @Environment(\.scenePhase) private var phase
    private var model: AppModel { delegate.model }

    var body: some Scene {
        WindowGroup { MailScreen(app: model).task { await model.start() } }
            .commands { MailCommands(app: model) }
            .onChange(of: phase) {
                switch phase {
                // Whoever is looking at Bunkerli Mail has seen them.
                case .active: UNUserNotificationCenter.current().removeAllDeliveredNotifications()
                case .background: delegate.planCheck()
                default: break
                }
            }
            .backgroundTask(.appRefresh(Delegate.checkID)) { await delegate.check() }
    }
}

/// Shows what's new in notifications and on the app icon. iOS suspends Bunkerli Mail when it's out of sight, so it
/// asks to be woken up for a moment now and then. How often that happens is up to iOS.
@MainActor
private final class Delegate: NSObject, UIApplicationDelegate, MailNotifier, UNUserNotificationCenterDelegate {
    nonisolated static let checkID = "bunkerli-mail.check"
    let model = AppModel()
    private var counting: Task<Void, Never>?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        model.notifier = self
        counting = Task { [model] in
            for await count in Observations({ model.session == nil ? nil : model.unreadCount }) {
                // Not known yet isn't the same as none.
                if let count { try? await UNUserNotificationCenter.current().setBadgeCount(count) }
            }
        }
        return true
    }

    // MARK: - Checking in the background

    /// Nothing to ask for if the user wants neither notifications nor the number.
    func planCheck() {
        guard model.notificationDetail != .off || model.showsUnreadCount, !model.accounts.isEmpty else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.checkID)
        request.earliestBeginDate = .now + 15 * 60
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Ends early if iOS takes the time away.
    func check() async {
        let (done, finish) = AsyncStream.makeStream(of: Void.self)
        Task {
            await model.checkInBackground()
            planCheck()
            // The number follows a moment after the labels.
            try? await Task.sleep(for: .milliseconds(300))
            finish.finish()
        }
        for await _ in done {}
    }

    // MARK: - Notifications

    func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    /// iOS doesn't show them while Bunkerli Mail is in front.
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

    /// Not the `async` form: that one answers iOS off the main thread, which ends the app.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping @Sendable () -> Void
    ) {
        let details = response.notification.request.content.userInfo
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let account = details["account"] as? String, let message = details["message"] as? String {
            let key = MessageKey(account: AccountID(rawValue: account), id: MessageID(rawValue: message))
            Task { @MainActor in await open(key) }
        }
        DispatchQueue.main.async(execute: done)
    }

    private func open(_ message: MessageKey) async {
        // A tap may have started the app, so it may take a moment.
        for _ in 0..<100 where model.session == nil { try? await Task.sleep(for: .milliseconds(100)) }
        model.session?.isChoosing = false
        await model.session?.reveal(message)
    }
}
