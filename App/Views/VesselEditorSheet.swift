import KeelogDomain
import KeelogPersistence
import KeelogPipelines
import SwiftUI

/// WI-014 (FR-1): one editor for both "Add a boat" and "Edit boat".
/// Create mode offers the engine quick-add chips (with editable names,
/// like the tour); edit mode keeps the vessel fields (systems live with
/// the boat and are managed where work gets logged).
struct VesselEditorSheet: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    /// nil = create; otherwise the vessel row is fetched once on open.
    let editingID: UUID?
    @State private var editing: Vessel?

    @State private var name = ""
    @State private var make = ""
    @State private var model = ""
    @State private var yearText = ""
    @State private var hullId = ""
    @State private var notes = ""
    @State private var engines: [OnboardingViewModel.EngineEntry] = []
    @State private var notice: String?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(editingID == nil ? UserCopy.boatEditorCreateTitle : UserCopy.boatEditorEditTitle)
                .font(.title2.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text(UserCopy.boatEditorNamePrompt).foregroundStyle(.secondary)
                    TextField(UserCopy.boatEditorNamePrompt, text: $name)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("vessel-editor-name")
                }
                GridRow {
                    Text(UserCopy.boatEditorMakePrompt).foregroundStyle(.secondary)
                    TextField(UserCopy.boatEditorMakePrompt, text: $make)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("vessel-editor-make")
                }
                GridRow {
                    Text(UserCopy.boatEditorModelPrompt).foregroundStyle(.secondary)
                    TextField(UserCopy.boatEditorModelPrompt, text: $model)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("vessel-editor-model")
                }
                GridRow {
                    Text(UserCopy.boatEditorYearPrompt).foregroundStyle(.secondary)
                    TextField(UserCopy.boatEditorYearPrompt, text: $yearText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110, alignment: .leading)
                        .accessibilityIdentifier("vessel-editor-year")
                }
                GridRow {
                    Text(UserCopy.boatEditorHullPrompt).foregroundStyle(.secondary)
                    TextField(UserCopy.boatEditorHullPrompt, text: $hullId)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("vessel-editor-hull")
                }
                GridRow(alignment: .top) {
                    Text(UserCopy.boatEditorNotesPrompt).foregroundStyle(.secondary)
                    TextField(UserCopy.boatEditorNotesPrompt, text: $notes, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...4)
                        .accessibilityIdentifier("vessel-editor-notes")
                }
            }
            if editingID == nil {
                Text(UserCopy.boatEditorEnginesPrompt)
                    .font(.callout.weight(.medium))
                HStack {
                    ForEach(EngineChip.allCases, id: \.self) { chip in
                        Toggle(chip.defaultName, isOn: chipBinding(chip))
                            .toggleStyle(.button)
                            .accessibilityIdentifier("vessel-editor-chip-\(chip.rawValue)")
                    }
                }
                ForEach($engines) { $entry in
                    TextField(entry.chip.defaultName, text: $entry.name)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 260)
                        .accessibilityLabel("Name for \(entry.chip.defaultName)")
                        .accessibilityIdentifier("vessel-editor-chip-name-\(entry.chip.rawValue)")
                }
            }
            if let notice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("vessel-editor-notice")
            }
            HStack {
                Button(UserCopy.boatEditorCancel) { dismiss() }
                Spacer()
                Button(UserCopy.boatEditorSave) { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || working)
                    .accessibilityIdentifier("vessel-editor-save")
            }
        }
        .padding(24)
        .frame(width: 460)
        .onAppear(perform: fill)
        .task {
            if editing == nil, let editingID {
                editing = (try? await container.vessels.fetch(id: editingID)) ?? nil
                if editing != nil { fill() }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vessel-editor-sheet")
    }

    private func fill() {
        guard let editing else { return }
        name = editing.name
        make = editing.make ?? ""
        model = editing.model ?? ""
        yearText = editing.year.map(String.init) ?? ""
        hullId = editing.hullId ?? ""
        notes = editing.notes ?? ""
    }

    private func chipBinding(_ chip: EngineChip) -> Binding<Bool> {
        Binding(
            get: { engines.contains { $0.chip == chip } },
            set: { on in
                if on {
                    engines.append(OnboardingViewModel.EngineEntry(chip: chip, name: chip.defaultName))
                } else {
                    engines.removeAll { $0.chip == chip }
                }
            }
        )
    }

    private func save() async {
        // Edit mode without a loaded row means the fetch hasn't landed —
        // never let that silently become a NEW vessel.
        if editingID != nil, editing == nil {
            notice = UserCopy.historyLoadFailed
            return
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            notice = UserCopy.boatEditorNameNeeded
            return
        }
        let year = Int(yearText.trimmingCharacters(in: .whitespaces))
        if !yearText.trimmingCharacters(in: .whitespaces).isEmpty, year == nil {
            notice = UserCopy.boatEditorYearNeeded
            return
        }
        working = true
        defer { working = false }
        let vesselRepo = container.vessels
        let systemRepo = container.systems
        let makeText = make.trimmingCharacters(in: .whitespaces).isEmpty ? nil : make
        let modelText = model.trimmingCharacters(in: .whitespaces).isEmpty ? nil : model
        let hullText = hullId.trimmingCharacters(in: .whitespaces).isEmpty ? nil : hullId
        let notesText = notes.trimmingCharacters(in: .whitespaces).isEmpty ? nil : notes
        do {
            if let editing {
                var updated = editing
                updated.name = trimmed
                updated.make = makeText
                updated.model = modelText
                updated.year = year
                updated.hullId = hullText
                updated.notes = notesText
                _ = try await vesselRepo.update(updated)
                container.shell.notice = UserCopy.boatEditorSaved
            } else {
                let vessel = try await vesselRepo.insert(Vessel(
                    name: trimmed, make: makeText, model: modelText,
                    year: year, hullId: hullText, notes: notesText
                ))
                var sort = 0
                for chip in EngineChip.allCases {
                    guard let entry = engines.first(where: { $0.chip == chip }) else { continue }
                    let label = entry.name.trimmingCharacters(in: .whitespaces)
                    _ = try await systemRepo.insert(SystemNode(
                        vesselId: vessel.id, kind: chip.systemKind,
                        name: label.isEmpty ? chip.defaultName : label, sort: sort
                    ))
                    sort += 1
                }
                // A boat added while none is in use becomes the working
                // boat — the same promise the tour makes.
                if try await container.settings.currentVesselId() == nil {
                    try await container.settings.setCurrentVesselId(vessel.id)
                }
                container.shell.notice = UserCopy.boatEditorCreated(vessel.name)
            }
            await container.refreshBoatMenu()
            dismiss()
        } catch {
            notice = UserCopy.errorCopy(for: error)
        }
    }
}
