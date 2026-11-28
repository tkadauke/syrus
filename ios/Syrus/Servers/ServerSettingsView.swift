import SwiftUI

/// Editable state for the native-only server setting. Product preferences,
/// credentials, and account data remain in the web application.
struct ServerSettingsDraft: Equatable {
    var input: String

    init(selected: ServerURL?) {
        input = selected?.description ?? ""
    }

    func server() throws -> ServerURL {
        try ServerURL.parse(input)
    }
}

struct ServerSettingsView: View {
    @ObservedObject var store: ServerStore
    let onSelect: (ServerURL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: ServerSettingsDraft
    @State private var errorMessage: String?

    init(store: ServerStore, onSelect: @escaping (ServerURL) -> Void) {
        self.store = store
        self.onSelect = onSelect
        _draft = State(initialValue: ServerSettingsDraft(selected: store.selected))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Selected Syrus server") {
                    Text(store.selected?.description ?? draft.input)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("selected-server-origin")
                }

                Section {
                    TextField("syrus.example.com", text: $draft.input)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(save)
                        .accessibilityIdentifier("server-settings-url-field")
                } header: {
                    Text("Change server")
                } footer: {
                    if let errorMessage {
                        Text(errorMessage).foregroundStyle(.red)
                            .accessibilityIdentifier("server-settings-url-error")
                    } else {
                        Text("Changing servers clears this server’s web session and repeats push registration after you sign in.")
                    }
                }

                if !store.recent.isEmpty {
                    Section("Recent servers") {
                        ForEach(store.recent, id: \.self) { server in
                            Button(server.description) {
                                draft.input = server.description
                                save()
                            }
                            .foregroundStyle(.primary)
                        }
                    }
                }
            }
            .navigationTitle("Server Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(draft.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("save-server-settings")
                }
            }
        }
    }

    private func save() {
        do {
            let server = try draft.server()
            errorMessage = nil
            onSelect(server)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
