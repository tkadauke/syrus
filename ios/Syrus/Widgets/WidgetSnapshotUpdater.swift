import Foundation
import WidgetKit

@MainActor
final class WidgetSnapshotUpdater {
    static let path = "/api/v1/app/widget_snapshot"

    func refresh(server: ServerURL?, via performer: WebRequestPerforming) async {
        guard let server else { return }
        let serverID = PushRegistrationService.serverIdentifier(for: server)
        SyrusWidgetSnapshotStore.select(serverID: serverID)
        WidgetCenter.shared.reloadAllTimelines()
        guard let response = try? await performer.perform(method: "GET", path: Self.path, jsonBody: [:])
        else { return }

        if response.status == 401 || response.status == 403 {
            SyrusWidgetSnapshotStore.remove(serverID: serverID)
            WidgetCenter.shared.reloadAllTimelines()
            return
        }
        guard response.status == 200,
              let body = response.body.data(using: .utf8),
              var snapshot = try? JSONDecoder.widget.decode(SnapshotPayload.self, from: body)
        else { return }

        snapshot.serverID = serverID
        snapshot.serverLabel = server.host
        SyrusWidgetSnapshotStore.save(snapshot.value)
        WidgetCenter.shared.reloadAllTimelines()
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

private extension JSONDecoder {
    static var widget: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}
