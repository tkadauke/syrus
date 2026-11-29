import ActivityKit
import SwiftUI
import WidgetKit

@main
struct SyrusLiveActivityBundle: WidgetBundle {
    var body: some Widget { JobLiveActivityWidget() }
}

struct JobLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: JobActivityAttributes.self) { context in
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("JOB-\(context.attributes.jobID)").font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(context.state.outcome ?? context.state.phase).font(.headline)
                }
                Spacer()
                if !context.state.terminal {
                    Text(context.state.startedAt, style: .timer).font(.subheadline.monospacedDigit())
                }
            }
            .padding()
            .activityBackgroundTint(Color(.systemBackground))
            .widgetURL(URL(string: "syrus://job/\(context.attributes.jobID)"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text("JOB-\(context.attributes.jobID)").font(.caption.monospaced()) }
                DynamicIslandExpandedRegion(.trailing) { Text(context.state.startedAt, style: .timer).monospacedDigit() }
                DynamicIslandExpandedRegion(.bottom) { Text(context.state.outcome ?? context.state.phase) }
            } compactLeading: {
                Image(systemName: context.state.terminal ? "checkmark.circle" : "gearshape.2")
            } compactTrailing: {
                Text(context.state.startedAt, style: .timer).monospacedDigit()
            } minimal: {
                Image(systemName: "gearshape.2")
            }
            .widgetURL(URL(string: "syrus://job/\(context.attributes.jobID)"))
        }
    }
}
