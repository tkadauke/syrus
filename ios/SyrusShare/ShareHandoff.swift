import Foundation

final class ShareHandoff {
    private let store: IntakeStore

    init(store: IntakeStore) { self.store = store }

    func stage(_ inputs: [NormalizedShareInput], server: ServerURL, chat: RecentChat?) throws {
        var staged: [UUID] = []
        do {
            for input in inputs {
                let item: IntakeItem
                switch input.value {
                case .text(let text):
                    item = try store.stageText(text, serverOrigin: server.description, chatPath: chat?.path)
                case .url(let url):
                    item = try store.stageURL(url, serverOrigin: server.description, chatPath: chat?.path)
                case .file(let url, let name, let mimeType):
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    item = try store.stageFile(at: url, name: name, mimeType: mimeType, serverOrigin: server.description, chatPath: chat?.path)
                }
                staged.append(item.id)
            }
        } catch {
            for id in staged { try? store.acknowledge(id, serverOrigin: server.description) }
            throw error
        }
    }

    static func deepLink(server: ServerURL, chat: RecentChat?) -> URL {
        var components = URLComponents()
        components.scheme = "syrus"
        components.host = "intake"
        components.queryItems = [URLQueryItem(name: "server", value: server.description)]
        if let chat, chat.serverOrigin == server.description {
            components.queryItems?.append(URLQueryItem(name: "path", value: chat.path))
        }
        return components.url!
    }
}
