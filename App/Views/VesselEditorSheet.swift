import KeelogDomain
import KeelogPersistence
import KeelogPipelines
import SwiftUI

/// WI-014 (FR-1) + docs/02 §18: one editor for both "Add a boat" and
/// "Edit boat". Systems are owner-owned: the quick chips are seeds only —
/// any count of engines/gensets and any other system can be added, renamed,
/// recategorized or (when nothing references it) removed, in both modes.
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
    @State private var drafts: [SystemDraft] = []
    @State private var notice: String?
    @State private var working = false
    @State private var loadedSystems = false

    /// One row in the systems list. `id == nil` means "new, save will create
    /// it"; `refCount` (loaded rows only) decides whether removal is offered.
    private struct SystemDraft: Identifiable {
        let draftID = UUID()
        var id: UUID?
        var kind: SystemNode.SystemKind
        var name: String
        var refCount: Int = 0
    }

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
            systemsSection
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
        .frame(width: 520)
        .onAppear(perform: fill)
        .task {
            if editing == nil, let editingID {
                editing = (try? await container.vessels.fetch(id: editingID)) ?? nil
                if editing != nil { fill(); await loadSystems() }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vessel-editor-sheet")
    }

    // MARK: - Systems (owner-owned, §18)

    @ViewBuilder
    private var systemsSection: some View {
        Text(UserCopy.boatEditorEnginesPrompt)
            .font(.callout.weight(.medium))
        if editingID == nil {
            HStack {
                ForEach(EngineChip.allCases, id: \.self) { chip in
                    Toggle(chip.defaultName, isOn: chipBinding(chip))
                        .toggleStyle(.button)
                        .accessibilityIdentifier("vessel-editor-chip-\(chip.rawValue)")
                }
            }
        }
        if drafts.isEmpty {
            Text(UserCopy.boatEditorSystemsEmpty)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
            ForEach($drafts) { $draft in
                let index = drafts.firstIndex(where: { $0.draftID == draft.draftID }) ?? 0
                GridRow {
                    Picker(UserCopy.boatEditorKindLabel(draft.kind), selection: $draft.kind) {
                        ForEach(SystemNode.SystemKind.allCases, id: \.self) { kind in
                            Text(UserCopy.boatEditorKindLabel(kind)).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 130)
                    .accessibilityIdentifier("vessel-editor-system-kind-\(index)")
                    TextField(
                        UserCopy.boatEditorKindLabel(draft.kind),
                        text: $draft.name
                    )
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("vessel-editor-system-name-\(index)")
                    if draft.id != nil {
                        Button {
                            drafts.removeAll { $0.draftID == draft.draftID }
                        } label: {
                            Image(systemName: draft.refCount > 0 ? "lock" : "trash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(draft.refCount > 0)
                        .help(draft.refCount > 0 ? "\(draft.name) \(UserCopy.boatEditorSystemStillUsed)" : "")
                        .accessibilityIdentifier("vessel-editor-system-remove-\(index)")
                    } else {
                        Color.clear.frame(width: 20, height: 1)
                    }
                }
            }
        }
        Button(UserCopy.boatEditorAddSystem) {
            drafts.append(SystemDraft(kind: .other, name: ""))
        }
        .accessibilityIdentifier("vessel-editor-add-system")
    }

    private func chipBinding(_ chip: EngineChip) -> Binding<Bool> {
        Binding(
            get: { drafts.contains { $0.id == nil && $0.kind == chip.systemKind
                && $0.name == chip.defaultName } },
            set: { on in
                if on {
                    drafts.append(SystemDraft(kind: chip.systemKind, name: chip.defaultName))
                } else {
                    drafts.removeAll { $0.id == nil && $0.kind == chip.systemKind
                        && $0.name == chip.defaultName }
                }
            }
        )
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

    private func loadSystems() async {
        guard let editing, !loadedSystems else { return }
        loadedSystems = true
        do {
            let nodes = try await container.systems.list(vesselID: editing.id)
            var loaded: [SystemDraft] = []
            for node in nodes {
                let refs = try await container.systems.referencingCount(id: node.id)
                loaded.append(SystemDraft(id: node.id, kind: node.kind, name: node.name, refCount: refs))
            }
            drafts = loaded
        } catch {
            drafts = []
        }
    }

    // MARK: - Save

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
        let systemNames = drafts.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
        if editingID != nil, systemNames.contains(where: \.isEmpty) {
            notice = UserCopy.boatEditorSystemNameNeeded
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
                try await saveSystems(into: editing.id)
                container.shell.notice = UserCopy.boatEditorSaved
            } else {
                let vessel = try await vesselRepo.insert(Vessel(
                    name: trimmed, make: makeText, model: modelText,
                    year: year, hullId: hullText, notes: notesText
                ))
                var sort = 0
                for draft in drafts {
                    let label = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !label.isEmpty else { continue }
                    _ = try await systemRepo.insert(SystemNode(
                        vesselId: vessel.id, kind: draft.kind, name: label, sort: sort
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

    /// Insert new rows, update the kept ones (name/kind/list-order), and
    /// remove only the rows the owner deleted AND that nothing references.
    private func saveSystems(into vesselID: UUID) async throws {
        let edits = drafts.map {
            SystemDraftEdit(id: $0.id, kind: $0.kind, name: $0.name)
        }
        let leftBehind = try await Self.syncSystems(edits, into: vesselID, repo: container.systems)
        if !leftBehind.isEmpty {
            notice = "\(leftBehind.joined(separator: ", ")) \(UserCopy.boatEditorSystemStillUsed)"
        }
    }

    /// One row of the systems list at save time (`id == nil` ⇒ new).
    struct SystemDraftEdit: Equatable {
        var id: UUID?
        var kind: SystemNode.SystemKind
        var name: String
    }

    /// The §18 promise as a pure function (host-tested): new rows appear,
    /// kept rows keep their identity with the owner's new name/kind/order,
    /// deleted rows vanish only when nothing references them — and those
    /// names come back so the owner is told, never silently dropped.
    static func syncSystems(
        _ edits: [SystemDraftEdit], into vesselID: UUID, repo: SystemRepo
    ) async throws -> [String] {
        var sort = 0
        // Rows created during this sync: they have no editor-side id to
        // match against, and the removal sweep below must never mistake a
        // brand-new row for a deleted one.
        var createdIDs: Set<UUID> = []
        for edit in edits {
            let label = edit.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let id = edit.id, var node = try await repo.fetch(id: id) {
                node.name = label
                node.kind = edit.kind
                node.sort = sort
                _ = try await repo.update(node)
            } else {
                let fresh = try await repo.insert(SystemNode(
                    vesselId: vesselID, kind: edit.kind, name: label, sort: sort
                ))
                createdIDs.insert(fresh.id)
            }
            sort += 1
        }
        let existing = try await repo.list(vesselID: vesselID)
        var leftBehind: [String] = []
        for gone in existing
        where !edits.contains(where: { $0.id == gone.id }) && !createdIDs.contains(gone.id) {
            if try await repo.referencingCount(id: gone.id) == 0 {
                _ = try await repo.delete(id: gone.id)
            } else {
                leftBehind.append(gone.name)
            }
        }
        return leftBehind
    }
}
