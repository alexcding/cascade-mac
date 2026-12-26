import CloudKit
import UIKit
import UserNotifications

/// iOS's side of notifications: the person's yes, and which Mac a tapped one is of. iCloud sends them when a
/// Mac leaves its news there (docs/remote/08-anywhere.md, "Notifications").
@Observable @MainActor
final class PushNotifications: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    struct Opened: Equatable { let mac: String, task: String }
    /// A notification just tapped. It says no task: that is read in iCloud (`MacRoads.latest`).
    struct Tapped: Equatable {
        let id = UUID()
        /// The Mac's place, or nil for one of another Apple Account, which iCloud does not tell apart.
        let zone: String?
    }

    private(set) var error: String?
    var tapped: Tapped?

    /// Whether this build may have notifications at all.
    nonisolated static var available: Bool { TunnelService.container != nil }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        if Self.available, UserDefaults.standard.bool(forKey: "notifications") { application.registerForRemoteNotifications() }
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }

    /// Answers whether they are on now: the person may refuse iOS's own question.
    func turn(on: Bool) async -> Bool {
        error = nil
        guard on else {
            // iCloud tells every device of the account: this is what keeps this one quiet.
            UIApplication.shared.unregisterForRemoteNotifications()
            return false
        }
        do {
            guard try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) else {
                error = String(localized: "Allow notifications for Cascade in the Settings app.")
                return false
            }
        } catch { self.error = error.localizedDescription; return false }
        UIApplication.shared.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        self.error = error.localizedDescription
    }

    // Not the `async` forms: those answer iOS off the main thread, which UIKit ends the app for.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let about = CKNotification(fromRemoteNotificationDictionary: response.notification.request.content.userInfo)
        let zone = (about as? CKRecordZoneNotification)?.recordZoneID?.zoneName
        nonisolated(unsafe) let done = done
        Task { @MainActor in
            if about != nil { tapped = Tapped(zone: zone) }
            done()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        nonisolated(unsafe) let done = done
        Task { @MainActor in done([.banner, .sound]) }
    }
}
