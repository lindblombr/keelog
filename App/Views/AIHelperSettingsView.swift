import KeelogPersistence
import SwiftUI

/// Settings ▸ "AI helper" (WI-014, design FR-8 + §5 Flow B setup). The
/// whole screen is boat-manual copy: a helper is a service you sign up
/// for, the thing you paste is an access code, and the options are named
/// by what they're good at — never by the words the glossary forbids.
/// Everything routes through `AIHelperViewModel`, which the hosted
/// walkthrough tests drive headlessly.
struct AIHelperSettingsView: View {
    @Environment(AppContainer.self) private var container
    @State private var showAdvanced = false
    @State private var showWhatSends = false

    var body: some View {
        @Bindable var vm = container.aiVM
        Section {
            Text(UserCopy.aiHelperIntro)
                .font(.caption)
                .foregroundStyle(.secondary)

            helperPicker(vm)

            if vm.selectedEndpoint != nil {
                accessCodeField(vm)

                testRow(vm)

                switch vm.testState {
                case let .failed(paragraph):
                    Text(paragraph)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("ai-helper-failure")
                case let .connected(models):
                    modelPickers(vm, models: models, confirmedLive: vm.modelsConfirmedLive)
                case .idle, .testing:
                    if !vm.availableModels.isEmpty {
                        modelPickers(vm, models: vm.availableModels, confirmedLive: false)
                    }
                }
            }

            HStack {
                Button(UserCopy.aiHelperAdvancedLink) { showAdvanced = true }
                    .accessibilityIdentifier("ai-helper-advanced-link")
                Spacer()
                Button(UserCopy.aiHelperWhatSendsLink) { showWhatSends = true }
                    .accessibilityIdentifier("what-sends-link")
            }
        } header: {
            Text("AI helper")
        }
        .sheet(isPresented: $showAdvanced) {
            AdvancedConnectionSheet()
        }
        .sheet(isPresented: $showWhatSends) {
            WhatKeelogSendsView()
        }
        .task { await vm.load() }
    }

    // MARK: - Who's your helper?

    @ViewBuilder
    private func helperPicker(_ vm: AIHelperViewModel) -> some View {
        if vm.endpoints.isEmpty {
            // Fresh install: offer the two one-tap starters first.
            Text(UserCopy.aiHelperWhoTitle)
                .font(.callout.weight(.semibold))
            HStack(spacing: 10) {
                ForEach(Array(vm.presets.enumerated()), id: \.offset) { _, preset in
                    Button(preset.label) { Task { await vm.choose(preset) } }
                        .accessibilityIdentifier("ai-helper-preset-\(preset.label.lowercased())")
                }
            }
        } else {
            Picker(UserCopy.aiHelperWhoTitle, selection: Binding(
                get: { vm.defaultEndpointId },
                set: { value in Task { await vm.selectEndpoint(value) } }
            )) {
                ForEach(vm.endpoints) { endpoint in
                    Text(endpoint.label).tag(Optional(endpoint.id))
                }
            }
            .accessibilityIdentifier("ai-helper-provider-picker")
        }
    }

    // MARK: - Access code

    @ViewBuilder
    private func accessCodeField(_ vm: AIHelperViewModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // A standard, boxy, roomy field: label left, rounded-border
            // input right (user feedback: the borderless mini-field was
            // an ambiguous click target with no visible edges).
            LabeledContent {
                HStack(spacing: 8) {
                    SecureField(UserCopy.aiHelperCodePrompt, text: Binding(
                        get: { vm.accessCodeDraft },
                        set: { vm.accessCodeDraft = $0 }
                    ))
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 280, idealWidth: 340)
                        .accessibilityLabel(UserCopy.aiHelperCodeVoiceOver)
                        .accessibilityIdentifier("ai-helper-code-field")
                    Button(UserCopy.aiHelperSaveCodeButton) { Task { await vm.saveAccessCode() } }
                        .disabled(vm.accessCodeDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityIdentifier("ai-helper-save-code")
                }
            } label: {
                Text(UserCopy.aiHelperCodeTitle)
            }
            if vm.secretStored {
                Label(UserCopy.aiHelperCodeSaved, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            Text(UserCopy.aiHelperCodeHint)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Test

    @ViewBuilder
    private func testRow(_ vm: AIHelperViewModel) -> some View {
        HStack(spacing: 10) {
            Button(UserCopy.aiHelperTestButton) { Task { await vm.runTest() } }
                .disabled(vm.testState == .testing)
                .accessibilityLabel(UserCopy.aiHelperTestVoiceOver)
                .accessibilityIdentifier("ai-helper-test-button")
            switch vm.testState {
            case .testing:
                ProgressView().controlSize(.small)
                Text(UserCopy.aiHelperTestingLabel)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .connected:
                Label(UserCopy.aiHelperConnectedLabel, systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                    .accessibilityIdentifier("ai-helper-connected")
            default:
                EmptyView()
            }
        }
    }

    // MARK: - Picks

    @ViewBuilder
    private func modelPickers(
        _ vm: AIHelperViewModel, models: [AIHelperViewModel.ConfirmedModel], confirmedLive: Bool
    ) -> some View {
        if vm.modelsRefreshing {
            ProgressView().controlSize(.small)
        }
        Picker(UserCopy.aiHelperBestTitle, selection: Binding(
            get: { vm.defaultModel },
            set: { value in Task { await vm.setDefaultModel(value) } }
        )) {
            Text("None — I’ll do the reading myself").tag(Optional<String>.none)
            ForEach(models) { option in
                Text(optionLine(option)).tag(Optional(option.id))
            }
        }
        .accessibilityLabel(UserCopy.aiHelperDefaultVoiceOver)
        .accessibilityIdentifier("ai-helper-default-picker")
        .onTapGesture { Task { await vm.refreshModels() } }
        if !confirmedLive && !models.isEmpty {
            Text(UserCopy.aiHelperUnconfirmedHint)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Text(UserCopy.aiHelperBestHint)
            .font(.caption)
            .foregroundStyle(.secondary)

        DisclosureGroup(UserCopy.aiHelperFasterTitle) {
            Picker(UserCopy.aiHelperFasterTitle, selection: Binding(
                get: { vm.fasterModel },
                set: { value in Task { await vm.setFasterModel(value) } }
            )) {
                Text("Use the same one").tag(Optional<String>.none)
                ForEach(models) { option in
                    Text(optionLine(option)).tag(Optional(option.id))
                }
            }
            .labelsHidden()
            .onTapGesture { Task { await vm.refreshModels() } }
            Text(UserCopy.aiHelperFasterHint)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("ai-helper-faster-disclosure")
    }

    /// "Claude Opus 4.1 — Best for reading documents"
    private func optionLine(_ option: AIHelperViewModel.ConfirmedModel) -> String {
        if let tag = option.tag { "\(option.displayName) — \(tag)" } else { option.displayName }
    }
}
