import KeelogDomain
import SwiftUI

/// "+ Add work done" (FR-4's trust feature): log a job you did yourself,
/// no invoice required. System, date (defaults to today) and description
/// are required; part number, qty, costs, category and an inline hour
/// reading are all optional. Creates `source = manual, state = confirmed`
/// — the row appears in History immediately with its hours-at-service
/// resolved (FR-5: the reading rides along, confirmed because *you* typed
/// it).
struct AddWorkSheet: View {
    let container: AppContainer
    /// Usability wave: the Status board's "Log this work →" hands over
    /// the job's title + system so the sheet opens half-filled; every
    /// field stays editable and Save behavior is unchanged.
    var prefill: Prefill? = nil

    struct Prefill {
        let description: String?
        let systemID: UUID?
    }

    init(container: AppContainer, prefill: Prefill? = nil) {
        self.container = container
        self.prefill = prefill
        var seeded = ManualWorkDraft()
        seeded.systemID = prefill?.systemID
        seeded.description = prefill?.description ?? ""
        _draft = State(initialValue: seeded)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var draft = ManualWorkDraft()
    @State private var showCategoryFields = false
    @State private var categoryLabel = ""
    @State private var categoryCode = ""
    @State private var saving = false

    private var vm: HistoryViewModel { container.historyVM }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Add work done")
                    .font(.title3.weight(.semibold))
                Text("Work you did yourself — no invoice needed. It goes straight into your history as a trusted entry.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)

            Form {
                SystemChecklistMenu(
                    systems: vm.boatSystems,
                    orderedSelection: $draft.associatedOrder,
                    emptyLabel: "Pick which systems…",
                    accessibilityIdentifier: "history-add-system"
                )
                Text("Tick every system the job covered — the first one you tick is the main one (its label and meter lead the record).")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                DatePicker("Date done", selection: $draft.performedOn, displayedComponents: .date)
                    .accessibilityIdentifier("history-add-date")

                TextField("What did you do?", text: $draft.description,
                          prompt: Text("Required — e.g. Replaced the port raw-water impeller"))
                    .accessibilityIdentifier("history-add-description")

                Picker("Category", selection: $draft.taskCode) {
                    Text("No category").tag(String?.none)
                    ForEach(vm.knownCodes, id: \.code) { code in
                        Text(code.label).tag(Optional(code.code))
                    }
                }
                .accessibilityIdentifier("history-add-task")

                if showCategoryFields { categoryFields }

                Button(showCategoryFields ? "Hide new-category fields" : "Add category…") {
                    showCategoryFields.toggle()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .accessibilityIdentifier("history-add-category-toggle")

                Section("Part and costs (optional)") {
                    TextField("Part number", text: $draft.partNumber)
                        .accessibilityIdentifier("history-add-part")
                    HStack {
                        TextField("Qty", text: $draft.qtyText)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("history-add-qty")
                        TextField("Cost each", text: $draft.unitCostText)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("history-add-unitcost")
                        TextField("Total cost", text: $draft.lineCostText)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("history-add-linecost")
                    }
                    Text("Fill in “Total cost” and it sticks; leave it blank with qty × cost each and Keelog multiplies it out.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Hour meter (optional)") {
                    TextField("New meter reading", text: $draft.hoursText)
                        .multilineTextAlignment(.leading)
                        .disabled(draft.systemID == nil)
                        .accessibilityIdentifier("history-add-hours")
                    Text(draft.systemID == nil
                         ? "Pick a system first — the reading belongs to that engine."
                         : "Reading as of the date above. It lands on the main system's hour log (the first one you ticked) and the row picks it up right away.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            HStack {
                Button("Cancel") { dismiss() }
                    .accessibilityIdentifier("history-add-cancel")
                Spacer()
                Button("Add to history") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.isValid || saving)
                    .accessibilityIdentifier("history-add-save")
            }
            .padding(16)
        }
        .frame(width: 460, height: 620)
        .accessibilityIdentifier("add-work-sheet")
    }

    private var categoryFields: some View {
        HStack {
            TextField("Category name", text: $categoryLabel, prompt: Text("e.g. Transducer service"))
                .accessibilityIdentifier("history-add-category-label")
            TextField("Short code", text: $categoryCode, prompt: Text("transducer_service"))
                .frame(width: 150)
                .accessibilityIdentifier("history-add-category-code")
            Button("Add") { addCategory() }
                .disabled(categoryLabel.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityIdentifier("history-add-category-save")
        }
    }

    private func addCategory() {
        let label = categoryLabel, code = categoryCode
        Task {
            if let stored = await vm.addCategory(label: label, code: code) {
                draft.taskCode = stored
                categoryLabel = ""
                categoryCode = ""
                showCategoryFields = false
            }
        }
    }

    private func save() {
        saving = true
        let snapshot = draft
        Task {
            let ok = await vm.addWork(snapshot)
            saving = false
            if ok { dismiss() }
        }
    }
}
