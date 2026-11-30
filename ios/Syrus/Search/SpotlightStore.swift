import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

struct SpotlightEntity: Codable, Equatable, Identifiable {
    static let lifetime: TimeInterval = 14 * 24 * 60 * 60

    let serverOrigin: String
    let kind: SearchDestination.Kind
    let identifier: String
    let displayName: String
    let path: String
    let visitedAt: Date

    var id: String { "\(serverOrigin)|\(kind.rawValue)|\(identifier)" }
    var expiresAt: Date { visitedAt.addingTimeInterval(Self.lifetime) }
}

struct SpotlightRepository: Codable, Equatable {
    let id: Int
    let slug: String
}

struct SpotlightWriteToken: Equatable {
    fileprivate let serverOrigin: String
    fileprivate let serverGeneration: Int
    fileprivate let globalGeneration: Int
}

protocol SpotlightIndexing {
    func index(_ entities: [SpotlightEntity]) async throws
    func delete(identifiers: [String]) async throws
    func deleteAll() async throws
}

struct SystemSpotlightIndex: SpotlightIndexing {
    func index(_ entities: [SpotlightEntity]) async throws {
        let items = entities.compactMap { entity -> CSSearchableItem? in
            guard let server = try? ServerURL.parse(entity.serverOrigin),
                  let url = server.resolving(path: entity.path)
            else { return nil }
            let attributes = CSSearchableItemAttributeSet(contentType: .item)
            attributes.title = entity.displayName
            attributes.contentDescription = "\(entity.kind.rawValue.capitalized) on \(server.host)"
            attributes.contentURL = url
            attributes.keywords = [entity.identifier, entity.displayName, server.host]
            let item = CSSearchableItem(uniqueIdentifier: entity.id, domainIdentifier: "app.syrus.entity", attributeSet: attributes)
            item.expirationDate = entity.expiresAt
            return item
        }
        try await CSSearchableIndex.default().indexSearchableItems(items)
    }

    func delete(identifiers: [String]) async throws {
        try await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: identifiers)
    }

    func deleteAll() async throws {
        try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: ["app.syrus.entity"])
    }
}

@MainActor
final class SpotlightStore {
    nonisolated static let storageKey = "syrus.spotlight.entities"
    nonisolated static let maximumCount = 50

    private let defaults: UserDefaults
    private let index: SpotlightIndexing
    private let now: () -> Date
    private var serverWriteGenerations: [String: Int] = [:]
    private var globalWriteGeneration = 0
    private var indexOperationTail: Task<Void, Never>?
    private(set) var entities: [SpotlightEntity]

    init(defaults: UserDefaults = .standard, index: SpotlightIndexing = SystemSpotlightIndex(), now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.index = index
        self.now = now
        entities = defaults.data(forKey: Self.storageKey).flatMap { try? JSONDecoder().decode([SpotlightEntity].self, from: $0) } ?? []
    }

    func writeToken(for server: ServerURL) -> SpotlightWriteToken {
        SpotlightWriteToken(
            serverOrigin: server.description,
            serverGeneration: serverWriteGenerations[server.description, default: 0],
            globalGeneration: globalWriteGeneration
        )
    }

    func invalidateWrites(for server: ServerURL) {
        serverWriteGenerations[server.description, default: 0] &+= 1
    }

    func record(server: ServerURL, path: String, pageTitle: String?, token: SpotlightWriteToken? = nil) async {
        let token = token ?? writeToken(for: server)
        guard isCurrent(token) else { return }
        guard let entity = Self.entity(server: server, path: path, pageTitle: pageTitle, visitedAt: now()) else { return }
        entities.removeAll { $0.id == entity.id }
        entities.insert(entity, at: 0)
        let expired = entities.filter { $0.expiresAt <= now() }
        entities.removeAll { $0.expiresAt <= now() }
        let overflow = Array(entities.dropFirst(Self.maximumCount))
        entities = Array(entities.prefix(Self.maximumCount))
        persist()
        await performIndexOperation { [index] in
            try? await index.delete(identifiers: (expired + overflow).map(\.id))
            guard self.isCurrent(token) else { return }
            try? await index.index([entity])
        }
    }

