import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        NotificationActionContract.registerCategories()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in
            AppModel.shared.push.didRegister(deviceToken: deviceToken)
            AppModel.shared.syncPush()
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in AppModel.shared.push.didFailToRegister(error) }
    }

    func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        guard url.scheme == "syrus", url.host == "job",
              let id = Int(url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) else { return false }
        Task { @MainActor in AppModel.shared.open(path: "/jobs/\(id)") }
        return true
    }

    // Show banners while the app is in the foreground too.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let userInfo = notification.request.content.userInfo
        await MainActor.run { AppModel.shared.push.notificationPresented(userInfo: userInfo) }
        return [.banner, .list, .sound, .badge]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let userInfo = response.notification.request.content.userInfo
        let openedNotification = await MainActor.run { PushCoordinator.openedNotification(from: userInfo) }
        await MainActor.run {
            if response.actionIdentifier != UNNotificationDefaultActionIdentifier {
                if let destination = AppModel.shared.push.notificationAction(
                   identifier: response.actionIdentifier,
                   categoryIdentifier: response.notification.request.content.categoryIdentifier,
                   userInfo: userInfo,
                   server: AppModel.shared.servers.selected
                ) {
                    switch destination {
                    case .path(let path): AppModel.shared.open(path: path)
                    case .externalURL(let url): UIApplication.shared.open(url)
                    }
                }
                return
            }
            if let path = AppModel.shared.push.notificationTapped(
                userInfo: userInfo,
                server: AppModel.shared.servers.selected
            ) { AppModel.shared.open(path: path) }
        }
        await AppModel.shared.reconcileNotifications(openedNotification: openedNotification)
    }
}
