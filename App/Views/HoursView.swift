import KeelogDomain
import SwiftUI

/// The FR-5 hour-meter log: per-system table (reading, date, note,
/// source badge, confirmed checkmark), the amber strip of unconfirmed
/// extracted proposals with Confirm / Dismiss + per-document batch
/// confirm, "+ Add reading" with the plausibility gate, and edit/delete
/// on every logged row. Sort/search by system in the controls bar.
struct HoursView: View {
    @Environment(AppContainer.self) private var container

    /// Stable sheet identity surviving VM reloads (the sheet always
    /// reads the freshest row by id).
    struct RowSelection: Identifiable, Hashable {
        let id: UUID
    }

    @State private var editing: RowSelection?
    @State private var showAddSheet = false
    /// System handed over by the pending-add request (add sheet seed).
    @State private var presetSystemID: UUID?

    private var vm: HoursViewModel { container.hoursVM }

    var body: some View {
        VStack(spacing: 0) {
            controlsBar
            Divider()
            proposalsStrip
            content
        }
        .navigationTitle("Hours")
        .task {
            await vm.load()
            consumePendingAdd()
        }
        .onChange(of: vm.pendingAddSystemID) { _, requested in
            if requested != nil { consumePendingAdd() }
        }
        .sheet(isPresented: $showAddSheet, onDismiss: { presetSystemID = nil }) {
            AddHourSheet(container: container, editing: nil, presetSystemID: presetSystemID)
        }
        .sheet(item: $editing) { selection in
            AddHourSheet(container: container, editing: selection.id)
        }
        .accessibilityIdentifier("hours-view")
    }

    /// Consume the "Add meter reading…" hand-over from the Status board:
    /// filter the table to that system and open the add sheet with it
    /// chosen — the route the noHourData row points at.
    private func consumePendingAdd() {
        guard let id = vm.pendingAddSystemID else { return }
        vm.pendingAddSystemID = nil
        vm.systemFilter = [id]
        presetSystemID = id
        showAddSheet = true
    }

    // MARK: - Controls

