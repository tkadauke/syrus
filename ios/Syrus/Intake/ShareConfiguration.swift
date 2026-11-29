import Foundation

/// Non-secret configuration shared with intake extensions. Authentication
/// remains exclusively in the main app's WKWebView data store.
struct RecentChat: Codable, Equatable, Hashable, Identifiable {
    let serverOrigin: String
    let path: String
    let title: String

    var id: String { "\(serverOrigin)|\(path)" }
}

final class ShareConfiguration {
    static let serversKey = "syrus.share.servers"
    static let chatsKey = "syrus.share.chats"
    static let maximumRecentChats = 10

    private let defaults: UserDefaults?

    convenience init() {
        self.init(defaults: UserDefaults(suiteName: IntakeStore.appGroupIdentifier))
    }

    init(defaults: UserDefaults?) {
        self.defaults = defaults
    }

    var isAvailable: Bool { defaults != nil }

    func servers() -> [ServerURL] {
        decode([ServerURL].self, key: Self.serversKey) ?? []
    }

    func chats(serverOrigin: String) -> [RecentChat] {
        (decode([RecentChat].self, key: Self.chatsKey) ?? []).filter { $0.serverOrigin == serverOrigin }
    }

    func replaceServers(_ servers: [ServerURL]) {
        encode(servers, key: Self.serversKey)
    }

    func rememberChat(serverOrigin: String, path: String, title: String) {
        guard path.range(of: #"^/chats/[0-9]+$"#, options: .regularExpression) != nil else { return }
        let chat = RecentChat(serverOrigin: serverOrigin, path: path, title: title.isEmpty ? "Chat" : title)
        var chats = decode([RecentChat].self, key: Self.chatsKey) ?? []
        chats.removeAll { $0.id == chat.id }
        chats.insert(chat, at: 0)
        encode(Array(chats.prefix(Self.maximumRecentChats)), key: Self.chatsKey)
    }

    private func decode<T: Decodable>(_ type: T.Type, key: String) -> T? {
        defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func encode<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults?.set(data, forKey: key)
    }
}
