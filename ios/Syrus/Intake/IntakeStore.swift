import Foundation

/// Bounded App Group storage. Items remain until the web composer acknowledges
/// a completed import, making delivery retryable across suspension or crashes.
final class IntakeStore {
    enum StoreError: Error, Equatable {
        case appGroupUnavailable
        case unsupportedType
        case itemTooLarge
        case storeTooLarge
        case invalidValue
    }

    static let appGroupIdentifier = "group.app.syrus.ios"
    static let maximumItemBytes = 5 * 1024 * 1024
    static let maximumStoreBytes = 20 * 1024 * 1024
    static let maximumWalkthroughBytes = 500 * 1024 * 1024
    static let lifetime: TimeInterval = 24 * 60 * 60

    private let root: URL
    private let fileManager: FileManager
    private let policy: ChatAttachmentPolicy
    private let now: () -> Date
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    convenience init(fileManager: FileManager = .default, policy: ChatAttachmentPolicy? = nil, now: @escaping () -> Date = Date.init) throws {
        guard let root = fileManager.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupIdentifier) else {
            throw StoreError.appGroupUnavailable
        }
        try self.init(root: root.appendingPathComponent("Intake", isDirectory: true), fileManager: fileManager, policy: policy ?? ChatAttachmentPolicy(), now: now)
    }

    init(root: URL, fileManager: FileManager = .default, policy: ChatAttachmentPolicy, now: @escaping () -> Date = Date.init) throws {
        self.root = root
        self.fileManager = fileManager
        self.policy = policy
        self.now = now
        encoder = JSONEncoder()
        decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try cleanup()
    }

    @discardableResult
    func stageText(_ text: String, serverOrigin: String, chatPath: String? = nil, id: UUID = UUID()) throws -> IntakeItem {
        guard !text.isEmpty, let data = text.data(using: .utf8) else { throw StoreError.invalidValue }
        return try stage(kind: .text, bytes: data.count, serverOrigin: serverOrigin, chatPath: chatPath, id: id, value: text)
    }

    @discardableResult
    func stageURL(_ url: URL, serverOrigin: String, chatPath: String? = nil, id: UUID = UUID()) throws -> IntakeItem {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { throw StoreError.invalidValue }
        let value = url.absoluteString
        return try stage(kind: .url, bytes: value.utf8.count, serverOrigin: serverOrigin, chatPath: chatPath, id: id, value: value)
    }

    @discardableResult
    func stageFile(at source: URL, name: String, mimeType: String, serverOrigin: String, chatPath: String? = nil, id: UUID = UUID()) throws -> IntakeItem {
        if let existing = try allItems().first(where: { $0.id == id }) { return existing }
        guard policy.allows(filename: name, mimeType: mimeType) else { throw StoreError.unsupportedType }
        let bytes = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Data(contentsOf: source).count
        try checkCapacity(adding: bytes)
        let relativePath = "\(id.uuidString)/payload"
        let destination = root.appendingPathComponent(relativePath)
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try fileManager.copyItem(at: source, to: destination)
            return try stage(kind: .file, bytes: bytes, serverOrigin: serverOrigin, chatPath: chatPath, id: id, name: name, mimeType: mimeType, relativeFilePath: relativePath, capacityChecked: true)
        } catch {
            try? fileManager.removeItem(at: destination.deletingLastPathComponent())
            throw error
        }
    }

    @discardableResult
    func stageWalkthrough(at source: URL, name: String, mimeType: String, serverOrigin: String, chatPath: String, id: UUID = UUID()) throws -> IntakeItem {
        if let existing = try allItems().first(where: { $0.id == id }) { return existing }
        guard ["video/mp4", "video/quicktime"].contains(mimeType) else { throw StoreError.unsupportedType }
        let bytes = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Data(contentsOf: source).count
        guard bytes <= Self.maximumWalkthroughBytes else { throw StoreError.itemTooLarge }
        let relativePath = "\(id.uuidString)/payload"
        let destination = root.appendingPathComponent(relativePath)
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try fileManager.copyItem(at: source, to: destination)
            return try stage(kind: .walkthrough, bytes: bytes, serverOrigin: serverOrigin, chatPath: chatPath, id: id, name: name, mimeType: mimeType, relativeFilePath: relativePath, capacityChecked: true)
        } catch {
            try? fileManager.removeItem(at: destination.deletingLastPathComponent())
            throw error
        }
    }

    func dataChunk(for id: UUID, serverOrigin: String, offset: Int, length: Int) throws -> Data? {
        guard offset >= 0, length > 0, length <= 1024 * 1024,
              let item = try items(forServerOrigin: serverOrigin).first(where: { $0.id == id }),
              let path = item.relativeFilePath else { return nil }
        let handle = try FileHandle(forReadingFrom: root.appendingPathComponent(path))
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: min(length, max(0, item.byteSize - offset)))
    }

    func items(forServerOrigin origin: String) throws -> [IntakeItem] {
        try cleanup()
        return try allItems().filter { $0.serverOrigin == origin }.sorted { $0.createdAt < $1.createdAt }
    }

    func data(for id: UUID, serverOrigin: String) throws -> Data? {
        guard let item = try items(forServerOrigin: serverOrigin).first(where: { $0.id == id }), let path = item.relativeFilePath else { return nil }
        return try Data(contentsOf: root.appendingPathComponent(path), options: .mappedIfSafe)
    }

    func acknowledge(_ id: UUID, serverOrigin: String) throws {
        guard try items(forServerOrigin: serverOrigin).contains(where: { $0.id == id }) else { return }
        try? fileManager.removeItem(at: itemDirectory(id))
    }

    func cleanup() throws {
        for item in try allItems() where item.expiresAt <= now() {
            try? fileManager.removeItem(at: itemDirectory(item.id))
        }
        for url in try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where UUID(uuidString: url.lastPathComponent) == nil {
            try? fileManager.removeItem(at: url)
        }
    }

    private func stage(kind: IntakeItem.Kind, bytes: Int, serverOrigin: String, chatPath: String?, id: UUID, name: String? = nil, mimeType: String? = nil, value: String? = nil, relativeFilePath: String? = nil, capacityChecked: Bool = false) throws -> IntakeItem {
        if let existing = try allItems().first(where: { $0.id == id }) { return existing }
        if !capacityChecked { try checkCapacity(adding: bytes) }
        guard URL(string: serverOrigin)?.originString == serverOrigin else { throw StoreError.invalidValue }
        let createdAt = now()
        let item = IntakeItem(id: id, kind: kind, createdAt: createdAt, expiresAt: createdAt.addingTimeInterval(Self.lifetime), serverOrigin: serverOrigin, chatPath: chatPath, name: name, mimeType: mimeType, byteSize: bytes, value: value, relativeFilePath: relativeFilePath)
        let directory = itemDirectory(id)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(item).write(to: directory.appendingPathComponent("item.json"), options: .atomic)
        return item
    }

    private func checkCapacity(adding bytes: Int) throws {
        try cleanup()
        guard bytes <= Self.maximumItemBytes else { throw StoreError.itemTooLarge }
        let attachmentBytes = try allItems().filter { $0.kind != .walkthrough }.reduce(0, { $0 + $1.byteSize })
        guard attachmentBytes + bytes <= Self.maximumStoreBytes else { throw StoreError.storeTooLarge }
    }

    private func allItems() throws -> [IntakeItem] {
        guard fileManager.fileExists(atPath: root.path) else { return [] }
        return try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).compactMap { directory in
            let manifest = directory.appendingPathComponent("item.json")
            guard let data = try? Data(contentsOf: manifest) else { return nil }
            return try? decoder.decode(IntakeItem.self, from: data)
        }
    }

    private func itemDirectory(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
}

extension URL {
    var originString: String? {
        guard let scheme, let host else { return nil }
        var components = URLComponents()
        components.scheme = scheme.lowercased()
        components.host = host.lowercased()
        components.port = port
        return components.string
    }
}