    private var controlsBar: some View {
        @Bindable var model = vm
        return VStack(spacing: 6) {
            HStack(spacing: 10) {
                if vm.vesselsList.count > 1 {
                    Picker("Boat", selection: Binding(
                        get: { vm.selectedVesselID },
                        set: { vm.selectVessel($0); Task { await vm.reload() } }
                    )) {
                        ForEach(vm.vesselsList) { vessel in
                            Text(vessel.name).tag(Optional(vessel.id))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("hours-vessel-picker")
                }
                systemFilterMenu
                Picker("Sort by", selection: $model.sortColumn) {
                    ForEach(HourSortColumn.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("hours-sort-column")
                Button {
                    vm.sortAscending.toggle()
                } label: {
                    Image(systemName: vm.sortAscending ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.borderless)
                .help(vm.sortAscending ? "Oldest first" : "Newest first")
                .accessibilityIdentifier("hours-sort-direction")

                Spacer()

                Button {
                    showAddSheet = true
                } label: {
                    Label("Add reading", systemImage: "plus.circle.fill")
                }
                .disabled(vm.selectedVesselID == nil)
                .accessibilityIdentifier("hours-add-reading")
            }
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search system, reading or note", text: $model.searchText)
                        .textFieldStyle(.plain)
                        .frame(minWidth: 140)
                }
                .padding(6)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityIdentifier("hours-search-field")

                if vm.filtersActive {
                    Button("Clear") { vm.clearFilters() }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("hours-clear-filters")
                }
                Spacer()
                if let note = vm.actionNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("hours-action-note")
                }
            }
            if let error = vm.loadError {
                HStack {
                    Text(error).font(.caption).foregroundStyle(.red)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var systemFilterMenu: some View {
        Menu {
            ForEach(vm.boatSystems) { system in
                Button {
                    if vm.systemFilter.contains(system.id) {
                        vm.systemFilter.remove(system.id)
                    } else {
                        vm.systemFilter.insert(system.id)
                    }
                } label: {
                    Label(
                        system.name,
                        systemImage: vm.systemFilter.contains(system.id)
                            ? "checkmark.circle.fill" : "circle"
                    )
                }
                .accessibilityIdentifier("hours-filter-system-\(system.id.uuidString)")
            }
            if !vm.systemFilter.isEmpty {
                Divider()
                Button("All systems") { vm.systemFilter = [] }
            }
        } label: {
            let label = vm.systemFilter.isEmpty
                ? "All systems"
                : "\(vm.systemFilter.count) system\(vm.systemFilter.count == 1 ? "" : "s")"
            Label(label, systemImage: "line.3.horizontal.decrease.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(vm.boatSystems.isEmpty)
        .accessibilityIdentifier("hours-filter-systems")
    }

    // MARK: - Unconfirmed extracted proposals (Confirm / Dismiss)

    /// Amber because nothing here counts yet (FR-5 gate). Proposals stay
    /// inert until tapped: the resolver ignores them, the table hides
    /// them, and only Confirm moves them into the log.
    @ViewBuilder
    private var proposalsStrip: some View {
        if !vm.proposals.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange)
                    Text("Keelog read these meter values in your documents — nothing counts until you confirm.")
                        .font(.callout.weight(.medium))
                    Spacer()
                    if vm.proposalGroups.count > 1 {
                        Button("Confirm all \(vm.proposals.count) new readings") {
                            Task { await vm.confirmAllProposals() }
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("hours-confirm-all")
                    }
                }
                ForEach(vm.proposalGroups) { group in
                    if let source = group.sourceName {
                        Button(UserCopy.confirmReadingsLabel(count: group.entries.count, from: source)) {
                            Task { await vm.confirmGroup(group) }
                        }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("hours-confirm-group-\(group.id)")
                    }
                    ForEach(group.entries) { entry in
                        HourProposalRow(
                            entry: entry,
                            systemName: vm.systemName(for: entry.systemId) ?? "a system"
                        )
                    }
                }
            }
            .padding(12)
            .background(.orange.opacity(0.08))
            .overlay(Rectangle().frame(height: 1).foregroundStyle(.orange.opacity(0.4)), alignment: .top)
            .accessibilityIdentifier("hours-proposals")
        }
    }

    // MARK: - Table

    @ViewBuilder
    private var content: some View {
        if !vm.hasVessels {
            HistoryEmptyState(
                symbol: "sailboat",
                title: "No boats yet",
                note: "Drop an invoice anywhere in Keelog and it will start your first boat — engine hours begin there.",
                identifier: "hours-empty-no-vessel"
            )
        } else if vm.confirmedRows.isEmpty {
            HistoryEmptyState(
                symbol: "speedometer",
                title: "No meter readings yet",
                note: "Add a reading any time — pick the system, type what the meter shows, done. Readings Keelog finds in invoices appear above for your tap first.",
                identifier: "hours-empty-no-rows"
            )
        } else if vm.sections.isEmpty {
            HistoryEmptyState(
                symbol: "magnifyingglass",
                title: "Nothing matches",
                note: "No readings match that search or system filter. Try clearing it.",
                identifier: "hours-empty-no-match"
            )
        } else {
            table
        }
    }

    private var table: some View {
        VStack(spacing: 0) {
            HoursTableHeader()
            List {
                ForEach(vm.sections) { section in
                    Section(section.title) {
                        ForEach(section.rows) { row in
                            HourRowView(
                                row: row,
                                onEdit: { editing = RowSelection(id: row.id) },
                                onDelete: { Task { await vm.delete(row.entry) } }
                            )
                            .accessibilityIdentifier("hours-row-\(row.id.uuidString)")
                            .contextMenu {
                                Button("Edit") { editing = RowSelection(id: row.id) }
                                    .accessibilityIdentifier("hours-rowmenu-edit-\(row.id.uuidString)")
                                Button("Delete", role: .destructive) {
                                    Task { await vm.delete(row.entry) }
                                }
                                .accessibilityIdentifier("hours-rowmenu-delete-\(row.id.uuidString)")
                            }
                        }
                    }
                }
            }
            .accessibilityIdentifier("hours-list")
        }
    }
}

/// Column header for the hour table (the per-row actions carry the
/// edit/delete affordances, so this stays a label row).
private struct HoursTableHeader: View {
    var body: some View {
        HStack(spacing: 10) {
            Text("Reading").frame(width: 90, alignment: .trailing)
            Text("Date").frame(width: 110, alignment: .leading)
            Text("Note")
            Text("Source").frame(width: 130, alignment: .leading)
            Text("Confirmed").frame(width: 76, alignment: .center)
            Text("Actions").frame(width: 88, alignment: .trailing)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.bar)
        .accessibilityIdentifier("hours-table-header")
    }
}

/// One logged reading: reading, date, note, source badge, confirmed
/// checkmark, edit + delete.
private struct HourRowView: View {
    let row: HourRow
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text("\(HoursViewModel.hoursText(row.entry.hours)) h")
                .font(.body.monospacedDigit().weight(.medium))
                .frame(width: 90, alignment: .trailing)
            Text(UserCopy.meterReadingDateText(row.entry.recordedOn))
                .frame(width: 110, alignment: .leading)
            Text(row.entry.note ?? "—")
                .foregroundStyle(row.entry.note == nil ? .secondary : .primary)
                .lineLimit(1)
            Text(UserCopy.hourSourceBadge(row.entry.source))
                .font(.caption)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.quaternary.opacity(0.6), in: Capsule())
                .frame(width: 130, alignment: .leading)
            Image(systemName: row.entry.confirmed ? "checkmark.seal.fill" : "questionmark")
                .foregroundStyle(row.entry.confirmed ? .green : .orange)
                .frame(width: 76, alignment: .center)
                .accessibilityLabel(row.entry.confirmed ? "Confirmed" : "Not confirmed yet")
                .accessibilityIdentifier("hours-confirmed-\(row.id.uuidString)")
            HStack(spacing: 4) {
                Button(action: onEdit) { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.borderless)
                    .help("Edit this reading")
                    .accessibilityIdentifier("hours-edit-\(row.id.uuidString)")
                Button(action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("Delete this reading")
                    .accessibilityIdentifier("hours-delete-\(row.id.uuidString)")
            }
            .frame(width: 88, alignment: .trailing)
        }
        .padding(.vertical, 2)
    }
}

/// One unconfirmed extracted proposal: system, reading, date, the
/// provenance quote (WI-008 stores it as the row note), and the
/// Confirm / Dismiss pair — the only way this row ever becomes a fact.
private struct HourProposalRow: View {
    @Environment(AppContainer.self) private var container
    let entry: HourEntry
    let systemName: String

    var body: some View {
        HStack(spacing: 10) {
            Text("\(HoursViewModel.hoursText(entry.hours)) h")
                .font(.body.monospacedDigit().weight(.medium))
                .frame(width: 90, alignment: .trailing)
            Text(UserCopy.meterReadingDateText(entry.recordedOn))
                .frame(width: 110, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(systemName).font(.callout)
                if let quote = entry.note {
                    Text("“\(quote)”")
                        .font(.caption.italic())
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("hours-quote-\(entry.id.uuidString)")
                }
            }
            Spacer()
            Button("Confirm") {
                Task { await container.hoursVM.confirm(entry) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .accessibilityIdentifier("hours-confirm-\(entry.id.uuidString)")
            Button("Dismiss") {
                Task { await container.hoursVM.dismiss(entry) }
            }
            .controlSize(.small)
            .accessibilityIdentifier("hours-dismiss-\(entry.id.uuidString)")
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("hours-proposal-\(entry.id.uuidString)")
    }
}
