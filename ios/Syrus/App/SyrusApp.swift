import CoreSpotlight
import SwiftUI

@main
struct SyrusApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .onOpenURL { url in
                    guard url.scheme == "syrus",
                          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                          let path = components.queryItems?.first(where: { $0.name == "path" })?.value,
                          path.hasPrefix("/jobs/") else { return }
                    model.open(path: path)
                }
                .task { await model.push.refreshAuthorization() }
                .onOpenURL { url in
                    if url.scheme == "syrus" {
                        Task { await model.openIntakeURL(url) }
                    } else if !model.open(url: url) {
                        UIApplication.shared.open(url)
                    }
                }
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    if let url = activity.contentAttributeSet?.contentURL { _ = model.openSpotlight(url: url) }
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    Task { await model.push.refreshAuthorization() }
                    model.web.resume()
                    model.syncPush()
                    Task { await model.reconcileNotifications() }
                    Task { await model.refreshWidgets() }
                }
        }
    }
}

struct RootView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let server = model.servers.selected {
            WebContainerView(
                server: server,
                model: model.web,
                onOpenSettings: model.openServerSettings,
                onEnableNotifications: { Task { await model.push.enableNotifications() } },
                onShowDiagnostics: { model.showsDiagnostics = true },
                onOpenSearch: model.openSearch,
                notificationsStatus: model.push.statusLabel
                , onStartLiveActivity: { jobID in Task { await model.liveActivities.start(jobID: jobID) } }
            )
            .task(id: server) { model.connect() }
            .sheet(isPresented: $model.showsDiagnostics) { DiagnosticsView(model: model) }
            .sheet(isPresented: $model.showsAppSettings) {
                AppSettingsView(
                    server: server,
                    notificationsStatus: model.push.statusLabel,
                    onReload: {
                        model.showsAppSettings = false
                        model.web.reload()
                    },
                    onEnableNotifications: { Task { await model.push.enableNotifications() } },
                    onShowDiagnostics: {
                        model.showsAppSettings = false
                        model.showsDiagnostics = true
                    },
                    onOpenSearch: model.openSearch,
                    onOpenServerSettings: model.openServerSettings
                )
            }
            .sheet(isPresented: $model.showsSearch) {
                NativeSearchView(server: server, spotlight: model.spotlight) { url in _ = model.open(url: url) }
            }
            .sheet(isPresented: $model.showsServerSettings) {
                ServerSettingsView(
                    store: model.servers,
                    onSelect: { server in Task { await model.changeServer(to: server) } }
                )
            }
            .alert(item: $model.deepLinkPrompt) { prompt in
                switch prompt.kind {
                case .switchServer:
                    Alert(
                        title: Text("Switch Syrus server?"),
                        message: Text("This link opens on \(prompt.route.server.host). Your current server session will be disconnected."),
                        primaryButton: .default(Text("Switch Server"), action: model.confirmDeepLink),
                        secondaryButton: .cancel(model.cancelDeepLink)
                    )
                case .addServer:
                    Alert(
                        title: Text("Add Syrus server?"),
                        message: Text("This link is from \(prompt.route.server.host), which is not in your server list. It will be added with a fresh web session."),
                        primaryButton: .default(Text("Add and Open"), action: model.confirmDeepLink),
                        secondaryButton: .cancel(model.cancelDeepLink)
                    )
                }
            }
        } else {
            ConnectionView(store: model.servers)
                .onOpenURL { url in
                    if !model.open(url: url) { UIApplication.shared.open(url) }
                }
                .alert(item: $model.deepLinkPrompt) { prompt in
                    Alert(
                        title: Text("Add Syrus server?"),
                        message: Text("Open this link on \(prompt.route.server.host) with a fresh web session?"),
                        primaryButton: .default(Text("Add and Open"), action: model.confirmDeepLink),
                        secondaryButton: .cancel(model.cancelDeepLink)
                    )
                }
        }
    }
}

private struct AppSettingsView: View {
    let server: ServerURL
    let notificationsStatus: String
    let onReload: () -> Void
    let onEnableNotifications: () -> Void
    let onShowDiagnostics: () -> Void
    let onOpenSearch: () -> Void
    let onOpenServerSettings: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("App") {
                    Button("Search", systemImage: "magnifyingglass", action: onOpenSearch)
                    Button("Reload", systemImage: "arrow.clockwise", action: onReload)
                    Button(notificationsStatus, systemImage: "bell", action: onEnableNotifications)
                    Button("Diagnostics", systemImage: "stethoscope", action: onShowDiagnostics)
                }
                Section("Server") {
                    Text(server.description).font(.body.monospaced()).textSelection(.enabled)
                    Button("Server settings", systemImage: "server.rack", action: onOpenServerSettings)
                }
            }
            .navigationTitle("App Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .accessibilityIdentifier("app-settings")
    }
}