    /// Reconciles the authenticated server's configured repositories without
    /// retaining any of the richer repository API response on device.
    func syncRepositories(server: ServerURL, repositories: [SpotlightRepository], token: SpotlightWriteToken? = nil) async {
        let token = token ?? writeToken(for: server)
        guard isCurrent(token) else { return }
        let previous = entities
        let timestamp = now()
        let configured = repositories.compactMap { repository in
            Self.repositoryEntity(server: server, repository: repository, visitedAt: timestamp)
        }
        entities.removeAll { $0.serverOrigin == server.description && $0.kind == .repository }
        entities.insert(contentsOf: configured, at: 0)
        entities = Array(entities.filter { $0.expiresAt > timestamp }.prefix(Self.maximumCount))
        persist()

        let retainedIDs = Set(entities.map(\.id))
        let configuredIDs = Set(configured.map(\.id))
        let deletedIDs = previous.map(\.id).filter { !retainedIDs.contains($0) }
        let retainedConfigured = entities.filter { configuredIDs.contains($0.id) }
        await performIndexOperation { [index] in
            try? await index.delete(identifiers: deletedIDs)
            guard self.isCurrent(token) else { return }
            try? await index.index(retainedConfigured)
        }
    }

    func results(matching input: String, server: ServerURL?) -> [SearchDestination] {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        return entities
            .filter { $0.expiresAt > now() && (server == nil || $0.serverOrigin == server?.description) }
            .compactMap { entity -> (Int, SearchDestination)? in
                let identifier = entity.identifier.lowercased()
                let name = entity.displayName.lowercased()
                let score: Int
                if identifier == query || name == query { score = 0 }
                else if identifier.hasPrefix(query) || name.hasPrefix(query) { score = 1 }
                else if identifier.contains(query) || name.contains(query) { score = 2 }
                else { return nil }
                guard let origin = try? ServerURL.parse(entity.serverOrigin), let url = origin.resolving(path: entity.path) else { return nil }
                return (score, SearchDestination(kind: entity.kind, title: entity.displayName, subtitle: origin.host, url: url))
            }
            .sorted { $0.0 == $1.0 ? $0.1.title < $1.1.title : $0.0 < $1.0 }
            .map(\.1)
    }

    func remove(server: ServerURL) async {
        invalidateWrites(for: server)
        let removed = entities.filter { $0.serverOrigin == server.description }
        entities.removeAll { $0.serverOrigin == server.description }
        persist()
        await performIndexOperation { [index] in try? await index.delete(identifiers: removed.map(\.id)) }
    }

    func removeAll() async {
        globalWriteGeneration &+= 1
        entities = []
        persist()
        await performIndexOperation { [index] in try? await index.deleteAll() }
    }

    private func isCurrent(_ token: SpotlightWriteToken) -> Bool {
        token.globalGeneration == globalWriteGeneration
            && token.serverGeneration == serverWriteGenerations[token.serverOrigin, default: 0]
    }

    /// Core Spotlight calls are serialized so a cleanup enqueued after an
    /// admitted write is always the final external operation for that write.
    private func performIndexOperation(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = indexOperationTail
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        indexOperationTail = task
        await task.value
    }

    private func persist() {
        if entities.isEmpty { defaults.removeObject(forKey: Self.storageKey) }
        else if let data = try? JSONEncoder().encode(entities) { defaults.set(data, forKey: Self.storageKey) }
    }

    private static func entity(server: ServerURL, path: String, pageTitle: String?, visitedAt: Date) -> SpotlightEntity? {
        guard let components = URLComponents(string: path) else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return nil }
        let kind: SearchDestination.Kind
        let identifier: String
        let displayName: String
        switch parts[0] {
        case "jobs": kind = .job; identifier = parts[1].uppercased(); displayName = identifier
        case "epics": kind = .epic; identifier = parts[1].uppercased(); displayName = identifier
        case "workflows": kind = .workflow; identifier = "WORKFLOW-\(parts[1])"; displayName = "Workflow \(parts[1])"
        case "chats": kind = .chat; identifier = "CHAT-\(parts[1])"; displayName = "Chat \(parts[1])"
        case "repositories":
            kind = .repository
            identifier = "REPOSITORY-\(parts[1])"
            let candidate = pageTitle?.split(separator: " · ").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines)
            displayName = candidate.flatMap { $0.isEmpty ? nil : $0 } ?? "Repository \(parts[1])"
        default: return nil
        }
        return SpotlightEntity(serverOrigin: server.description, kind: kind, identifier: identifier, displayName: displayName, path: components.path, visitedAt: visitedAt)
    }

    private static func repositoryEntity(server: ServerURL, repository: SpotlightRepository, visitedAt: Date) -> SpotlightEntity? {
        guard repository.id > 0 else { return nil }
        let slug = repository.slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !slug.isEmpty else { return nil }
        return SpotlightEntity(
            serverOrigin: server.description,
            kind: .repository,
            identifier: "REPOSITORY-\(repository.id)",
            displayName: slug,
            path: "/repositories/\(repository.id)",
            visitedAt: visitedAt
        )
    }
}
