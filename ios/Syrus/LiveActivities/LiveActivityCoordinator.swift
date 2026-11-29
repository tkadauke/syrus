import ActivityKit
import Foundation

@MainActor
final class LiveActivityCoordinator {
    static let messageName = "syrusLiveActivity"
    static let registerPath = "/api/v1/app/live_activities"

    private let performer: WebRequestPerforming
    private let server: () -> ServerURL?

    init(performer: WebRequestPerforming, server: @escaping () -> ServerURL?) {
        self.performer = performer
        self.server = server
    }

    func start(jobID: Int) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled,
              Activity<SyrusJobActivityAttributes>.activities.count < LiveActivity.maximumActive else { return }
        let attributes = SyrusJobActivityAttributes(jobID: jobID, deepLink: "/jobs/\(jobID)")
        let initial = SyrusJobActivityAttributes.ContentState(phase: "Starting", outcome: nil, startedAt: Date())
        guard let activity = try? Activity.request(attributes: attributes, content: .init(state: initial, staleDate: Date().addingTimeInterval(8 * 3600)), pushType: .token) else { return }

        Task {
            for await token in activity.pushTokenUpdates {
                guard let server = self.server() else { continue }
                let body: [String: Any] = [
                    "job_id": jobID, "activity_id": activity.id,
                    "push_token": token.map { String(format: "%02x", $0) }.joined(),
                    "server_identifier": PushRegistrationService.serverIdentifier(for: server)
                ]
                _ = try? await self.performer.send(method: "POST", path: Self.registerPath, jsonBody: body)
            }
        }
    }

    func endAll() async {
        for activity in Activity<SyrusJobActivityAttributes>.activities {
            _ = try? await performer.send(method: "DELETE", path: "\(Self.registerPath)/\(activity.id)", jsonBody: [:])
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}

enum LiveActivity { static let maximumActive = 3 }
