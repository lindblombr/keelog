import KeelogDomain
import SwiftUI

/// The FR-4 history pane: per-vessel logged work with header stats,
/// sort-by-tapping-a-column, filters (system multi, 90d/1y/all, task
/// group, text search), a group-by toggle, the "+ Add work done" entry
/// point, the muted "Not counted as maintenance" section, and an undo
/// banner for deletes. Row tap opens the detail sheet.
struct HistoryView: View {
    @Environment(AppContainer.self) private var container

    /// Stable sheet identity that survives view-model reloads (the sheet
    /// always reads the row's freshest form by id).
    struct DetailSelection: Identifiable, Hashable {
        let id: UUID
    }

    @State private var detail: DetailSelection?
    @State private var showAddSheet = false

    private var vm: HistoryViewModel { container.historyVM }

    var body: some View {
        VStack(spacing: 0) {
            controlsBar
            Divider()
            statsBar
            content
            Divider()
            notCountedSection
        }
        .navigationTitle("History")
        .task { await vm.load() }
        .overlay(alignment: .top) { undoBanner }
        .sheet(item: $detail) { selection in
            WorkItemDetailSheet(
                container: container,
                rowID: selection.id,
                onDismissed: { detail = nil }
            )
        }
        .sheet(isPresented: $showAddSheet) {
            AddWorkSheet(container: container)
        }
        .accessibilityIdentifier("history-view")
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
                    .accessibilityIdentifier("history-vessel-picker")
                }
                systemFilterMenu
                Picker("Range", selection: $model.datePreset) {
                    ForEach(HistoryDatePreset.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("history-date-preset")

                Picker("Group", selection: $model.groupMode) {
                    ForEach(HistoryGroupMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("history-group-mode")

                Spacer()

                Button {
                    showAddSheet = true
                } label: {
                    Label("Add work done", systemImage: "plus.circle.fill")
                }
                .disabled(vm.selectedVesselID == nil)
                .accessibilityIdentifier("history-add-work")
            }
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search description or part number", text: $model.searchText)
                        .textFieldStyle(.plain)
                        .frame(minWidth: 140)
                }
                .padding(6)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityIdentifier("history-search-field")

                taskGroupMenu

                if vm.filtersActive {
                    Button("Clear filters") { vm.clearFilters() }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("history-clear-filters")
                }
                Spacer()
                if vm.filtersActive {
                    Text("Showing \(vm.filteredHistoryRows.count) of \(vm.historyRows.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("history-filter-count")
                }
            }
            if let note = vm.actionNote {
                HStack {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .accessibilityIdentifier("history-action-note")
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
                .accessibilityIdentifier("history-filter-system-\(system.id.uuidString)")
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
        .accessibilityIdentifier("history-filter-systems")
    }

    private var taskGroupMenu: some View {
        Menu {
            Button("All categories") { vm.taskGroupFilter = nil }
            ForEach(vm.availableTaskGroups, id: \.self) { group in
                Button(group) { vm.taskGroupFilter = group }
            }
        } label: {
            Label(
                vm.taskGroupFilter ?? "All categories",
                systemImage: "line.3.horizontal.decrease.circle"
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(vm.availableTaskGroups.isEmpty)
        .accessibilityIdentifier("history-filter-taskgroup")
    }

    // MARK: - Header stats (per L6: spend excludes bookkeeping/non-maintenance)

    private var statsBar: some View {
        HStack(spacing: 14) {
            Text("\(vm.historyRows.count) job\(vm.historyRows.count == 1 ? "" : "s") logged")
            Text("·")
                .foregroundStyle(.secondary)
            Text("\(UserCopy.historyMoney(vm.totalSpend)) in maintenance")
            Text("Excludes bookkeeping & estimates")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if vm.isLoading { ProgressView().controlSize(.small) }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .accessibilityIdentifier("history-header-stats")
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if !vm.hasVessels {
            HistoryEmptyState(
                symbol: "sailboat",
                title: "No boats yet",
                note: "Drop an invoice anywhere in Keelog and it will start your first boat — or pick a default boat in Settings.",
                identifier: "history-empty-no-vessel"
            )
        } else if vm.historyRows.isEmpty {
            HistoryEmptyState(
                symbol: "clock.arrow.circlepath",
                title: "Nothing logged yet",
                note: "Accepted invoice lines show up here automatically. Did work yourself? “Add work done” logs it in seconds — no invoice needed.",
                identifier: "history-empty-no-rows"
            )
        } else if vm.filteredHistoryRows.isEmpty {
            HistoryEmptyState(
                symbol: "magnifyingglass",
                title: "Nothing matches",
                note: "No work matches these filters. Try clearing the search or widening the date range.",
                identifier: "history-empty-no-match"
            )
        } else {
            table
        }
    }

    private var table: some View {
        VStack(spacing: 0) {
            HistoryTableHeader(vm: vm)
            List {
                ForEach(vm.displayGroups) { group in
                    if !group.title.isEmpty {
                        Section(group.title) {
                            ForEach(group.rows) { row in
                                HistoryDataRow(row: row)
                                    .contentShape(Rectangle())
                                    .onTapGesture { detail = DetailSelection(id: row.id) }
                                    .accessibilityIdentifier("history-row-\(row.id.uuidString)")
                            }
                        }
                    } else {
                        ForEach(group.rows) { row in
                            HistoryDataRow(row: row)
                                .contentShape(Rectangle())
                                .onTapGesture { detail = DetailSelection(id: row.id) }
                                .accessibilityIdentifier("history-row-\(row.id.uuidString)")
                        }
                    }
                }
            }
            .accessibilityIdentifier("history-list")
        }
    }

    // MARK: - "Not counted as maintenance" (L6: retained, visible, muted)

    @ViewBuilder
    private var notCountedSection: some View {
        if !vm.notCountedRows.isEmpty {
            @Bindable var model = vm
            VStack(alignment: .leading, spacing: 4) {
                DisclosureGroup(isExpanded: $model.notCountedExpanded) {
                    ForEach(vm.filteredNotCountedRows) { row in
                        HistoryNotCountedRow(row: row)
                            .contentShape(Rectangle())
                            .onTapGesture { detail = DetailSelection(id: row.id) }
                            .accessibilityIdentifier("history-notcounted-row-\(row.id.uuidString)")
                    }
                } label: {
                    Text("Not counted as maintenance (\(vm.notCountedRows.count))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .background(.background.secondary)
            .accessibilityIdentifier("history-notcounted")
        }
    }

    // MARK: - Undo banner

    @ViewBuilder
    private var undoBanner: some View {
        if vm.canUndo, let deleted = vm.lastDeleted {
            HStack(spacing: 8) {
                Text(UserCopy.workDeleted(deleted.description))
                Button("Undo") { Task { await vm.undoDelete() } }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("history-undo-delete")
                Button("OK") { vm.actionNote = nil; vm.clearUndo() }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("history-undo-dismiss")
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
            .padding(8)
            .accessibilityIdentifier("history-undo-banner")
        }
    }
}

struct HistoryEmptyState: View {
    let symbol: String
    let title: String
    let note: String
    let identifier: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title3.weight(.medium))
            Text(note)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier(identifier)
    }
}
