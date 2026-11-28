import KeelogDomain
import SwiftUI

/// The Parts pane: the selected boat's parts index with a search box
/// (part number or description), a row of category chips built from the
/// categories the data actually has, and a table of part number,
/// description, category, system and where each part came from. The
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
                    documents: container.documents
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

/// The rendered pane. Takes the view-model as a plain observable — all
/// decisions (what matches, what bucket, what order) were already made.
private struct PartsPane: View {
    @Bindable var vm: PartsViewModel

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

    private var table: some View {
        VStack(spacing: 0) {
            PartsTableHeader()
            List {
                ForEach(vm.filteredRows) { row in
                    PartsRowView(row: row)
                        .accessibilityIdentifier("parts-row-\(row.id.uuidString)")
                }
            }
            .accessibilityIdentifier("parts-list")
        }
    }
}

/// Column header for the parts table.
private struct PartsTableHeader: View {
    var body: some View {
        HStack(spacing: 10) {
            Text("Part number").frame(width: 140, alignment: .leading)
            Text("Description")
            Text("Category").frame(width: 110, alignment: .leading)
            Text("System").frame(width: 130, alignment: .leading)
            Text("Source").frame(width: 170, alignment: .leading)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.bar)
        .accessibilityIdentifier("parts-table-header")
    }
}

/// One part: number (or an em dash when it has none), description,
/// category, system name, and where it came from — the manual's file
/// name, "Added by hand", or "Unknown" when the source document is gone.
private struct PartsRowView: View {
    let row: PartRow

    var body: some View {
        HStack(spacing: 10) {
            Text(row.part.partNumber ?? PartsListView.Copy.noValue)
                .font(.body.monospaced())
                .foregroundStyle(row.part.partNumber == nil ? .secondary : .primary)
                .lineLimit(1)
                .frame(width: 140, alignment: .leading)
            Text(row.part.name ?? PartsListView.Copy.noValue)
                .foregroundStyle(row.part.name == nil ? .secondary : .primary)
                .lineLimit(1)
            Text(categoryText)
                .font(.caption)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.quaternary.opacity(0.6), in: Capsule())
                .frame(width: 110, alignment: .leading)
            Text(row.systemName ?? PartsListView.Copy.noValue)
                .foregroundStyle(row.systemName == nil ? .secondary : .primary)
                .lineLimit(1)
                .frame(width: 130, alignment: .leading)
            Text(sourceText)
                .font(.caption)
                .foregroundStyle(resolvedSource ? .primary : .secondary)
                .lineLimit(1)
                .frame(width: 170, alignment: .leading)
                .accessibilityIdentifier("parts-source-\(row.id.uuidString)")
        }
        .padding(.vertical, 2)
    }

    private var categoryText: String {
        let trimmed = row.part.category?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? PartsListView.Copy.noValue : trimmed
    }

    /// A part with no source link was added by hand; one whose document
    /// row no longer exists says "Unknown" rather than naming a guess.
    private var sourceText: String {
        if let name = row.sourceName { return name }
        return row.part.documentId == nil
            ? PartsListView.Copy.addedByHand
            : PartsListView.Copy.unknownSource
    }

    private var resolvedSource: Bool { row.sourceName != nil }
}
