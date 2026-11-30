import SwiftUI
import WidgetKit

private struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: SyrusWidgetSnapshot?
}

private struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry { .init(date: .now, snapshot: Self.preview) }
    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        completion(.init(date: .now, snapshot: context.isPreview ? Self.preview : SyrusWidgetSnapshotStore.selected()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        completion(Timeline(entries: [.init(date: .now, snapshot: SyrusWidgetSnapshotStore.selected())],
                            policy: .after(.now.addingTimeInterval(30 * 60))))
    }

    static let preview = SyrusWidgetSnapshot(
        serverID: "preview", serverLabel: "syrus.example.com", generatedAt: .now,
        running: [.init(id: 42, title: "Ship the operator dashboard", state: "running", path: "/jobs/42", updatedAt: .now)],
        recent: [.init(id: 41, title: "Improve review handoff", state: "implemented", path: "/jobs/41", updatedAt: .now)],
        attention: [.init(id: 7, kind: "approval_request", title: "Approve the release", path: "/jobs/40", createdAt: .now)]
    )
}

private struct WidgetShell<Content: View>: View {
    let snapshot: SyrusWidgetSnapshot?
    @ViewBuilder let content: (SyrusWidgetSnapshot) -> Content

    var body: some View {
        Group {
            if let snapshot {
                VStack(alignment: .leading, spacing: 8) {
                    HStack { Text("Syrus").font(.headline); Spacer(); Text(snapshot.serverLabel).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                    content(snapshot)
                    Spacer(minLength: 0)
                    if Date().timeIntervalSince(snapshot.generatedAt) > 3600 {
                        Label {
                            Text("Last updated \(snapshot.generatedAt, style: .relative)")
                        } icon: {
                            Image(systemName: "wifi.slash")
                        }
                        .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "rectangle.stack.badge.person.crop")
                    Text("Open Syrus and sign in").font(.headline)
                    Text("Activity will appear after the app connects.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

private struct JobsWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: SnapshotEntry
    var body: some View {
        WidgetShell(snapshot: entry.snapshot) { snapshot in
            let items = snapshot.running.isEmpty ? snapshot.recent : snapshot.running
            Text(snapshot.running.isEmpty ? "Recent Jobs" : "Running Jobs").font(.caption).foregroundStyle(.secondary)
            ForEach(items.prefix(family == .systemSmall ? 1 : 3)) { item in
                if let destination = snapshot.deepLink(for: item.path) {
                    Link(destination: destination) { JobWidgetRow(item: item) }
                } else {
                    JobWidgetRow(item: item)
                }
            }
        }
    }
}

private struct AttentionWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: SnapshotEntry
    var body: some View {
        WidgetShell(snapshot: entry.snapshot) { snapshot in
            Text("Needs attention").font(.caption).foregroundStyle(.secondary)
            if snapshot.attention.isEmpty {
                Label("All clear", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.subheadline)
            } else {
                ForEach(snapshot.attention.prefix(family == .systemSmall ? 1 : 3)) { item in
                    if let destination = snapshot.deepLink(for: item.path) {
                        Link(destination: destination) { AttentionWidgetRow(item: item) }
                    } else {
                        AttentionWidgetRow(item: item)
                    }
                }
            }
        }
    }
}

private struct JobWidgetRow: View {
    let item: SyrusWidgetSnapshot.JobItem

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("JOB-\(item.id) · \(item.state.replacingOccurrences(of: "_", with: " "))").font(.caption2).foregroundStyle(.secondary)
            Text(item.title).font(.caption).fontWeight(.medium).lineLimit(1)
        }
    }
}

private struct AttentionWidgetRow: View {
    let item: SyrusWidgetSnapshot.AttentionItem

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(item.kind.replacingOccurrences(of: "_", with: " ").capitalized).font(.caption2).foregroundStyle(.orange)
            Text(item.title).font(.caption).fontWeight(.medium).lineLimit(1)
        }
    }
}

private struct JobsWidget: Widget {
    let kind = "SyrusJobsWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: SnapshotProvider()) { JobsWidgetView(entry: $0) }
            .configurationDisplayName("Syrus Jobs").description("Running and recently updated Jobs.")
            .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct AttentionWidget: Widget {
    let kind = "SyrusAttentionWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: SnapshotProvider()) { AttentionWidgetView(entry: $0) }
            .configurationDisplayName("Syrus Attention").description("Approvals, questions, and failures needing attention.")
            .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct SyrusWidgetsBundle: WidgetBundle {
    var body: some Widget { JobsWidget(); AttentionWidget() }
}
