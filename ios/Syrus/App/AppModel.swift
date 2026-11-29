import Foundation

/// Composition root shared by SwiftUI views and the UIKit app delegate.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let servers: ServerStore
    let web: WebViewModel
    let push: PushCoordinator
    let widgets = WidgetSnapshotUpdater()
    lazy var liveActivities = LiveActivityCoordinator(performer: web, server: { [weak self] in self?.servers.selected })

    /// Deep link from a tapped notification, consumed once the web view is ready.
    @Published var pendingPath: String?
    @Published var showsDiagnostics = false
    @Published var showsServerSettings = false
    @Published var showsAppSettings = false
    private var pendingOpenedNotificationIDs: [String: [Int]] = [:]
    private var reconcileAgain = false

    init(servers: ServerStore? = nil, web: WebViewModel? = nil, push: PushCoordinator? = nil) {
        let web = web ?? WebViewModel()
        self.servers = servers ?? ServerStore()
        self.web = web
        self.push = push ?? PushCoordinator()
        web.onPageActivity = { [weak self] in
            self?.syncPush()
            Task { await self?.reconcileNotifications() }
            Task { await self?.refreshWidgets() }
        }
        web.openAppSettings = { [weak self] in self?.openAppSettings() }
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

    /// Moves the shell to another server without carrying session or push state
    /// across origins. RootView reconnects after the selection changes.
    func changeServer(to server: ServerURL) async {
        guard server != servers.selected else {
            showsServerSettings = false
            return
        }

        if let previous = servers.selected {
            await liveActivities.endAll()
            await push.service.unregister(via: web)
            push.resetServerState()
            web.tearDown()
            await web.resetWebsiteData(for: previous)
        }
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
