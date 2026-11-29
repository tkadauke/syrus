import Foundation
import UserNotifications

struct DeliveredNotification: Equatable {
    let requestIdentifier: String
    let notificationID: Int
    let serverID: String

    init?(requestIdentifier: String, userInfo: [AnyHashable: Any]) {
        guard let syrus = userInfo["syrus"] as? [String: Any],
              let serverID = syrus["server_id"] as? String,
              let notificationID = (syrus["notification_id"] as? NSNumber)?.intValue
        else { return nil }
        self.requestIdentifier = requestIdentifier
        self.notificationID = notificationID
        self.serverID = serverID
    }
}

@MainActor
protocol DeliveredNotificationManaging: AnyObject {
    func deliveredNotifications() async -> [DeliveredNotification]
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func setBadgeCount(_ count: Int) async throws
}

@MainActor
final class SystemDeliveredNotificationManager: DeliveredNotificationManaging {
    private let center: UNUserNotificationCenter

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func deliveredNotifications() async -> [DeliveredNotification] {
        await center.deliveredNotifications().compactMap {
            DeliveredNotification(requestIdentifier: $0.request.identifier, userInfo: $0.request.content.userInfo)
        }
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func setBadgeCount(_ count: Int) async throws {
        try await center.setBadgeCount(count)
    }
}

/// Aligns the selected server's delivered alerts and badge with authenticated
/// server state. Failures deliberately leave local state untouched for a later
/// foreground/page-activity retry.
@MainActor
final class NotificationReconciler {
    static let limit = 100

    enum Outcome: Equatable {
        case applied(openedNotificationIDs: [Int])
        case unavailable
        case busy
        case stale
    }

    static let path = "/api/v1/app/notifications/reconcile"

    private let manager: DeliveredNotificationManaging
    private var isReconciling = false

    init(manager: DeliveredNotificationManaging? = nil) {
        self.manager = manager ?? SystemDeliveredNotificationManager()
    }

    @discardableResult
    func reconcile(
        server: ServerURL?,
        openedNotificationIDs: [Int] = [],
        via performer: WebRequestPerforming,
        remainsSelected: () -> Bool = { true }
    ) async -> Outcome {
        guard !isReconciling else { return .busy }
        guard let server else { return .unavailable }
        isReconciling = true
        defer { isReconciling = false }

        let selectedServerID = PushRegistrationService.serverIdentifier(for: server)
        let allDelivered = await manager.deliveredNotifications().filter { $0.serverID == selectedServerID }
        let requestedOpenedIDs = Set(openedNotificationIDs.prefix(Self.limit))
        let openedDelivered = allDelivered.filter { requestedOpenedIDs.contains($0.notificationID) }
        let otherDelivered = allDelivered.filter { !requestedOpenedIDs.contains($0.notificationID) }
        let delivered = Array((openedDelivered + otherDelivered).prefix(Self.limit))
        let deliveredIDs = Set(delivered.map(\.notificationID))
        let openedNotificationIDs = openedNotificationIDs.filter { deliveredIDs.contains($0) }.prefix(Self.limit)
        var body: [String: Any] = ["delivered_notification_ids": delivered.map(\.notificationID)]
        if !openedNotificationIDs.isEmpty {
            body["opened_notification_ids"] = Array(openedNotificationIDs)
            body["opened_notification_id"] = openedNotificationIDs[0]
        }

        guard let response = try? await performer.perform(method: "POST", path: Self.path, jsonBody: body),
              response.status == 200,
              let json = response.json,
              let unreadCount = (json["unread_count"] as? NSNumber)?.intValue,
              let actionable = json["actionable_notification_ids"] as? [NSNumber]
        else { return .unavailable }

        guard remainsSelected() else { return .stale }

        let actionableIDs = Set(actionable.map(\.intValue))
        let staleRequestIDs = delivered.filter { !actionableIDs.contains($0.notificationID) }.map(\.requestIdentifier)
        if !staleRequestIDs.isEmpty { manager.removeDeliveredNotifications(withIdentifiers: staleRequestIDs) }
        try? await manager.setBadgeCount(unreadCount)
        let submittedOpenedIDs = Set(openedNotificationIDs)
        let acknowledgedIDs = (json["acknowledged_opened_notification_ids"] as? [NSNumber])?
            .map(\.intValue)
            .filter { submittedOpenedIDs.contains($0) }
            ?? Array(openedNotificationIDs.prefix(1))
        return .applied(openedNotificationIDs: acknowledgedIDs)
    }
}
