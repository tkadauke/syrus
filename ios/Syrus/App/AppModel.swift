import Foundation

/// Composition root shared by SwiftUI views and the UIKit app delegate.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let servers: ServerStore
    let web: WebViewModel
    let push: PushCoordinator
    let spotlight: SpotlightStore
    let widgets = WidgetSnapshotUpdater()
    lazy var liveActivities = LiveActivityCoordinator(performer: web, server: { [weak self] in self?.servers.selected })

    /// Deep link from a tapped notification, consumed once the web view is ready.
    @Published var pendingPath: String?
    @Published var showsDiagnostics = false
    @Published var showsServerSettings = false
    @Published var showsAppSettings = false
    @Published var deepLinkPrompt: DeepLinkPrompt?
    @Published var showsSearch = false
    private var pendingOpenedNotificationIDs: [String: [Int]] = [:]
    private var reconcileAgain = false

    init(servers: ServerStore? = nil, web: WebViewModel? = nil, push: PushCoordinator? = nil, spotlight: SpotlightStore? = nil) {
        let web = web ?? WebViewModel()
        self.servers = servers ?? ServerStore()
        self.web = web
        self.push = push ?? PushCoordinator()
        self.spotlight = spotlight ?? SpotlightStore()
        web.onPageActivity = { [weak self] in
            self?.syncPush()
            Task { await self?.reconcileNotifications() }
            Task { await self?.refreshWidgets() }
        }
        web.openAppSettings = { [weak self] in self?.openAppSettings() }
        web.onPageVisited = { [weak self] server, path, title in
            guard let self, self.servers.recent.contains(server) else { return }
            let token = self.spotlight.writeToken(for: server)
            Task {
                guard self.servers.recent.contains(server) else { return }
                await self.spotlight.record(server: server, path: path, pageTitle: title, token: token)
            }
        }
        web.onConfiguredRepositories = { [weak self] server, repositories in
            guard let self, self.servers.recent.contains(server) else { return }
            let token = self.spotlight.writeToken(for: server)
            Task {
                guard self.servers.recent.contains(server) else { return }
                await self.spotlight.syncRepositories(server: server, repositories: repositories, token: token)
            }
        }
        web.onSignedOut = { [weak self] server in
            guard let self else { return }
            self.spotlight.invalidateWrites(for: server)
            Task { await self.spotlight.remove(server: server) }
        }
        self.servers.onForget = { [weak self] server in
            guard let self else { return }
            self.web.invalidateConfiguredRepositorySync(for: server)
            self.spotlight.invalidateWrites(for: server)
            Task { await self.spotlight.remove(server: server) }
        }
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

    /// Extensions wake the app with a configured origin and destination hint.
    /// Staged content remains in the App Group and is read through the
    /// origin-checked bridge.
    func openIntakeURL(_ url: URL) async {
        guard url.scheme == "syrus", url.host == "intake" else { return }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard let origin = components?.queryItems?.first(where: { $0.name == "server" })?.value,
              let server = try? ServerURL.parse(origin),
              servers.recent.contains(server) else { return }
        let path: String
        if let requestedPath = components?.queryItems?.first(where: { $0.name == "path" })?.value {
            guard requestedPath.range(of: #"^/chats/[0-9]+$"#, options: .regularExpression) != nil else { return }
            path = requestedPath
        } else {
            path = "/chats"
        }
        await changeServer(to: server)
        open(path: path)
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

    /// Spotlight can briefly return an item after asynchronous deletion. Never
    /// re-add a removed server from that stale system result.
    @discardableResult
    func openSpotlight(url: URL) -> Bool {
        guard let route = DeepLinkRoute.parse(url), servers.recent.contains(route.server) else { return false }
        return open(url: url)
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

    func refreshWidgets() async {
        let server = servers.selected
        await widgets.refresh(
            server: server,
            via: web,
            remainsSelected: { [weak self] in self?.servers.selected == server }
        )
    }

    func reconcileNotifications(openedNotification: PushCoordinator.OpenedNotification? = nil, via performer: WebRequestPerforming? = nil) async {
        if let openedNotification {
            var pending = pendingOpenedNotificationIDs[openedNotification.serverID, default: []]
            if !pending.contains(openedNotification.notificationID) {
                pending.append(openedNotification.notificationID)
                if pending.count > NotificationReconciler.limit { pending.removeFirst() }
                pendingOpenedNotificationIDs[openedNotification.serverID] = pending
            }
        }
        let submittedServer = servers.selected
        let submittedServerID = submittedServer.map { PushRegistrationService.serverIdentifier(for: $0) }
        let submittedOpenedNotificationIDs = submittedServerID.flatMap { pendingOpenedNotificationIDs[$0] } ?? []
        let outcome = await push.reconciler.reconcile(
            server: submittedServer,
            openedNotificationIDs: submittedOpenedNotificationIDs,
            via: performer ?? web,
            remainsSelected: { [weak self] in self?.servers.selected == submittedServer }
        )
        if outcome == .busy {
            reconcileAgain = true
            return
        }
        if case .applied(let openedNotificationIDs) = outcome,
           let submittedServerID {
            let acknowledgedIDs = Set(openedNotificationIDs)
            pendingOpenedNotificationIDs[submittedServerID]?.removeAll { acknowledgedIDs.contains($0) }
            if pendingOpenedNotificationIDs[submittedServerID]?.isEmpty == true {
                pendingOpenedNotificationIDs.removeValue(forKey: submittedServerID)
            }
        }
        if reconcileAgain {
            reconcileAgain = false
            await reconcileNotifications(via: performer)
        }
    }

    func openServerSettings() {
        showsDiagnostics = false
        showsAppSettings = false
        showsServerSettings = true
    }

    func openAppSettings() {
        showsDiagnostics = false
        showsServerSettings = false
        showsAppSettings = true
    }

    func openSearch() {
        showsAppSettings = false
        showsSearch = true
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
            await liveActivities.endAll()
            await push.service.unregister(via: web)
            push.resetServerState()
            web.tearDown()
            await web.resetWebsiteData(for: previous)
        }
        if resetDestination { await web.resetWebsiteData(for: server) }
        pendingPath = path
        reconcileAgain = false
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
