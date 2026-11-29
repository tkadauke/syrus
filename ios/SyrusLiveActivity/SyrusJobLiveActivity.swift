import ActivityKit
import SwiftUI
import WidgetKit

struct SyrusJobLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SyrusJobActivityAttributes.self) { context in
            Link(destination: URL(string: "syrus://open?path=\(context.attributes.deepLink.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")")!) {
                HStack {
                    VStack(alignment: .leading) {
                        Text("JOB-\(context.attributes.jobID)").font(.headline)
                        Text(context.state.outcome ?? context.state.phase).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false).monospacedDigit()
                }.padding()
            }
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text("JOB-\(context.attributes.jobID)").bold() }
                DynamicIslandExpandedRegion(.trailing) { Text(context.state.phase) }
                DynamicIslandExpandedRegion(.bottom) { Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false) }
            } compactLeading: { Text("S") } compactTrailing: { Text(context.state.phase.prefix(3)) } minimal: { Text("S") }
            .widgetURL(URL(string: "syrus://open?path=/jobs/\(context.attributes.jobID)"))
        }
    }
}
