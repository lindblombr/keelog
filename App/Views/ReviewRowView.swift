import KeelogDomain
import KeelogPipelines
import SwiftUI

/// One draft line with its provenance and inline corrections (design §6:
/// "the review sheet is the trust surface" — every field editable, every
/// field attributed to the page it came from).
struct ReviewRowView: View {
    let model: InvoiceReviewModel
    let row: WorkItem
    var onAddCategory: () -> Void

    @State private var description: String = ""
    @State private var amountText: String = ""
    @State private var qtyText: String = ""
    @State private var partText: String = ""

    private var editable: Bool { row.state == .needsReview }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if editable {
                    Toggle(isOn: selectionBinding) {
                        Text(row.description).fontWeight(.medium)
                    }
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("review-row-select-\(row.id.uuidString)")
                } else {
                    Text(row.description)
                        .strikethrough(row.state == .rejected)
                        .fontWeight(.medium)
                }
                Spacer()
                amountField
                    .frame(width: 90)
            }
            HStack(spacing: 10) {
                if editable {
                    TextField("Description", text: $description)
                        .onSubmit { commitTextEdits() }
                        .accessibilityIdentifier("review-row-desc-\(row.id.uuidString)")
                    qtyField.frame(width: 55)
                    TextField("Part #", text: $partText)
                        .frame(width: 90)
                        .onSubmit { commitTextEdits() }
                }
                systemPicker
                taskPicker
                taskAddButton
                if editable {
                    Button(row.isMaintenance ? "Not work" : "Count as work") {
                        Task { await model.setRow(row, isMaintenance: !row.isMaintenance) }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .accessibilityLabel(UserCopy.reviewRowMaintenanceVoiceOver(counted: row.isMaintenance))
                    .accessibilityIdentifier("review-row-maintenance-\(row.id.uuidString)")
                }
            }
            .textFieldStyle(.roundedBorder)
            ForEach(model.reasons(for: row), id: \.self) { reason in
                Label(reason, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Text(model.provenanceText(for: row))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .help(row.provenance?.quote ?? "")
        }
        .padding(8)
        .background(rowColor, in: RoundedRectangle(cornerRadius: 8))
        .onAppear(perform: syncFromRow)
        .onChange(of: row) { _, _ in syncFromRow() }
        .accessibilityIdentifier("review-row-\(row.id.uuidString)")
    }

    // MARK: - Bindings

    private var selectionBinding: Binding<Bool> {
        Binding(
            get: { model.selection.contains(row.id) },
            set: { on in
                if on { model.selection.insert(row.id) } else { model.selection.remove(row.id) }
            }
        )
    }

    private var amountField: some View {
        TextField("Amount", text: $amountText)
            .multilineTextAlignment(.trailing)
            .onSubmit { commitAmount() }
            .disabled(!editable)
            .accessibilityIdentifier("review-row-amount-\(row.id.uuidString)")
    }

    private var qtyField: some View {
        TextField("Qty", text: $qtyText)
            .multilineTextAlignment(.trailing)
            .onSubmit { commitTextEdits() }
            .disabled(!editable)
    }

    private var systemPicker: some View {
        // SchemaV8 multi-select: tick every system the line covered —
        // the first ticked stays the main one (display + meter + JSON).
        SystemChecklistMenu(
            systems: model.boatSystems,
            orderedSelection: Binding(
                get: { row.associatedSystemIds },
                set: { newValue in Task { await model.setRow(row, systemIDs: newValue) } }
            ),
            emptyLabel: "Which systems?",
            accessibilityIdentifier: "review-row-system-\(row.id.uuidString)"
        )
    }

    private var taskPicker: some View {
        Picker("Category", selection: Binding<String?>(
            get: { row.taskCode },
            set: { newValue in Task { await model.updateRow(row, taskCode: newValue) } }
        )) {
            Text("No category").tag(String?.none)
            ForEach(model.knownCodes, id: \.code) { code in
                Text(code.label).tag(Optional(code.code))
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
        .accessibilityIdentifier("review-row-task-\(row.id.uuidString)")
    }

    @ViewBuilder
    private var taskAddButton: some View {
        if editable {
            Button("Add category…", action: onAddCategory)
                .buttonStyle(.borderless)
                .font(.caption)
                .accessibilityIdentifier("review-row-addcategory-\(row.id.uuidString)")
        }
    }

    private var rowColor: Color {
        switch row.state {
        case .needsReview: model.reasons(for: row).isEmpty ? .green.opacity(0.06) : .yellow.opacity(0.08)
        case .excludedBookkeeping, .pendingEstimate: .gray.opacity(0.07)
        case .confirmed: .green.opacity(0.12)
        case .rejected: .red.opacity(0.05)
        case .draft: .clear
        }
    }

    // MARK: - Edits

    private func syncFromRow() {
        description = row.description
        amountText = row.lineCost.map { String(format: "%.2f", $0) } ?? ""
        qtyText = row.qty.map { $0 == $0.rounded() ? String(Int($0)) : String(format: "%g", $0) } ?? ""
        partText = row.partNumber ?? ""
    }

    private func commitTextEdits() {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { syncFromRow(); return }
        let newQty = Double(qtyText.trimmingCharacters(in: .whitespaces))
        let newPart = partText.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            await model.updateRow(
                row,
                description: trimmed,
                qty: newQty,
                partNumber: newPart.isEmpty ? nil : newPart
            )
        }
    }

    private func commitAmount() {
        let cleaned = amountText
            .replacingOccurrences(of: "$", with: "")
            .replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty {
            Task { await model.updateRow(row, cost: nil) }
        } else if let value = Double(cleaned) {
            Task { await model.updateRow(row, cost: value) }
        } else {
            syncFromRow()
        }
    }
}

/// "Add category" sheet — the ONLY way a new task code enters the
/// taxonomy (L10: user acceptance, never silent insertion).
struct AddCategorySheet: View {
    let model: InvoiceReviewModel
    let row: WorkItem

    @Environment(\.dismiss) private var dismiss
    @State private var label: String = ""
    @State private var code: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a category")
                .font(.headline)
            Text("For “\(row.description)”")
                .font(.callout)
                .foregroundStyle(.secondary)
            Form {
                TextField("Name", text: $label, prompt: Text("e.g. Transducer service"))
                    .accessibilityIdentifier("add-category-label")
                TextField("Short code", text: $code, prompt: Text("transducer_service"))
                    .accessibilityIdentifier("add-category-code")
                Text("Shown as “\(label.isEmpty ? "…" : label)” in your lists.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add category") {
                    let chosenCode = code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? label
                        : code
                    Task {
                        await model.addCategory(code: chosenCode, label: label, assignTo: row)
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityIdentifier("add-category-save")
            }
        }
        .padding(16)
        .frame(width: 360)
        .onAppear {
            if let proposal = model.proposedCodes.first(where: { $0.lineDescription == row.description }) {
                label = proposal.label
                code = proposal.taskCode
            }
        }
        .accessibilityIdentifier("add-category-sheet")
    }
}
