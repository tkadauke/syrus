import Foundation

/// Composition root shared by SwiftUI views and the UIKit app delegate.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let servers: ServerStore
    let web: WebViewModel
    let push: PushCoordinator

    /// Deep link from a tapped notification, consumed once the web view is ready.
    @Published var pendingPath: String?
    @Published var showsDiagnostics = false
    @Published var showsServerSettings = false
    @Published var deepLinkPrompt: DeepLinkPrompt?

    init(servers: ServerStore? = nil, web: WebViewModel? = nil, push: PushCoordinator? = nil) {
        let web = web ?? WebViewModel()
        self.servers = servers ?? ServerStore()
        self.web = web
        self.push = push ?? PushCoordinator()
        web.onPageActivity = { [weak self] in self?.syncPush() }
    }

    func connect() {
        guard let server = servers.selected else { return }
        web.load(server: server, path: pendingPath.take())
    }

    func open(path: String) {
        guard let server = servers.selected else { pendingPath = path; return }
        if let url = server.resolving(path: path) {
            web.load(server: server, path: url.path + (url.query.map { "?\($0)" } ?? ""))
        }
    }

    /// Routes both cold- and warm-launch universal links. Returning false
    /// tells SwiftUI to preserve normal system/Safari handling.
    @discardableResult
    func open(url: URL) -> Bool {
        switch DeepLinkRouter.decide(url: url, selected: servers.selected, knownServers: servers.recent) {
        case .open(let route):
            open(path: route.path)
        case .confirmServerSwitch(let route):
            deepLinkPrompt = DeepLinkPrompt(kind: .switchServer, route: route)
        case .offerServerAddition(let route):
            deepLinkPrompt = DeepLinkPrompt(kind: .addServer, route: route)
        case .openInSafari:
            return false
        }
        return true
    }

    func confirmDeepLink() {
        guard let prompt = deepLinkPrompt else { return }
        deepLinkPrompt = nil
        Task { await changeServer(to: prompt.route.server, path: prompt.route.path, resetDestination: prompt.kind == .addServer) }
    }

    func cancelDeepLink() {
        deepLinkPrompt = nil
    }

    func syncPush() {
        guard let server = servers.selected else { return }
        Task { await push.service.syncIfNeeded(server: server, via: web) }
    }

    func openServerSettings() {
        showsDiagnostics = false
        showsServerSettings = true
    }

    /// Moves the shell to another server without carrying session or push state
    /// across origins. RootView reconnects after the selection changes.
    func changeServer(to server: ServerURL, path: String? = nil, resetDestination: Bool = false) async {
        guard server != servers.selected else {
            showsServerSettings = false
            if let path { open(path: path) }
            return
        }

        if let previous = servers.selected {
            await push.service.unregister(via: web)
            push.resetServerState()
            web.tearDown()
            await web.resetWebsiteData(for: previous)
        }
        if resetDestination { await web.resetWebsiteData(for: server) }
        pendingPath = path
        servers.select(server)
        showsServerSettings = false
    }
}

extension Optional {
    /// Returns the wrapped value and clears the optional.
    mutating func take() -> Wrapped? {
        defer { self = nil }
        return self
    }
}
