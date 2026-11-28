import KeelogDomain
import SwiftUI

/// Row context-menu "Edit…": fix what Keelog got wrong about one part.
/// Part number, description (what the part is), the plain-language shelf
/// label (category) and the system are editable; the source link and the
/// provenance note stay exactly as they were — this sheet changes the
/// parts list entry only, never logged work. Saves through
/// `PartsViewModel.savePartEdit` → `PartsRepo.update`; the row keeps its
/// id, so the table's selection survives the save.
struct PartEditSheet: View {
    @Bindable var vm: PartsViewModel
    let part: PartRef

    @Environment(\.dismiss) private var dismiss
    @State private var partNumber: String
    @State private var descriptionText: String
    @State private var category: String
    @State private var systemID: UUID?
    @State private var saving = false

    init(vm: PartsViewModel, part: PartRef) {
        self.vm = vm
        self.part = part
        _partNumber = State(initialValue: part.partNumber ?? "")
        _descriptionText = State(initialValue: part.name ?? "")
        _category = State(initialValue: part.category ?? "")
        _systemID = State(initialValue: part.systemId)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(PartEditSheet.Copy.title)
                    .font(.title3.weight(.semibold))
                Text(PartEditSheet.Copy.subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)

            Form {
                TextField(PartEditSheet.Copy.numberField, text: $partNumber,
                          prompt: Text(PartEditSheet.Copy.numberPrompt))
                    .accessibilityIdentifier("part-edit-number")

                TextField(PartEditSheet.Copy.descriptionField, text: $descriptionText,
                          prompt: Text(PartEditSheet.Copy.descriptionPrompt))
                    .accessibilityIdentifier("part-edit-description")

                TextField(PartEditSheet.Copy.categoryField, text: $category,
                          prompt: Text(PartEditSheet.Copy.categoryPrompt))
                    .accessibilityIdentifier("part-edit-category")

                Picker(PartEditSheet.Copy.systemField, selection: $systemID) {
                    Text(PartEditSheet.Copy.noSystem).tag(UUID?.none)
                    ForEach(vm.boatSystems) { system in
                        Text(system.name).tag(Optional(system.id))
                    }
                }
                .accessibilityIdentifier("part-edit-system")
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            HStack {
                Button(PartEditSheet.Copy.cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("part-edit-cancel")
                Spacer()
                Button(PartEditSheet.Copy.save) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving)
                    .accessibilityIdentifier("part-edit-save")
            }
            .padding(16)
        }
        .frame(width: 460, height: 340)
        .accessibilityIdentifier("part-edit-sheet")
    }

    /// Blank fields store as nothing (the table then shows "—"); the row's
    /// vessel, source link and provenance note ride along untouched.
    private func save() {
        saving = true
        var edited = part
        edited.partNumber = Self.blankToNil(partNumber)
        edited.name = Self.blankToNil(descriptionText)
        edited.category = Self.blankToNil(category)
        edited.systemId = systemID
        let snapshot = edited
        Task {
            _ = await vm.savePartEdit(snapshot)
            dismiss()
        }
    }

    private static func blankToNil(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// Part edit sheet copy
extension PartEditSheet {
    /// Every user-facing word in this sheet lives here (design §3: plain
    /// boat-owner language, nothing else).
    enum Copy {
        static let title = "Edit part"
        static let subtitle =
            "Fix anything Keelog read wrong. This changes only the parts list — your logged work and history stay as they are."
        static let numberField = "Part number"
        static let numberPrompt = "e.g. 18-6094"
        static let descriptionField = "Description"
        static let descriptionPrompt = "What the part is, in your words"
        static let categoryField = "Category"
        static let categoryPrompt = "e.g. Engine, Hull, Electronics, Batteries"
        static let systemField = "System"
        static let noSystem = "No system"
        static let cancel = "Cancel"
        static let save = "Save"
    }
}
