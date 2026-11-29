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
                .onOpenURL { url in Task { await model.openIntakeURL(url) } }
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
                    onOpenServerSettings: model.openServerSettings
                )
            }
            .sheet(isPresented: $model.showsServerSettings) {
                ServerSettingsView(
                    store: model.servers,
                    onSelect: { server in Task { await model.changeServer(to: server) } }
                )
            }
        } else {
            ConnectionView(store: model.servers)
        }
    }
}

private struct AppSettingsView: View {
    let server: ServerURL
    let notificationsStatus: String
    let onReload: () -> Void
    let onEnableNotifications: () -> Void
    let onShowDiagnostics: () -> Void
    let onOpenServerSettings: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("App") {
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
