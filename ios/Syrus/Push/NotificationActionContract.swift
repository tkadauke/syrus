import Foundation
import UserNotifications

/// The only notification actions the native shell understands. Payloads are
/// data for routing; even consequential actions merely open an authenticated
/// web confirmation surface.
enum NotificationActionContract {
    static let version = 1
    static let categoryPrefix = "SYRUS_ACTIONS_V1_"
    static let allowedActionIDs = ["open_job", "view_pr", "approve", "retry"]

    struct Action: Equatable {
        let id: String
        let entityID: String
        let target: String
    }

    struct Contract: Equatable {
        let actions: [Action]

        func action(for responseIdentifier: String) -> Action? {
            actions.first { $0.id == responseIdentifier }
        }
    }

    static func registerCategories(with center: UNUserNotificationCenter = .current()) {
        let definitions = [
            "open_job": (String(localized: "Open Job"), UNNotificationActionOptions.foreground),
            "view_pr": (String(localized: "View PR"), UNNotificationActionOptions.foreground),
            "approve": (String(localized: "Review approval"), UNNotificationActionOptions.foreground),
            "retry": (String(localized: "Review retry"), UNNotificationActionOptions.foreground),
        ]
        var categories = Set<UNNotificationCategory>()
        for mask in 1..<(1 << allowedActionIDs.count) {
            let ids = allowedActionIDs.enumerated().compactMap { index, id in mask & (1 << index) == 0 ? nil : id }
            let actions = ids.compactMap { id -> UNNotificationAction? in
                guard let definition = definitions[id] else { return nil }
                return UNNotificationAction(identifier: id, title: definition.0, options: definition.1)
            }
            categories.insert(UNNotificationCategory(identifier: makeCategoryIdentifier(for: ids), actions: actions, intentIdentifiers: []))
        }
        center.setNotificationCategories(categories)
    }

    static func decode(from userInfo: [AnyHashable: Any], categoryIdentifier: String, selectedServerID: String?) -> Contract? {
        guard let selectedServerID,
              let syrus = userInfo["syrus"] as? [String: Any],
              syrus["server_id"] as? String == selectedServerID,
              let raw = syrus["action_contract"] as? [String: Any],
              raw["version"] as? Int == version,
              let values = raw["actions"] as? [[String: Any]] else { return nil }

        let actions = values.compactMap(decodeAction)
        guard actions.count == values.count, !actions.isEmpty,
              Set(actions.map(\.id)).count == actions.count,
              categoryIdentifier == makeCategoryIdentifier(for: actions.map(\.id)) else { return nil }
        return Contract(actions: actions)
    }

    private static func decodeAction(_ value: [String: Any]) -> Action? {
        guard let id = value["id"] as? String, allowedActionIDs.contains(id),
              let entityID = value["entity_id"] as? String, validOpaqueIdentifier(entityID) else { return nil }
        if id == "approve" || id == "retry" {
            return Action(id: id, entityID: entityID, target: "/jobs/\(entityID)?notification_action=\(id)")
        }
        guard let target = value["target"] as? String, validNavigationTarget(target, for: id) else { return nil }
        return Action(id: id, entityID: entityID, target: target)
    }

    private static func validOpaqueIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).contains($0) }
    }

    private static func validNavigationTarget(_ target: String, for id: String) -> Bool {
        if id == "view_pr" {
            guard let url = URL(string: target) else { return false }
            return url.scheme == "https" && url.host != nil && url.user == nil && url.password == nil
        }
        return target.hasPrefix("/") && !target.hasPrefix("//") && !target.contains("\\")
    }

    private static func makeCategoryIdentifier(for ids: [String]) -> String {
        categoryPrefix + ids.map { $0.uppercased() }.joined(separator: "_")
    }
}
