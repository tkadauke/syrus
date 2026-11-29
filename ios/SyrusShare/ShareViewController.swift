import SwiftUI
import UIKit

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let configuration = ShareConfiguration()
        let providers = extensionContext?.inputItems
            .compactMap { ($0 as? NSExtensionItem)?.attachments }
            .flatMap { $0 } ?? []
        let root = ShareRootView(
            configuration: configuration,
            providers: providers,
            cancel: { [weak self] in self?.extensionContext?.cancelRequest(withError: CancellationError()) },
            complete: { [weak self] url in
                self?.extensionContext?.open(url) { _ in self?.extensionContext?.completeRequest(returningItems: nil) }
            }
        )
        let host = UIHostingController(rootView: root)
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor), host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
    }
}

private struct ShareRootView: View {
    let configuration: ShareConfiguration
    let providers: [NSItemProvider]
    let cancel: () -> Void
    let complete: (URL) -> Void

    @State private var server: ServerURL?
    @State private var chat: RecentChat?
    @State private var error: String?
    @State private var isWorking = false

    private var servers: [ServerURL] { configuration.servers() }
    private var chats: [RecentChat] { server.map { configuration.chats(serverOrigin: $0.description) } ?? [] }

    var body: some View {
        NavigationStack {
            Form {
                if !configuration.isAvailable {
                    ContentUnavailableView("Syrus is unavailable", systemImage: "exclamationmark.triangle", description: Text("The shared App Group is not available. Reinstall Syrus or check its signing configuration."))
                } else if servers.isEmpty {
                    ContentUnavailableView("Set up Syrus first", systemImage: "server.rack", description: Text("Open Syrus and configure a server before sharing."))
                } else {
                    Picker("Server", selection: $server) {
                        Text("Choose a server").tag(nil as ServerURL?)
                        ForEach(servers, id: \.self) { Text($0.description).tag($0 as ServerURL?) }
                    }
                    Picker("Chat", selection: $chat) {
                        Text("Choose in Syrus").tag(nil as RecentChat?)
                        ForEach(chats) { Text($0.title).tag($0 as RecentChat?) }
                    }
                    if let error { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Share to Syrus")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isWorking ? "Preparing…" : "Continue", action: submit)
                        .disabled(server == nil || isWorking)
                }
            }
            .onAppear { if server == nil { server = servers.first } }
            .onChange(of: server) { _, _ in chat = nil }
        }
    }

    private func submit() {
        guard let server else { return }
        isWorking = true
        error = nil
        Task {
            do {
                let inputs = try await ShareInputNormalizer().normalize(providers)
                let store = try IntakeStore()
                try ShareHandoff(store: store).stage(inputs, server: server, chat: chat)
                complete(ShareHandoff.deepLink(server: server, chat: chat))
            } catch ShareInputError.tooManyItems(let maximum) {
                error = "Select no more than \(maximum) items."
            } catch ShareInputError.noSupportedItems {
                error = "Syrus can’t use the selected content."
            } catch let caughtError {
                error = "Couldn’t prepare this share: \(caughtError.localizedDescription)"
            }
            isWorking = false
        }
    }
}
