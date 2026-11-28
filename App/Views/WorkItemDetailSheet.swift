import AppKit
import KeelogDomain
import SwiftUI

/// Detail sheet for one history row (WI-011): every field editable —
/// edits are first-class truth, they move `updated_at` and keep the
/// provenance the document left behind (FR-4). Also: source-document
/// click-through, the "Show what Keelog read" panel (L11), the bookkeeping
/// reclassification, and delete with undo (the banner lives in HistoryView).
struct WorkItemDetailSheet: View {
    let container: AppContainer
    let rowID: UUID
    let onDismissed: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var edit: WorkItemEdit?
    @State private var readout: WhatKeelogRead?
    @State private var showWhatRead = false
    @State private var showCategoryFields = false
    @State private var categoryLabel = ""
    @State private var categoryCode = ""
    @State private var openProblem: String?
    @State private var busy = false

    private var vm: HistoryViewModel { container.historyVM }
    private var row: HistoryRow? { vm.allRows.first { $0.id == rowID } }

    var body: some View {
        Group {
            if let row, edit != nil {
                form(row)
            } else {
                VStack(spacing: 12) {
                    Text("That row isn’t in the history anymore.")
                        .font(.callout)
                    Button("Close") { onDismissed() }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(40)
                .frame(width: 360)
                .accessibilityIdentifier("detail-missing")
            }
        }
        .accessibilityIdentifier("detail-sheet")
        .task(id: rowID) { await prepare() }
    }

    /// Edits start from the row's freshest stored form, never a stale copy.
    private func prepare() async {
        guard let row else { return }
        guard edit == nil else { return }
        let item = row.item
        edit = WorkItemEdit(
            systemID: item.systemId,
            additionalSystemIDs: item.additionalSystemIds,
            performedOn: HistoryViewModel.localDay(item.performedOn),
            description: item.description,
            partNumber: item.partNumber ?? "",
            qtyText: item.qty.map { $0 == $0.rounded() ? String(Int($0)) : String(format: "%g", $0) } ?? "",
            unitCostText: item.unitCost.map { String(format: "%.2f", $0) } ?? "",
            lineCostText: item.lineCost.map { String(format: "%.2f", $0) } ?? "",
            taskCode: item.taskCode
        )
        readout = await vm.whatKeelogRead(for: row)
    }

    @ViewBuilder
    private func form(_ row: HistoryRow) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            let draft = Binding(
                get: { edit ?? WorkItemEdit(
                    systemID: nil, performedOn: row.item.performedOn, description: "",
                    partNumber: "", qtyText: "", unitCostText: "", lineCostText: "", taskCode: nil
                ) },
                set: { edit = $0 }
            )
            VStack(alignment: .leading, spacing: 4) {
                Text("Work detail")
                    .font(.title3.weight(.semibold))
                HStack(spacing: 8) {
                    SourceBadge(source: row.item.source)
                    Text(UserCopy.stateLabel(row.item.state))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(UserCopy.hoursAtServiceText(row.hoursAtService))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)

            Form {
                SystemChecklistMenu(
                    systems: vm.boatSystems,
                    orderedSelection: draft.associatedOrder,
                    emptyLabel: "No system",
                    accessibilityIdentifier: "detail-system"
                )
                Text("Tick every system the job covered — the first one you ticked is the main one. One line stays ONE line: its cost is never split between systems.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                DatePicker("Date done", selection: draft.performedOn, displayedComponents: .date)
                    .accessibilityIdentifier("detail-date")

                TextField("Description", text: draft.description)
                    .accessibilityIdentifier("detail-description")

                Picker("Category", selection: draft.taskCode) {
                    Text("No category").tag(String?.none)
                    ForEach(vm.knownCodes, id: \.code) { code in
                        Text(code.label).tag(Optional(code.code))
                    }
                }
                .accessibilityIdentifier("detail-task")

                if showCategoryFields { categoryFields }
                Button(showCategoryFields ? "Hide new-category fields" : "Add category…") {
                    showCategoryFields.toggle()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .accessibilityIdentifier("detail-add-category-toggle")

                Section("Part and costs") {
                    TextField("Part number", text: draft.partNumber)
                        .accessibilityIdentifier("detail-part")
                    HStack {
                        TextField("Qty", text: draft.qtyText)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("detail-qty")
                        TextField("Cost each", text: draft.unitCostText)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("detail-unitcost")
                        TextField("Total cost", text: draft.lineCostText)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("detail-linecost")
                    }
                }

                Section("Where this came from") {
                    if row.item.documentId != nil {
                        Button {
                            openDocument(row)
                        } label: {
                            Label("Open document", systemImage: "doc.viewfinder")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("detail-open-document")

                        Button(showWhatRead ? "Hide what Keelog read" : "Show what Keelog read") {
                            showWhatRead.toggle()
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("detail-what-read")

                        if showWhatRead, let readout {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(readout.headline)
                                    .font(.callout)
                                if let quote = readout.quote {
                                    Text("“\(quote)”")
                                        .font(.callout.italic())
                                        .foregroundStyle(.secondary)
                                        .accessibilityIdentifier("detail-what-read-quote")
                                }
                            }
                        }
                        if let openProblem {
                            Text(openProblem).font(.caption).foregroundStyle(.red)
                        }
                    } else if let readout {
                        Text(readout.headline).font(.callout)
                    }
                    metaLines(row.item)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            VStack(spacing: 6) {
                if row.item.state == .confirmed && row.item.isMaintenance {
                    HStack {
                        Button("Don’t count as maintenance…") { reclassify() }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .disabled(busy)
                            .accessibilityIdentifier("detail-bookkeeping")
                        Spacer()
                    }
                }
                HStack {
                    Button("Delete…", role: .destructive) { delete() }
                        .disabled(busy)
                        .accessibilityIdentifier("detail-delete")
                    Spacer()
                    Button("Cancel") { onDismissed() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("detail-cancel")
                    Button("Save changes") { save(of: row.item) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || !(edit?.isValid ?? false))
                        .accessibilityIdentifier("detail-save")
                }
            }
            .padding(16)
        }
        .frame(width: 480, height: 660)
    }

    private func metaLines(_ item: WorkItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Logged \(medium(item.createdAt))")
            if item.updatedAt != item.createdAt {
                Text("Last edited \(medium(item.updatedAt))")
            }
            Text("Editing any field here is the truth — what you type replaces what Keelog read, and the source note stays.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var categoryFields: some View {
        HStack {
            TextField("Category name", text: $categoryLabel, prompt: Text("e.g. Transducer service"))
                .accessibilityIdentifier("detail-add-category-label")
            TextField("Short code", text: $categoryCode, prompt: Text("transducer_service"))
                .frame(width: 150)
                .accessibilityIdentifier("detail-add-category-code")
            Button("Add") {
                let label = categoryLabel, code = categoryCode
                Task {
                    if let stored = await vm.addCategory(label: label, code: code) {
                        edit?.taskCode = stored
                        categoryLabel = ""
                        categoryCode = ""
                        showCategoryFields = false
                    }
                }
            }
            .disabled(categoryLabel.trimmingCharacters(in: .whitespaces).isEmpty)
            .accessibilityIdentifier("detail-add-category-save")
        }
    }

    // MARK: - Actions

    /// Card decision: stored-path open. The document copy lives inside
    /// our sandbox container (`DocumentStore.url(for:)` resolves it), so
    /// no security-scoped dance is required — `NSWorkspace` just opens it.
    private func openDocument(_ row: HistoryRow) {
        Task {
            guard let url = await vm.documentURL(for: row) else {
                openProblem = "The stored file for this document can’t be found."
                return
            }
            if !NSWorkspace.shared.open(url) {
                openProblem = "Nothing on this Mac is set to open that file."
            }
        }
    }

    private func save(of original: WorkItem) {
        guard let edit else { return }
        busy = true
        Task {
            let ok = await vm.saveEdit(of: original, edit)
            busy = false
            if ok { onDismissed() }
        }
    }

    private func reclassify() {
        guard let item = row?.item else { return }
        busy = true
        Task {
            if await vm.markAsBookkeeping(item) { onDismissed() }
            busy = false
        }
    }

    private func delete() {
        guard let item = row?.item else { return }
        busy = true
        Task {
            await vm.delete(item)   // HistoryView's undo banner takes it from here
            busy = false
            onDismissed()
        }
    }

    private func medium(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
