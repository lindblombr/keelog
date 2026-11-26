import KeelogDomain
import SwiftUI

/// WI-007-scope Settings: the FR-1 "always ask which boat" toggle and the
/// default-boat picker. The AI-helper (FR-8) setup screen arrives with its
/// own card; the note below is honest about that.
struct SettingsView: View {
    @Environment(AppContainer.self) private var container

    var body: some View {
        @Bindable var vm = container.settingsVM
        Form {
            Section("Importing documents") {
                Toggle("Ask which boat every time I import", isOn: Binding(
                    get: { vm.askEveryImport },
                    set: { value in Task { await vm.setAskEveryImport(value) } }
                ))
                .accessibilityIdentifier("settings-ask-every-import")

                Picker("Default boat", selection: Binding(
                    get: { vm.currentVesselId },
                    set: { value in Task { await vm.setCurrentVessel(value) } }
                )) {
                    Text("None yet").tag(Optional<UUID>.none)
                    ForEach(vm.vessels) { vessel in
                        Text(vessel.name).tag(Optional(vessel.id))
                    }
                }
                .disabled(vm.askEveryImport)
                .accessibilityIdentifier("settings-default-vessel")

                Text("With “Ask” on, Keelog always confirms the boat before it reads a document.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("AI helper") {
                Text("Keelog reads invoices and manuals with your AI helper. The setup screen for pasting your access code is on its way in an update — everything else works meanwhile.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .task { await vm.load() }
        .accessibilityIdentifier("settings-view")
    }
}
