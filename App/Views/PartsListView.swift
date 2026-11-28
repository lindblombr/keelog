import AppKit
import KeelogDomain
import SwiftUI

/// The Parts pane: the selected boat's parts index with a search box
/// (part number or description), a row of category chips built from the
/// categories the data actually has, and a table of part number,
/// description, category, system, the day it was last replaced (from
/// confirmed work) and where each part came from. Rows select (⌘/⇧-click,
/// multi) and carry a context menu: Edit…, Delete with confirmation, and
/// "Search This Part Online…" through the default browser. The
/// filtering/sorting lives in `PartsViewModel`; this only renders.
///
/// The view-model is owned here rather than in `AppContainer`: the
/// container already exposes every repo the pane needs (`parts`,
/// `systems`, `vessels`, `settings`, `documents`), so no container edit
/// was required — the VM is built once from those handles on first load.
struct PartsListView: View {
    @Environment(AppContainer.self) private var container

    @State private var vm: PartsViewModel?

    var body: some View {
        Group {
            if let vm {
                PartsPane(vm: vm)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Parts")
        .task {
            if vm == nil {
                vm = PartsViewModel(
                    parts: container.parts,
                    systems: container.systems,
                    vessels: container.vessels,
                    settings: container.settings,
                    documents: container.documents,
                    workItems: container.workItems,
                    jobQueue: container.jobQueue,
                    research: container.partResearch
                )
            }
            await vm?.load()
        }
        .accessibilityIdentifier("parts-view")
    }
}

// Parts list copy
extension PartsListView {
    /// Every user-facing word in this pane lives here (design §3: plain
    /// boat-owner language, nothing else).
    enum Copy {
        static let searchPlaceholder = "Search part number or description"
        static let allCategories = "All"
        static let uncategorized = "Uncategorized"
        static let noValue = "—"
        static let addedByHand = "Added by hand"
        static let unknownSource = "Unknown"
        static let clearFilters = "Clear filters"
        static let loadFailed = "Keelog couldn’t load the parts list. Try again in a moment."

        static func showingCount(_ shown: Int, _ total: Int) -> String {
            "Showing \(shown) of \(total) part\(total == 1 ? "" : "s")"
        }

        // Row context menu + delete confirmation (plain boat-owner words).
        static let editAction = "Edit…"
        static let deleteAction = "Delete"
        static let cancelDelete = "Cancel"
        static let searchOnlineAction = "Search This Part Online…"
        // SchemaV6 wave: web offers + suggested descriptions. Help is
        // attributed to "the web" — never to internals (design §3).
        static let detailsAction = "Notes & Offers…"
        static let findOffersAction = "Find Offers Online…"
        static let suggestDescriptionAction = "Suggest Description…"
        static let catchUpAction = "Catch Up Descriptions"

        /// One part is named by what it is; many are named by their count.
        static func deleteTitle(count: Int, partName: String?, partNumber: String?) -> String {
            guard count == 1 else { return "Delete \(count) parts?" }
            let name = partName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let number = partNumber?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !name.isEmpty { return "Delete “\(name)”?" }
            if !number.isEmpty { return "Delete part \(number)?" }
            return "Delete this part?"
        }

        /// Says exactly what vanishes and what does not — deleting here
        /// never touches logged work (parts_index rows only).
        static func deleteMessage(count: Int, vesselName: String?) -> String {
            let boat = vesselName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                ?? "the boat"
            let possessive = boat.hasSuffix("s") ? boat + "’" : boat + "’s"
            return "Removes \(count) part\(count == 1 ? "" : "s") from \(possessive) parts list. "
                + "Your logged work and history are untouched."
        }

        // Empty states (plain language, no jargon).
        static let noBoatsTitle = "No boats yet"
        static let noBoatsNote =
            "Drop an invoice or a manual anywhere in Keelog and it will start your first boat — its parts will be listed here."
        static let noPartsTitle = "No parts listed yet"
        static let noPartsNote =
            "Parts Keelog picks out of your manuals will show up here. Add a manual in the Manuals pane and check back once it’s been read."
        static let noMatchTitle = "Nothing matches"
        static let noMatchNote =
            "No parts match that search or category. Try clearing it."
    }
}

/// Sheet-routing wrapper: the part whose Notes & Offers sheet is open.
struct PartDetailsTarget: Identifiable, Hashable {
    let id: UUID
}

/// The rendered pane. Takes the view-model as a plain observable — all
/// decisions (what matches, what bucket, what order) were already made.
private struct PartsPane: View {
    @Bindable var vm: PartsViewModel

    /// The one row whose Edit… sheet is open (nil = closed).
    @State private var partToEdit: PartRow?
    /// Rows the confirmation dialog is about to name, kept until the
    /// user answers so the copy stays truthful while it's up.
    @State private var deleteCandidates: [PartRow] = []
    @State private var showDeleteConfirm = false
    /// Whose Notes & Offers sheet is open (nil = closed). Wraps the id
    /// because `UUID` isn't `Identifiable` in this toolchain.
    @State private var detailsTarget: PartDetailsTarget?

    var body: some View {
        VStack(spacing: 0) {
            controlsBar
            Divider()
            content
        }
        .accessibilityIdentifier("parts-pane")
    }

    // MARK: - Controls

    private var controlsBar: some View {
        VStack(spacing: 6) {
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
                    .accessibilityIdentifier("parts-vessel-picker")
                }
                Spacer()
                // Catch-up sweep for suggested descriptions: queued here,
                // run one-at-a-time in the background; the Jobs panel
                // shows each one. Disabled while nothing qualifies.
                Button(PartsListView.Copy.catchUpAction) {
                    Task { await vm.catchUpDescriptions() }
                }
                .disabled(!vm.canCatchUpDescriptions || vm.isLoading)
                .accessibilityIdentifier("parts-catch-up")
                if vm.isLoading { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(PartsListView.Copy.searchPlaceholder, text: $vm.searchText)
                        .textFieldStyle(.plain)
                        .frame(minWidth: 140)
                }
                .padding(6)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityIdentifier("parts-search")

                if vm.filtersActive {
                    Button(PartsListView.Copy.clearFilters) { vm.clearFilters() }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("parts-clear-filters")
                }
                Spacer()
                if vm.filtersActive {
                    Text(PartsListView.Copy.showingCount(vm.filteredRows.count, vm.allParts.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("parts-filter-count")
                }
            }
            categoryChips
            if vm.loadFailed {
                HStack {
                    Text(PartsListView.Copy.loadFailed)
                        .font(.caption).foregroundStyle(.red)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// "All" + the categories the data actually has + "Uncategorized"
    /// (only when some part lacks one). Chips drive `vm.categoryFilter`.
    private var categoryChips: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    chip(PartsListView.Copy.allCategories, tag: PartsCategoryFilter.all)
                    ForEach(vm.availableCategories, id: \.self) { name in
                        chip(
                            name,
                            tag: PartsCategoryFilter.category(
                                PartsViewModel.categoryKey(name) ?? name
                            )
                        )
                    }
                    if vm.hasUncategorized {
                        chip(PartsListView.Copy.uncategorized, tag: PartsCategoryFilter.uncategorized)
                    }
                }
            }
        }
        .accessibilityIdentifier("parts-category-chips")
    }

    private func chip(_ label: String, tag: PartsCategoryFilter) -> some View {
        let isOn = vm.categoryFilter == tag
        return Button {
            vm.categoryFilter = tag
        } label: {
            Text(label)
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    isOn ? AnyShapeStyle(.tint.opacity(0.25)) : AnyShapeStyle(.quaternary.opacity(0.6)),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("parts-chip-\(label)")
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if !vm.hasVessels {
            HistoryEmptyState(
                symbol: "sailboat",
                title: PartsListView.Copy.noBoatsTitle,
                note: PartsListView.Copy.noBoatsNote,
                identifier: "parts-empty-no-vessel"
            )
        } else if vm.allParts.isEmpty {
            HistoryEmptyState(
                symbol: "shippingbox",
                title: PartsListView.Copy.noPartsTitle,
                note: PartsListView.Copy.noPartsNote,
                identifier: "parts-empty-no-rows"
            )
        } else if vm.filteredRows.isEmpty {
            HistoryEmptyState(
                symbol: "magnifyingglass",
                title: PartsListView.Copy.noMatchTitle,
                note: PartsListView.Copy.noMatchNote,
                identifier: "parts-empty-no-match"
            )
        } else {
            table
        }
    }

    // MARK: Sortable columns (one property each — see the note in `table`)

    private var partNumberColumn: some TableColumnContent<PartRow, KeyPathComparator<PartRow>> {
        TableColumn("Part number", value: \PartRow.partNumberSortKey) { numberCell($0) }
            .width(min: 110, ideal: 150)
    }

    private var descriptionColumn: some TableColumnContent<PartRow, KeyPathComparator<PartRow>> {
        TableColumn("Description", value: \PartRow.nameSortKey) { nameCell($0) }
            .width(min: 180, ideal: 380)
    }

    private var categoryColumn: some TableColumnContent<PartRow, KeyPathComparator<PartRow>> {
        TableColumn("Category", value: \PartRow.categorySortKey) { categoryCell($0) }
            .width(min: 80, ideal: 110)
    }

    private var systemColumn: some TableColumnContent<PartRow, KeyPathComparator<PartRow>> {
        TableColumn("System", value: \PartRow.systemSortKey) { systemCell($0) }
            .width(min: 80, ideal: 130)
    }

    private var lastReplacedColumn: some TableColumnContent<PartRow, KeyPathComparator<PartRow>> {
        TableColumn("Last replaced", value: \PartRow.lastReplacedSortKey) { lastReplacedCell($0) }
            .width(min: 100, ideal: 130)
    }

    private var sourceColumn: some TableColumnContent<PartRow, KeyPathComparator<PartRow>> {
        TableColumn("Source", value: \PartRow.sourceSortKey) { sourceCell($0) }
            .width(min: 120, ideal: 190)
    }

    // MARK: Table cells (own functions — see the sortable-column note)

    private func numberCell(_ row: PartRow) -> some View {
        Text(row.part.partNumber ?? PartsListView.Copy.noValue)
            .font(.body.monospaced())
            .foregroundStyle(row.part.partNumber == nil ? .secondary : .primary)
    }

    private func nameCell(_ row: PartRow) -> some View {
        Text(row.part.name ?? PartsListView.Copy.noValue)
            .foregroundStyle(row.part.name == nil ? .secondary : .primary)
            .lineLimit(1)
    }

    private func categoryCell(_ row: PartRow) -> some View {
        Text(categoryText(row))
            .foregroundStyle(row.part.category == nil ? .secondary : .primary)
            .lineLimit(1)
    }

    private func systemCell(_ row: PartRow) -> some View {
        Text(row.systemName ?? PartsListView.Copy.noValue)
            .foregroundStyle(row.systemName == nil ? .secondary : .primary)
            .lineLimit(1)
    }

    private func lastReplacedCell(_ row: PartRow) -> some View {
        Text(lastReplacedText(row))
            .foregroundStyle(row.lastReplaced == nil ? .secondary : .primary)
            .lineLimit(1)
            .accessibilityIdentifier("parts-last-replaced-\(row.id.uuidString)")
    }

    private func sourceCell(_ row: PartRow) -> some View {
        Text(sourceText(row))
            .foregroundStyle(row.sourceName != nil ? .primary : .secondary)
            .lineLimit(1)
            .accessibilityIdentifier("parts-source-\(row.id.uuidString)")
    }

    /// A real `Table` (macOS): aligned, resizable, virtualized columns —
    /// thousands of parts stay a proper grid instead of drifting rows.
    /// Column headers sort: every column carries its `value:` key path,
    /// so a click writes one `KeyPathComparator` into `vm.sortState`
    /// and the VM reorders the rows (the table renders the order, it
    /// never rewrites the data). The VM's order is the default until a
    /// header is clicked. Multi-selection feeds the context menu
    /// (Edit/Delete/Search online), the Delete key and the confirmation
    /// dialog; the selection set is the VM's, so it survives reloads.
    private var table: some View {
        Table(vm.filteredRows, selection: $vm.selection, sortOrder: $vm.sortState) {
            // One computed property per column: six header-sortable
            // columns fused into one builder expression is beyond the
            // compiler's type-checking budget; with the sort type
            // pinned in each property's return type, inference stays
            // inside each column.
            partNumberColumn
            descriptionColumn
            categoryColumn
            systemColumn
            lastReplacedColumn
            sourceColumn
        }
        .accessibilityIdentifier("parts-list")
        // One column at a time: if a shift-click stacks a second
        // comparator, keep the most recent one. The table still only
        // renders what `filteredRows` decided.
        .onChange(of: vm.sortState) { _, newest in
            if newest.count > 1 { vm.sortState = Array(newest.suffix(1)) }
        }
        .contextMenu(forSelectionType: PartRow.ID.self) { ids in
            rowMenu(ids)
        } primaryAction: { ids in
            // Double-click a single selected row = Edit… (Finder habit).
            if ids.count == 1, let row = visibleRow(for: ids) { partToEdit = row }
        }
        .onDeleteCommand {
            // Keyboard Delete on the focused table — same confirmation.
            requestDelete(vm.filteredRows.filter { vm.selection.contains($0.id) })
        }
        .sheet(item: $partToEdit) { row in
            PartEditSheet(vm: vm, part: row.part)
        }
        .sheet(item: $detailsTarget) { target in
            PartDetailsSheet(vm: vm, partID: target.id)
        }
        .alert(
            deleteTitle, isPresented: $showDeleteConfirm
        ) {
            Button(PartsListView.Copy.deleteAction, role: .destructive) {
                let ids = deleteCandidates.map(\.id)
                deleteCandidates = []
                Task { await vm.deleteParts(ids: ids) }
            }
            Button(PartsListView.Copy.cancelDelete, role: .cancel) {
                deleteCandidates = []
            }
        } message: {
            Text(deleteMessage)
        }
    }

    /// Context menu for the current selection. Edit and online search
    /// speak about one part at a time; Delete handles any count.
    @ViewBuilder
    private func rowMenu(_ ids: Set<UUID>) -> some View {
        let rows = vm.filteredRows.filter { ids.contains($0.id) }
        Button(PartsListView.Copy.editAction) {
            if rows.count == 1, let row = rows.first { partToEdit = row }
        }
        .disabled(rows.count != 1)
        .accessibilityIdentifier("parts-rowmenu-edit")

        Button(PartsListView.Copy.deleteAction) { requestDelete(rows) }
            .disabled(rows.isEmpty)
            .accessibilityIdentifier("parts-rowmenu-delete")

        Divider()

        Button(PartsListView.Copy.searchOnlineAction) {
            if let part = rows.first?.part,
               let url = PartsViewModel.onlineSearchURL(for: part) {
                NSWorkspace.shared.open(url)  // the user's default browser
            }
        }
        .disabled(rows.count != 1 || searchableURL(rows.first?.part) == nil)
        .accessibilityIdentifier("parts-rowmenu-search-online")

        Divider()

        Button(PartsListView.Copy.detailsAction) {
            if let row = rows.first { detailsTarget = PartDetailsTarget(id: row.id) }
        }
        .disabled(rows.count != 1)
        .accessibilityIdentifier("parts-rowmenu-details")

        // Opens the details sheet right away (it carries the spinner),
        // then asks the web — results land under the unverified stamp.
        Button(PartsListView.Copy.findOffersAction) {
            if let part = rows.first?.part {
                detailsTarget = PartDetailsTarget(id: part.id)
                Task { await vm.findOffers(for: part) }
            }
        }
        .disabled(
            rows.count != 1 || vm.researchingOffers
                || !vm.offersReaderAvailable
                || searchableURL(rows.first?.part) == nil
        )
        .accessibilityIdentifier("parts-rowmenu-find-offers")

        Button(PartsListView.Copy.suggestDescriptionAction) {
            if let part = rows.first?.part {
                Task { await vm.suggestDescription(for: part) }
            }
        }
        .disabled(rows.count != 1)
        .accessibilityIdentifier("parts-rowmenu-suggest-description")
    }

    private func requestDelete(_ rows: [PartRow]) {
        guard !rows.isEmpty else { return }
        deleteCandidates = rows
        showDeleteConfirm = true
    }

    private func searchableURL(_ part: PartRef?) -> URL? {
        part.flatMap { PartsViewModel.onlineSearchURL(for: $0) }
    }

    private func visibleRow(for ids: Set<UUID>) -> PartRow? {
        vm.filteredRows.first { ids.contains($0.id) }
    }

    /// Confirmation copy names exactly what is about to vanish — one
    /// part by what it is, several by how many.
    private var deleteTitle: String {
        PartsListView.Copy.deleteTitle(
            count: deleteCandidates.count,
            partName: deleteCandidates.count == 1 ? deleteCandidates.first?.part.name : nil,
            partNumber: deleteCandidates.count == 1 ? deleteCandidates.first?.part.partNumber : nil
        )
    }

    private var deleteMessage: String {
        PartsListView.Copy.deleteMessage(
            count: deleteCandidates.count,
            vesselName: vm.selectedVesselName
        )
    }

    /// A part with no source link was added by hand; one whose document
    /// row no longer exists says "Unknown" rather than naming a guess.
    private func sourceText(_ row: PartRow) -> String {
        if let name = row.sourceName { return name }
        return row.part.documentId == nil
            ? PartsListView.Copy.addedByHand
            : PartsListView.Copy.unknownSource
    }

    private func categoryText(_ row: PartRow) -> String {
        let trimmed = row.part.category?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? PartsListView.Copy.noValue : trimmed
    }

    /// The day the part was last put in by confirmed work ("—" when no
    /// confirmed work names its number). `performed_on` is stored as a
    /// UTC day, so — same as the History rows — format in UTC or the
    /// date could show one day early.
    private func lastReplacedText(_ row: PartRow) -> String {
        guard let day = row.lastReplaced else { return PartsListView.Copy.noValue }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, yyyy"
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: day)
    }
}

private extension String {
    /// The trimmed text, or nil when it's only whitespace.
    var nonEmpty: String? { isEmpty ? nil : self }
}


