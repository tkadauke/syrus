import ActivityKit
import Foundation

struct SyrusJobActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var phase: String
        var outcome: String?
        var startedAt: Date

        enum CodingKeys: String, CodingKey {
            case phase, outcome
            case startedAt = "started-at"
        }
    }

    var jobID: Int
    var deepLink: String
}
