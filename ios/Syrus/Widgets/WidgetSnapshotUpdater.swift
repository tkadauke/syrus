import Foundation
import WidgetKit

@MainActor
final class WidgetSnapshotUpdater {
    static let path = "/api/v1/app/widget_snapshot"
    private let defaults: UserDefaults?
    private let reloadTimelines: () -> Void
    private var generation = 0

    init(
        defaults: UserDefaults? = UserDefaults(suiteName: SyrusWidgetSnapshotStore.appGroup),
        reloadTimelines: @escaping () -> Void = { WidgetCenter.shared.reloadAllTimelines() }
    ) {
        self.defaults = defaults
        self.reloadTimelines = reloadTimelines
    }

    func refresh(
        server: ServerURL?,
        via performer: WebRequestPerforming,
        remainsSelected: @escaping () -> Bool = { true }
    ) async {
        guard let server else { return }
        generation += 1
        let requestGeneration = generation
        let serverID = PushRegistrationService.serverIdentifier(for: server)
        SyrusWidgetSnapshotStore.select(serverID: serverID, defaults: defaults)
        reloadTimelines()
        guard let response = try? await performer.perform(method: "GET", path: Self.path, jsonBody: [:])
        else { return }
        guard requestGeneration == generation, remainsSelected() else { return }

        if response.status == 401 || response.status == 403 {
            SyrusWidgetSnapshotStore.remove(serverID: serverID, defaults: defaults)
            reloadTimelines()
            return
        }
        guard response.status == 200,
              let body = response.body.data(using: .utf8),
              var snapshot = try? JSONDecoder.widget.decode(SnapshotPayload.self, from: body)
        else { return }

        snapshot.serverID = serverID
        snapshot.serverLabel = server.host
        SyrusWidgetSnapshotStore.save(snapshot.value, defaults: defaults)
        reloadTimelines()
    }

    private struct SnapshotPayload: Decodable {
        var serverID = ""
        var serverLabel = ""
        let generatedAt: Date
        let running: [SyrusWidgetSnapshot.JobItem]
        let recent: [SyrusWidgetSnapshot.JobItem]
        let attention: [SyrusWidgetSnapshot.AttentionItem]

        var value: SyrusWidgetSnapshot {
            .init(serverID: serverID, serverLabel: serverLabel, generatedAt: generatedAt,
                  running: running, recent: recent, attention: attention)
        }

        private enum CodingKeys: String, CodingKey { case generatedAt, running, recent, attention }
    }
}
