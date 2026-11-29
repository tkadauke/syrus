import ActivityKit
import Foundation
import WebKit

@MainActor
final class LiveActivityCoordinator: NSObject, WKScriptMessageHandler {
    static let messageName = "liveActivity"
    static let maximumActive = 3

    weak var performer: WebRequestPerforming?
    var selectedServer: (() -> ServerURL?)?
    var deviceToken: (() -> String?)?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.messageName,
              let body = message.body as? [String: Any],
              let jobID = (body["jobId"] as? NSNumber)?.intValue,
              let path = body["jobPath"] as? String,
              path == "/jobs/\(jobID)"
        else { return }
        Task { await start(jobID: jobID, jobPath: path) }
    }

    func start(jobID: Int, jobPath: String) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled,
              let performer, let server = selectedServer?(), let deviceToken = deviceToken?()
        else { return }

        let existing = Activity<JobActivityAttributes>.activities.first { $0.attributes.jobID == jobID }
        if existing != nil { return }
        let overflow = Activity<JobActivityAttributes>.activities
            .sorted { $0.content.state.startedAt < $1.content.state.startedAt }
            .prefix(max(0, Activity<JobActivityAttributes>.activities.count - Self.maximumActive + 1))
        for activity in overflow { await activity.end(nil, dismissalPolicy: .immediate) }

        let now = Date()
        let attributes = JobActivityAttributes(jobID: jobID, jobPath: jobPath)
        let state = JobActivityAttributes.ContentState(phase: "Starting", startedAt: now, updatedAt: now, terminal: false)
        guard let activity = try? Activity.request(
            attributes: attributes,
            content: .init(state: state, staleDate: now.addingTimeInterval(8 * 60 * 60)),
            pushType: .token
        ) else { return }

        Task {
            for await tokenData in activity.pushTokenUpdates {
                let token = tokenData.map { String(format: "%02x", $0) }.joined()
                let body: [String: Any] = [
                    "activity_id": activity.id,
                    "push_token": token,
                    "device_token": deviceToken,
                    "server_identifier": PushRegistrationService.serverIdentifier(for: server)
                ]
                let response = try? await performer.perform(method: "POST", path: "/api/v1/app/jobs/\(jobID)/live_activity", jsonBody: body)
                if response?.status != 201 { await activity.end(nil, dismissalPolicy: .immediate) }
            }
        }
    }

    func endAll() async {
        for activity in Activity<JobActivityAttributes>.activities {
            _ = try? await performer?.send(
                method: "DELETE",
                path: "/api/v1/app/jobs/\(activity.attributes.jobID)/live_activity",
                jsonBody: ["activity_id": activity.id]
            )
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
