import ActivityKit
import Foundation

struct JobActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var phase: String
        var outcome: String?
        var startedAt: Date
        var updatedAt: Date
        var terminal: Bool
    }

    var jobID: Int
    var jobPath: String
}
