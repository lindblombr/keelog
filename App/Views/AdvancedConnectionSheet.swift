import KeelogDomain
import KeelogPersistence
import SwiftUI

/// The Advanced connection sheet (WI-014, FR-8 "Advanced…").
///
/// GLOSSARY ALLOWLIST: this file is one of the two exempt files in the
/// copy-scan test (`*Advanced*`) — it is the documented place where the
/// owner may meet technical words. The copy is still deliberately plain;
/// the address field validates live and cleartext http only exists behind
/// an explicit checkbox with its warning attached.
struct AdvancedConnectionSheet: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    @State private var editing: ProviderEndpoint?
    @State private var label = ""
    @State private var wire: ProviderEndpoint.WireFormat = .anthropic
    @State private var address = ""
    @State private var allowInsecure = false
    @State private var helperName = ""
    @State private var savedOnce = false
    @State private var pendingDelete: ProviderEndpoint?

    var body: some View {
        @Bindable var vm = container.aiVM
        NavigationStack {
            Form {
                Text(UserCopy.advIntro)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Section {
                    // Every input is a labeled row with a bordered,
                    // roomy field and a grayed example inside (user
                    // feedback: unlabeled borderless fields gave no
                    // clue where text belonged).
                    TextField(UserCopy.advNameTitle, text: $label,
                              prompt: Text(UserCopy.advNamePrompt))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("adv-name-field")
                    Picker(UserCopy.advTalksTitle, selection: $wire) {
                        Text(UserCopy.advTalksAnthropic).tag(ProviderEndpoint.WireFormat.anthropic)
                        Text(UserCopy.advTalksOpenAI).tag(ProviderEndpoint.WireFormat.openai)
                    }
                    .accessibilityIdentifier("adv-wire-picker")

                    TextField(UserCopy.advAddressTitle, text: $address,
                              prompt: Text("https://helper.example.com"))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("adv-address-field")
                    if let problem = vm.addressProblem(for: address, allowInsecure: allowInsecure) {
                        Text(problem)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    Toggle(UserCopy.advInsecureTitle, isOn: $allowInsecure)
                        .accessibilityIdentifier("adv-insecure-toggle")
                    if allowInsecure {
                        Text(UserCopy.advInsecureWarning)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    TextField(UserCopy.advHelperNameTitle, text: $helperName,
                              prompt: Text(UserCopy.advHelperNameHint))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("adv-helper-name")
                    Text(UserCopy.advHelperNameHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Button(editing == nil ? UserCopy.advAddButton : UserCopy.advSaveButton) {
                            Task {
                                await vm.saveAdvanced(
                                    editing: editing, label: label, wire: wire,
                                    baseUrl: address, allowInsecure: allowInsecure,
                                    modelId: helperName
                                )
                                savedOnce = true
                            }
                        }
                        .disabled(vm.addressProblem(for: address, allowInsecure: allowInsecure) != nil)
                        .accessibilityIdentifier("adv-save-button")
                        if savedOnce {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    }
                }

                // Hand-built (non-preset) connections: edit or remove —
                // removal confirms and purges the Keychain half.
                let handBuilt = vm.endpoints.filter { endpoint in
                    !vm.presets.contains { $0.baseUrl == endpoint.baseUrl && $0.wire == endpoint.wire }
                }
                if !handBuilt.isEmpty {
                    Section(UserCopy.advExistingTitle) {
                        ForEach(handBuilt) { endpoint in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(endpoint.label)
                                    Text(endpoint.baseUrl)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Edit") { load(endpoint) }
                                    .accessibilityIdentifier("adv-edit-\(endpoint.id.uuidString)")
                                Button(UserCopy.advDeleteButton, role: .destructive) {
                                    pendingDelete = endpoint
                                }
                                .accessibilityIdentifier("adv-delete-\(endpoint.id.uuidString)")
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(UserCopy.advTitle)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("adv-done-button")
                }
            }
            .task { await vm.load() }
            .confirmationDialog(
                UserCopy.advDeleteConfirmTitle,
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDelete
            ) { endpoint in
                Button(UserCopy.advDeleteConfirmAction, role: .destructive) {
                    Task {
                        await vm.delete(endpoint: endpoint.id)
                        if editing?.id == endpoint.id { clearForm() }
                        pendingDelete = nil
                    }
                }
                Button("Keep it", role: .cancel) { pendingDelete = nil }
            } message: { _ in
                Text(UserCopy.advDeleteConfirmBody)
            }
        }
        .frame(minWidth: 480, minHeight: 480)
        .accessibilityIdentifier("advanced-connection-sheet")
    }

    private func load(_ endpoint: ProviderEndpoint) {
        editing = endpoint
        label = endpoint.label
        wire = endpoint.wire
        address = endpoint.baseUrl
        allowInsecure = endpoint.allowInsecure
        helperName = endpoint.defaultModel ?? ""
        savedOnce = false
    }

    private func clearForm() {
        editing = nil
        label = ""; address = ""; helperName = ""
        allowInsecure = false; savedOnce = false
    }
}
