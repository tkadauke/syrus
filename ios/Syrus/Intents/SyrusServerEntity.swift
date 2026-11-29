import AppIntents
import Foundation

struct SyrusServerEntity: AppEntity, Hashable {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Syrus Server")
    static var defaultQuery = SyrusServerQuery()

    let id: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(server?.host ?? id)", subtitle: "\(id)")
    }

    var server: ServerURL? { try? ServerURL.parse(id) }
}

struct SyrusServerQuery: EntityStringQuery {
    func entities(for identifiers: [SyrusServerEntity.ID]) async throws -> [SyrusServerEntity] {
        configuredServers().filter { identifiers.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [SyrusServerEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return configuredServers() }
        return configuredServers().filter {
            $0.id.localizedCaseInsensitiveContains(query) || ($0.server?.host.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    func suggestedEntities() async throws -> [SyrusServerEntity] { configuredServers() }

    private func configuredServers() -> [SyrusServerEntity] {
        let defaults = UserDefaults.standard
        let decoder = JSONDecoder()
        let recent = defaults.data(forKey: ServerStore.recentKey).flatMap { try? decoder.decode([ServerURL].self, from: $0) } ?? []
        let selected = defaults.data(forKey: ServerStore.selectedKey).flatMap { try? decoder.decode(ServerURL.self, from: $0) }
        var servers = recent
        if let selected, !servers.contains(selected) { servers.insert(selected, at: 0) }
        return servers.map { SyrusServerEntity(id: $0.description) }
    }
}
