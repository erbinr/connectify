import UIKit
import UserNotifications

/// Apple's notices: asking for permission, handing the device token to the server, and opening
/// the right chat when one is tapped.
@MainActor
final class Push: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Push()
    private weak var session: AppSession?

    func attach(_ session: AppSession) {
        self.session = session
        UNUserNotificationCenter.current().delegate = self
    }

    /// Asks once the person is inside the app, not at the first launch.
    func enable(for session: AppSession) async {
        self.session = session
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
        }
        let status = await center.notificationSettings().authorizationStatus
        if status == .authorized || status == .provisional { UIApplication.shared.registerForRemoteNotifications() }
    }

    func received(deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { await session?.registerPush(token: token) }
    }

    // With the app in front, the chat on screen stays quiet; anything else shows a banner.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let conversationId = notification.request.content.userInfo["conversationId"] as? String
        let active = await session?.activeConversationId
        if let conversationId, conversationId == active { return [] }
        return [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let conversationId = response.notification.request.content.userInfo["conversationId"] as? String
        await open(conversationId)
    }

    private func open(_ conversationId: String?) {
        session?.conversationToOpen = conversationId?.lowercased()
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in Push.shared.received(deviceToken: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // The simulator and phones without a network have no token. The app works the same without notices.
    }
}
