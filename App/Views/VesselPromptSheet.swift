import KeelogDomain
import KeelogPipelines
import SwiftUI

/// The FR-1 prompt: "Which boat is this for?" — pick an existing boat or
/// create one (name + engine quick-add chips) in a single sheet. Answers
/// flow through `ImportPipeline.assignVessel`, which stores the final
/// `documents.vessel_id` (never mis-assigned — asserted in WI-007 tests).
struct VesselPromptSheet: View {
    let documentIDs: [UUID]
    let container: AppContainer

    enum Mode: String, CaseIterable {
        case existing = "Pick a boat"
        case create = "New boat"
    }

    @State private var mode: Mode = .existing
    @State private var vessels: [Vessel] = []
    @State private var picked: UUID?
    @State private var name = ""
    @State private var chips: Set<EngineChip> = []
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Which boat is this for?")
                .font(.title2.weight(.semibold))
            Text(documentCopy)
                .foregroundStyle(.secondary)

            Picker("Add the document to:", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch mode {
            case .existing: existingPane
            case .create: createPane
            }

            HStack {
                Button("Not now") { container.intakeVM.promptDeferred() }
                    .disabled(working)
                    .accessibilityIdentifier("vessel-prompt-defer")
                Spacer()
                if mode == .existing {
                    Button("Use this boat") {
                        guard let picked else { return }
                        submit { await container.intakeVM.promptChoseExisting(vesselID: picked) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(picked == nil || working)
                    .accessibilityIdentifier("vessel-prompt-choose")
                } else {
                    Button("Create and use") {
                        submit {
                            await container.intakeVM.promptCreatedVessel(
                                name: name, quickAdd: EngineChip.allCases.filter(chips.contains)
                            )
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmed.isEmpty || working)
                    .accessibilityIdentifier("vessel-prompt-create")
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .task { await load() }
        .accessibilityIdentifier("vessel-prompt-sheet")
    }

    private var documentCopy: String {
        documentIDs.count == 1
            ? "Keelog saved the document. Pick a boat and it starts reading."
            : "Keelog saved \(documentIDs.count) documents. Pick a boat and it starts reading them."
    }

    private var existingPane: some View {
        Group {
            if vessels.isEmpty {
                Text("No boats yet — use “New boat”.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Your boats", selection: $picked) {
                    Text("Choose…").tag(Optional<UUID>.none)
                    ForEach(vessels) { vessel in
                        Text(vessel.name).tag(Optional(vessel.id))
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("vessel-prompt-picker")
            }
        }
    }

    private var createPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Boat name (e.g. Sea Ray 280)", text: $name)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("vessel-prompt-name")
            Text("Engines on board?")
                .font(.callout.weight(.medium))
            HStack {
                ForEach(EngineChip.allCases, id: \.self) { chip in
                    Toggle(chip.defaultName, isOn: chipBinding(chip))
                        .toggleStyle(.button)
                        .accessibilityIdentifier("engine-chip-\(chip.rawValue)")
                }
            }
        }
    }

    private func chipBinding(_ chip: EngineChip) -> Binding<Bool> {
        Binding(
            get: { chips.contains(chip) },
            set: { on in if on { chips.insert(chip) } else { chips.remove(chip) } }
        )
    }

    private func load() async {
        vessels = (try? await container.vessels.list()) ?? []
        picked = try? await container.settings.currentVesselId()
    }

    private func submit(_ operation: @escaping @MainActor () async -> Void) {
        working = true
        Task {
            await operation()
            working = false
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
