import Foundation

struct SyrusWidgetSnapshot: Codable, Equatable {
    struct JobItem: Codable, Equatable, Identifiable {
        let id: Int
        let title: String
        let state: String
        let path: String
        let updatedAt: Date
    }

    struct AttentionItem: Codable, Equatable, Identifiable {
        let id: Int
        let kind: String
        let title: String
        let path: String
        let createdAt: Date
    }

    let serverID: String
    let serverLabel: String
    let generatedAt: Date
    let running: [JobItem]
    let recent: [JobItem]
    let attention: [AttentionItem]

    func deepLink(for path: String) -> URL? {
        guard path.hasPrefix("/"), !path.hasPrefix("//"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }

        var components = URLComponents()
        components.scheme = "syrus"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: path)]
        return components.url
    }
}

enum SyrusWidgetSnapshotStore {
    static var appGroup: String {
        Bundle.main.object(forInfoDictionaryKey: "SyrusAppGroupIdentifier") as? String ?? "group.app.syrus.ios"
    }
    static let snapshotsKey = "syrus.widget.snapshots.v1"
    static let selectedServerKey = "syrus.widget.selected-server.v1"
    static let maxServers = 5

    static func load(defaults: UserDefaults? = UserDefaults(suiteName: appGroup)) -> [SyrusWidgetSnapshot] {
        guard let data = defaults?.data(forKey: snapshotsKey) else { return [] }
        return (try? JSONDecoder.widget.decode([SyrusWidgetSnapshot].self, from: data)) ?? []
    }

    static func selected(defaults: UserDefaults? = UserDefaults(suiteName: appGroup)) -> SyrusWidgetSnapshot? {
        let snapshots = load(defaults: defaults)
        guard let selectedID = defaults?.string(forKey: selectedServerKey) else { return snapshots.first }
        return snapshots.first { $0.serverID == selectedID }
    }

    static func save(_ snapshot: SyrusWidgetSnapshot, defaults: UserDefaults? = UserDefaults(suiteName: appGroup)) {
        guard let defaults else { return }
        var snapshots = load(defaults: defaults).filter { $0.serverID != snapshot.serverID }
        snapshots.insert(snapshot, at: 0)
        snapshots = Array(snapshots.prefix(maxServers))
        if let data = try? encoder.encode(snapshots) { defaults.set(data, forKey: snapshotsKey) }
        defaults.set(snapshot.serverID, forKey: selectedServerKey)
    }

    static func select(serverID: String, defaults: UserDefaults? = UserDefaults(suiteName: appGroup)) {
        defaults?.set(serverID, forKey: selectedServerKey)
    }

    static func remove(serverID: String, defaults: UserDefaults? = UserDefaults(suiteName: appGroup)) {
        guard let defaults else { return }
        let snapshots = load(defaults: defaults).filter { $0.serverID != serverID }
        if let data = try? encoder.encode(snapshots) { defaults.set(data, forKey: snapshotsKey) }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var widget: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}
