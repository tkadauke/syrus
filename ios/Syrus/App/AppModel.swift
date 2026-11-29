import Foundation

/// Composition root shared by SwiftUI views and the UIKit app delegate.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let servers: ServerStore
    let web: WebViewModel
    let push: PushCoordinator
    let liveActivities: LiveActivityCoordinator

    /// Deep link from a tapped notification, consumed once the web view is ready.
    @Published var pendingPath: String?
    @Published var showsDiagnostics = false
    @Published var showsServerSettings = false
    private var pendingOpenedNotificationIDs: [String: [Int]] = [:]
    private var reconcileAgain = false

    init(servers: ServerStore? = nil, web: WebViewModel? = nil, push: PushCoordinator? = nil) {
        let web = web ?? WebViewModel()
        self.servers = servers ?? ServerStore()
        self.web = web
        self.push = push ?? PushCoordinator()
        liveActivities = LiveActivityCoordinator()
        liveActivities.performer = web
        liveActivities.selectedServer = { [weak self] in self?.servers.selected }
        liveActivities.deviceToken = { [weak self] in self?.push.service.token }
        web.webView.configuration.userContentController.add(liveActivities, name: LiveActivityCoordinator.messageName)
        web.onPageActivity = { [weak self] in
            self?.syncPush()
            Task { await self?.reconcileNotifications() }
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

    func syncPush() {
        guard let server = servers.selected else { return }
        Task { await push.service.syncIfNeeded(server: server, via: web) }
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
        showsServerSettings = true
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
