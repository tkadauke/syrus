import SwiftUI

struct NativeSearchView: View {
    let server: ServerURL
    let spotlight: SpotlightStore
    let open: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var results: [SearchDestination] {
        var values = spotlight.results(matching: query, server: server)
        if let parsed = SearchParser.destination(for: query, server: server), !values.contains(where: { $0.id == parsed.id }) {
            values.append(parsed)
        }
        return values
    }

    var body: some View {
        NavigationStack {
            List(results) { result in
                Button {
                    dismiss()
                    open(result.url)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(result.title).foregroundStyle(.primary)
                        Text(result.subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .overlay {
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView("Search Syrus", systemImage: "magnifyingglass", description: Text("Enter a Job, Epic, Workflow, or Chat ID, a pull request number, repository name, or search terms."))
                }
            }
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "JOB-42, #123, repository, or text")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .accessibilityIdentifier("native-search")
    }
}
