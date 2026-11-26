import KeelogDomain
import SwiftUI

/// Settings: the FR-1 "always ask which boat" toggle, the default-boat
/// picker, and — since WI-014 — the full AI-helper setup (its own view;
/// the placeholder note that lived here is gone now that the real thing
/// arrived).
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
            AIHelperSettingsView()
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .task { await vm.load() }
        .accessibilityIdentifier("settings-view")
    }
}
