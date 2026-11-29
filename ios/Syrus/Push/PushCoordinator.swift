import Foundation
import UIKit
import UserNotifications

/// UI-facing side of push: authorization prompts, APNs registration and
/// foreground presentation. Registration with the Syrus server is delegated to
/// `PushRegistrationService`.
@MainActor
final class PushCoordinator: ObservableObject {
    struct OpenedNotification: Equatable {
        let notificationID: Int
        let serverID: String
    }

    enum ActionDestination: Equatable {
        case path(String)
        case externalURL(URL)
    }
    static let tokenDefaultsKey = "syrus.push.deviceToken"

    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined
    @Published private(set) var events = PushEventLog()
    @Published private(set) var probe: ServerProbe = .notChecked
    @Published private(set) var testOutcome: TestPushOutcome?
    @Published private(set) var isBusy = false

    let service: PushRegistrationService
    let reconciler: NotificationReconciler
    private let defaults: UserDefaults
    private let center: UNUserNotificationCenter

    init(
        defaults: UserDefaults = .standard,
        center: UNUserNotificationCenter = .current(),
        reconciler: NotificationReconciler? = nil
    ) {
        self.defaults = defaults
        self.center = center
        let bundle = Bundle.main
        let info = PushRegistrationService.DeviceInfo(
            bundleID: bundle.bundleIdentifier ?? "app.syrus.ios",
            apnsEnvironment: bundle.object(forInfoDictionaryKey: "SyrusAPNSEnvironment") as? String ?? "production",
            deviceName: UIDevice.current.name,
            appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            osVersion: UIDevice.current.systemVersion
        )
        service = PushRegistrationService(info: info, token: defaults.string(forKey: Self.tokenDefaultsKey))
        self.reconciler = reconciler ?? NotificationReconciler(manager: SystemDeliveredNotificationManager(center: center))
    }

    var statusLabel: String {
        switch authorization {
        case .authorized, .provisional, .ephemeral: return String(localized: "Notifications on")
        case .denied: return String(localized: "Notifications off — open Settings")
        default: return String(localized: "Enable notifications")
        }
    }

    /// Call on launch / foreground. Already-authorized installs re-register with
    /// APNs (tokens can rotate) without prompting.
    func refreshAuthorization() async {
        authorization = await center.notificationSettings().authorizationStatus
        if authorization == .authorized || authorization == .provisional {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    /// User-initiated: prompt if undecided, deep-link to Settings if denied.
    func enableNotifications() async {
        await refreshAuthorization()
        switch authorization {
        case .notDetermined:
            let granted = (try? await center.requestAuthorization(options: [.alert, .badge, .sound])) ?? false
            authorization = granted ? .authorized : .denied
            if granted { UIApplication.shared.registerForRemoteNotifications() }
        case .denied:
            if let url = URL(string: UIApplication.openSettingsURLString) { await UIApplication.shared.open(url) }
        default:
            break
        }
    }

    func didRegister(deviceToken data: Data) {
        let token = DeviceToken.hexString(from: data)
        defaults.set(token, forKey: Self.tokenDefaultsKey)
        service.update(token: token)
        events.registrationSucceeded()
    }

    func didFailToRegister(_ error: Error) {
        NSLog("APNs registration failed: %@", error.localizedDescription)
        events.registrationFailed(error.localizedDescription)
    }

    // MARK: Diagnostics

    func notificationPresented(userInfo: [AnyHashable: Any]) {
        events.pushReceived(userInfo: userInfo, foreground: true)
    }

    /// Records a tap and returns the path to open, if the payload carries a valid one.
    func notificationTapped(userInfo: [AnyHashable: Any], server: ServerURL?) -> String? {
        events.pushReceived(userInfo: userInfo, foreground: false)
        if let payloadServerID = Self.serverID(from: userInfo) {
            guard let server,
                  payloadServerID == PushRegistrationService.serverIdentifier(for: server)
            else { return nil }
        }
        let outcome = NotificationRoute.outcome(from: userInfo)
        events.deepLink(outcome)
        if case .path(let path) = outcome { return path }
        return nil
    }

    func notificationAction(identifier: String, categoryIdentifier: String, userInfo: [AnyHashable: Any], server: ServerURL?) -> ActionDestination? {
        guard let server,
              let contract = NotificationActionContract.decode(
                  from: userInfo,
                  categoryIdentifier: categoryIdentifier,
                  selectedServerID: PushRegistrationService.serverIdentifier(for: server)
              ),
              let action = contract.action(for: identifier) else { return nil }

        events.pushReceived(userInfo: userInfo, foreground: false)
        if action.id == "view_pr", let url = URL(string: action.target) { return .externalURL(url) }
        return .path(action.target)
    }

    static func openedNotification(from userInfo: [AnyHashable: Any]) -> OpenedNotification? {
        guard let syrus = userInfo["syrus"] as? [String: Any],
              let notificationID = (syrus["notification_id"] as? NSNumber)?.intValue,
              let serverID = syrus["server_id"] as? String
        else { return nil }
        return OpenedNotification(notificationID: notificationID, serverID: serverID)
    }

    private static func serverID(from userInfo: [AnyHashable: Any]) -> String? {
        (userInfo["syrus"] as? [String: Any])?["server_id"] as? String
    }

    /// Forgets per-server diagnostics state when the operator leaves a server.
    func resetServerState() {
        probe = .notChecked
        testOutcome = nil
    }

    func refreshDiagnostics(server: ServerURL?, via performer: WebRequestPerforming) async {
        await refreshAuthorization()
        isBusy = true
        defer { isBusy = false }
        // Sync first so the authoritative probe reflects any registration this
        // refresh performs (new device, re-enabled or updated environment).
        if let server { _ = await service.syncIfNeeded(server: server, via: performer) }
        probe = await service.probeServer(via: performer)
    }

    func sendTestNotification(via performer: WebRequestPerforming) async {
        isBusy = true
        defer { isBusy = false }
        testOutcome = await service.sendTestNotification(via: performer)
    }

    func diagnosticsRows(server: ServerURL?) -> [DiagnosticsRow] {
        let bundle = Bundle.main
        return DiagnosticsReport.rows(for: DiagnosticsInput(
            server: server,
            authorization: authorization,
            token: service.token,
            apnsEnvironment: service.info.apnsEnvironment,
            bundleID: service.info.bundleID,
            appVersion: service.info.appVersion,
            buildNumber: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
            sync: service.lastSync,
            probe: probe,
            events: events
        ))
    }
}
