import Foundation
import UserNotifications

/// The only native actions accepted from a push. Consequential actions return
/// an authenticated in-app confirmation route; they never mutate server state.
enum NotificationActionContract {
    static let version = 1
    static let categoryPrefix = "SYRUS_ACTIONS_V1"

    enum Destination: Equatable {
        case path(String)
        case externalURL(URL)
    }

    private struct Action {
        let id: String
        let kind: String
        let entity: String
        let entityID: String
        let path: String?
        let url: String?
    }

    static func registerCategories(on center: UNUserNotificationCenter) {
        let definitions: [(String, String, UNNotificationActionOptions)] = [
            ("open_job", String(localized: "Open Job"), [.foreground]),
            ("view_pr", String(localized: "View PR"), [.foreground]),
            ("approve", String(localized: "Approve…"), [.foreground, .authenticationRequired]),
            ("retry", String(localized: "Retry…"), [.foreground, .authenticationRequired]),
        ]
        var categories = Set<UNNotificationCategory>()
        for mask in 1..<(1 << definitions.count) {
            let selected = definitions.enumerated().compactMap { index, definition in
                (mask & (1 << index)) == 0 ? nil : definition
            }
            let identifier = ([categoryPrefix] + selected.map { $0.0.uppercased() }).joined(separator: "_")
            let actions = selected.map { UNNotificationAction(identifier: $0.0, title: $0.1, options: $0.2) }
            categories.insert(UNNotificationCategory(identifier: identifier, actions: actions, intentIdentifiers: []))
        }
        center.setNotificationCategories(categories)
    }

    static func destination(
        for responseAction: String,
        userInfo: [AnyHashable: Any],
        selectedServer: ServerURL?,
        notificationCategory: String? = nil
    ) -> Destination? {
        guard responseAction != UNNotificationDefaultActionIdentifier,
              responseAction != UNNotificationDismissActionIdentifier,
              let server = selectedServer,
              let contract = dictionary(userInfo["syrus"])?["action_contract"].flatMap(dictionary),
              integer(contract["version"]) == version,
              let origin = contract["server_origin"] as? String,
              let payloadServer = try? ServerURL.parse(origin), payloadServer == server,
              let category = contract["category"] as? String,
              let actions = contract["actions"] as? [[String: Any]] else { return nil }

        let decoded = actions.compactMap(decode)
        guard category == categoryIdentifier(for: decoded.map(\.id)),
              notificationCategory == nil || notificationCategory == category,
              let action = decoded.first(where: { $0.id == responseAction }),
              decoded.filter({ $0.id == responseAction }).count == 1 else { return nil }

        switch (action.id, action.kind, action.entity) {
        case ("open_job", "navigation", "job"):
            guard let path = action.path, path == "/jobs/\(action.entityID)" else { return nil }
            return .path(path)
        case ("view_pr", "navigation", "pull_request"):
            guard let raw = action.url, let url = URL(string: raw), url.scheme == "https", url.host == "github.com" else { return nil }
            return .externalURL(url)
        case ("approve", "confirmation", "job"):
            return .path("/jobs/\(action.entityID)?notification_action=approve")
        case ("retry", "confirmation", "job"):
            return .path("/jobs/\(action.entityID)?notification_action=retry")
        default:
            return nil
        }
    }

    private static func decode(_ value: [String: Any]) -> Action? {
        guard let id = value["id"] as? String,
              ["open_job", "view_pr", "approve", "retry"].contains(id),
              let kind = value["kind"] as? String,
              let entity = value["entity"] as? String,
              let entityID = value["entity_id"] as? String,
              let numericID = Int(entityID), numericID > 0 else { return nil }
        return Action(id: id, kind: kind, entity: entity, entityID: entityID, path: value["path"] as? String, url: value["url"] as? String)
    }

    private static func categoryIdentifier(for ids: [String]) -> String {
        ([categoryPrefix] + ids.map { $0.uppercased() }).joined(separator: "_")
    }

    private static func dictionary(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    private static func integer(_ value: Any?) -> Int? {
        value as? Int ?? (value as? NSNumber)?.intValue
    }
}
