import KeelogDomain
import SwiftUI

/// The Review pane (WI-012b): document review (WI-008) and the maintenance
/// suggestion queue share the "Review" destination — both are the trust
/// surface, just for different row types.
struct ReviewPaneView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case documents = "Documents"
        case maintenance = "Maintenance suggestions"
        var id: String { rawValue }
    }

    @Environment(AppContainer.self) private var container
    @State private var tab: Tab = .documents

    var body: some View {
        VStack(spacing: 0) {
            Picker("Review", selection: $tab) {
                ForEach(Tab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.top, 8)
            .accessibilityIdentifier("review-tab-picker")
            // Banner while the maintenance queue is filtered to one
            // manual's drafts (opened from that manual's row action).
            if let banner = container.maintenanceReviewVM.filterBanner {
                HStack(spacing: 8) {
                    Text(banner).font(.callout).foregroundStyle(.secondary)
                    Button(UserCopy.reviewClearFilter) {
                        container.maintenanceReviewVM.clearDocumentFilter()
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("review-filter-clear")
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.5))
                .accessibilityIdentifier("review-filter-banner")
            }
            switch tab {
            case .documents: ReviewQueueView()
            case .maintenance: MaintenanceReviewView()
            }
        }
        // A manual row's "Review N drafts →" routes here: land on the
        // maintenance tab, then clear the one-shot request.
        .onAppear { consumeReviewTabRequest() }
        .onChange(of: container.shell.reviewOpenMaintenance) { _, wanted in
            if wanted { consumeReviewTabRequest() }
        }
        .accessibilityIdentifier("review-pane")
    }

    private func consumeReviewTabRequest() {
        guard container.shell.reviewOpenMaintenance else { return }
        tab = .maintenance
        container.shell.reviewOpenMaintenance = false
    }
}

/// The maintenance review queue (WI-012b, FR-6): every learned schedule
/// suggestion grouped by basis, each with editable triggers, quote +
/// manual link, and Accept / Discard. Nothing here confirms without a tap
/// (zero-confirmed-without-tap), and an unverified quote needs the
/// informed-confirm toggle first (accept-policy ruling).
struct MaintenanceReviewView: View {
    @Environment(AppContainer.self) private var container
    @State private var addCategoryItem: MaintenanceItem?

    var body: some View {
        @Bindable var vm = container.maintenanceReviewVM
        Group {
            if vm.vesselsList.isEmpty || vm.selectedVesselID == nil {
                ContentUnavailableView(
                    "No boats yet",
                    systemImage: "sailboat",
                    description: Text("Learn a manual and its suggestions will wait for your taps here.")
                )
            } else if vm.items.isEmpty {
                ContentUnavailableView(
                    "Nothing waiting for a tap",
                    systemImage: "checkmark.seal",
                    description: Text("Learn a manual (Manuals tab) and Keelog's schedule suggestions will appear here — one by one, for you to accept, edit or discard.")
                )
            } else {
                queue(vm)
            }
        }
        .navigationTitle("Review")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Picker("Boat", selection: Binding<UUID?>(
                    get: { vm.selectedVesselID },
                    set: { vm.selectVessel($0) }
                )) {
                    ForEach(vm.vesselsList) { vessel in
                        Text(vessel.name).tag(Optional(vessel.id))
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityIdentifier("maintenance-vessel-picker")
            }
        }
        .task {
            while !Task.isCancelled {
                await vm.load()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        .overlay(alignment: .top) {
            if let note = vm.actionNote {
                HStack {
                    Text(note).font(.callout)
                    Button("OK") { vm.actionNote = nil }.buttonStyle(.borderless)
                }
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding(8)
                .accessibilityIdentifier("maintenance-note")
            }
        }
        .sheet(item: $addCategoryItem) { item in
            MaintenanceAddCategorySheet(model: vm, item: item)
        }
        .accessibilityIdentifier("maintenance-review-list")
    }

    private func queue(_ vm: MaintenanceReviewModel) -> some View {
        List {
            if let error = vm.loadError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            if !vm.manualDrafts.isEmpty {
                Section {
                    ForEach(vm.manualDrafts) { item in
                        MaintenanceCard(item: item, vm: vm, onAddCategory: { addCategoryItem = item })
                            .listRowBackground(Color.clear)
                            .accessibilityIdentifier("maintenance-card-\(item.id.uuidString)")
                    }
                } header: {
                    HStack {
                        Text(UserCopy.maintenanceGroupManual).font(.headline)
                        Spacer()
                        if vm.bulkAcceptableCount > 0 {
                            Button(UserCopy.bulkAcceptLabel(vm.bulkAcceptableCount)) {
                                Task { await vm.acceptAllVerified() }
                            }
                            .controlSize(.small)
                            .accessibilityIdentifier("maintenance-bulk-accept")
                        }
                    }
                }
            }
            if !vm.webDrafts.isEmpty {
                Section(UserCopy.maintenanceGroupWeb) {
                    ForEach(vm.webDrafts) { item in
                        MaintenanceCard(item: item, vm: vm, onAddCategory: { addCategoryItem = item })
                            .listRowBackground(Color.clear)
                            .accessibilityIdentifier("maintenance-card-\(item.id.uuidString)")
                    }
                }
            }
            if !vm.otherDrafts.isEmpty {
                Section(UserCopy.maintenanceGroupOther) {
                    ForEach(vm.otherDrafts) { item in
                        MaintenanceCard(item: item, vm: vm, onAddCategory: { addCategoryItem = item })
                            .listRowBackground(Color.clear)
                    }
                }
            }
            if !vm.acceptedRows.isEmpty {
                Section(UserCopy.maintenanceGroupAccepted) {
                    ForEach(vm.acceptedRows) { item in
                        HStack(spacing: 8) {
                            Text(item.title)
                            if vm.isUnverified(item) { unverifiedBadge(item.id) }
                            Spacer()
                            Text(triggerSummary(item)).font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("maintenance-accepted-\(item.id.uuidString)")
                    }
                }
            }
        }
    }

    private func unverifiedBadge(_ id: UUID) -> some View {
        Text(UserCopy.unverifiedBadge)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.orange.opacity(0.18), in: Capsule())
            .foregroundStyle(.orange)
            .accessibilityIdentifier("maintenance-badge-unverified-\(id.uuidString)")
    }

    private func triggerSummary(_ item: MaintenanceItem) -> String {
        var parts: [String] = []
        if let months = item.intervalMonths { parts.append("every \(months) mo") }
        if let hours = item.intervalHours {
            parts.append("every \(hours == hours.rounded() ? String(Int(hours)) : String(format: "%.1f", hours)) h")
        }
        if let month = item.dueMonth {
            parts.append("each " + MaintenanceReviewView.monthName(month))
        }
        return parts.isEmpty ? UserCopy.noTriggerWarning : parts.joined(separator: " · ")
    }

    static func monthName(_ month: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let symbols = calendar.monthSymbols
        guard (1...12).contains(month) else { return "month \(month)" }
        return symbols[month - 1]
    }
}

/// One suggestion card: provenance quote + manual link, editable triggers,
/// system + category pickers (WI-008 parity for add-category), and the
/// Accept/Discard actions. Unverified quotes get the orange flag, the
/// "are you sure?" toggle, and an Accept button that stays disabled until
/// the toggle is ticked — the informed-confirm half of the ruling.
struct MaintenanceCard: View {
    let item: MaintenanceItem
    let vm: MaintenanceReviewModel
    let onAddCategory: () -> Void

    @State private var monthsText: String = ""
    @State private var hoursText: String = ""
    @State private var dueMonth: Int? = nil
    @State private var informedConfirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(item.title).font(.headline)
                Spacer()
                Text(UserCopy.maintenanceBasisBadge(item.basis))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Color.blue.opacity(0.12), in: Capsule())
                    .foregroundStyle(.blue)
                if vm.isUnverified(item) {
                    Text(UserCopy.unverifiedBadge)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.orange.opacity(0.18), in: Capsule())
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("maintenance-badge-unverified-\(item.id.uuidString)")
                }
            }
            .accessibilityIdentifier("maintenance-title-\(item.id.uuidString)")

            if vm.isUnverified(item) {
                Label(UserCopy.quoteNotVerifiedBanner, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("maintenance-unverified-flag-\(item.id.uuidString)")
            }

            quoteBlock

            if vm.hasNoTrigger(item) {
                Label(UserCopy.noTriggerWarning, systemImage: "questionmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("maintenance-no-trigger-\(item.id.uuidString)")
            }

            triggerEditor
            pickers
            actions
        }
        .padding(12)
        .background(vm.isUnverified(item) ? Color.orange.opacity(0.06) : Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator.opacity(0.5)))
        .onAppear { syncFromItem() }
        .onChange(of: item) { _, _ in syncFromItem() }
    }

    // MARK: - Quote + manual link (FR-6 AC: verifiable)

    @ViewBuilder
    private var quoteBlock: some View {
        if let quote = item.provenance?.quote, !quote.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("“\(quote)”")
                    .font(.callout.italic())
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("maintenance-quote-\(item.id.uuidString)")
                HStack(spacing: 8) {
                    if item.basis == .web, let url = item.provenance?.url, let link = URL(string: url) {
                        Link(url, destination: link)
                            .font(.caption)
                            .accessibilityIdentifier("maintenance-source-link-\(item.id.uuidString)")
                        if let source = item.provenance?.sourceName {
                            Text("· \(source)").font(.caption).foregroundStyle(.secondary)
                        }
                    } else if item.provenance?.documentId != nil {
                        Button(UserCopy.openManualPage(item.provenance?.page)) {
                            Task { await vm.openManual(for: item) }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .accessibilityIdentifier("maintenance-open-manual-\(item.id.uuidString)")
                        if let filename = vm.sourceFileName(for: item) {
                            Text("in “\(filename)”").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        } else if let url = item.provenance?.url, let link = URL(string: url) {
            Link(url, destination: link)
                .font(.caption)
                .accessibilityIdentifier("maintenance-source-link-\(item.id.uuidString)")
        }
    }

    // MARK: - Triggers (months / hours / calendarMonth)

    private var triggerEditor: some View {
        HStack(spacing: 10) {
            TextField("Every __ months", text: $monthsText)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 130)
                .onSubmit { commitTriggers() }
                .accessibilityIdentifier("maintenance-months-\(item.id.uuidString)")
            TextField("Every __ hours", text: $hoursText)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 130)
                .onSubmit { commitTriggers() }
                .accessibilityIdentifier("maintenance-hours-\(item.id.uuidString)")
            Picker("Month of year", selection: Binding<Int?>(
                get: { dueMonth },
                set: { dueMonth = $0 }
            )) {
                Text("No month").tag(Int?.none)
                ForEach(1...12, id: \.self) { month in
                    Text(MaintenanceReviewView.monthName(month)).tag(Optional(month))
                }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .accessibilityIdentifier("maintenance-monthpicker-\(item.id.uuidString)")
            Button("Save trigger") { commitTriggers() }
                .controlSize(.small)
                .accessibilityIdentifier("maintenance-save-trigger-\(item.id.uuidString)")
        }
    }

    private func commitTriggers() {
        let months = Int(monthsText.trimmingCharacters(in: .whitespaces))
        let hours = Double(hoursText.trimmingCharacters(in: .whitespaces))
        Task { await vm.setTrigger(item, months: months, hours: hours, dueMonth: dueMonth) }
    }

    // MARK: - System + category (WI-008 parity)

    private var pickers: some View {
        HStack(spacing: 10) {
            Picker("System", selection: Binding<UUID?>(
                get: { item.systemId },
                set: { newValue in Task { await vm.setSystem(item, systemID: newValue) } }
            )) {
                Text("Which system?").tag(UUID?.none)
                ForEach(vm.boatSystems) { system in
                    Text(system.name).tag(Optional(system.id))
                }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .accessibilityIdentifier("maintenance-system-\(item.id.uuidString)")

            Picker("Category", selection: Binding<String?>(
                get: { item.taskCode },
                set: { newValue in Task { await vm.setTaskCode(item, taskCode: newValue) } }
            )) {
                Text("No category").tag(String?.none)
                ForEach(vm.knownCodes, id: \.code) { code in
                    Text(code.label).tag(Optional(code.code))
                }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .accessibilityIdentifier("maintenance-category-\(item.id.uuidString)")

            Button("Add category…", action: onAddCategory)
                .buttonStyle(.borderless)
                .font(.caption)
                .accessibilityIdentifier("maintenance-addcategory-\(item.id.uuidString)")
        }
    }

    // MARK: - Accept / discard

    private var actions: some View {
        VStack(alignment: .leading, spacing: 6) {
            if vm.isUnverified(item) {
                Toggle(UserCopy.informedConfirmToggleLabel, isOn: $informedConfirm)
                    .font(.caption)
                    .accessibilityIdentifier("maintenance-informed-\(item.id.uuidString)")
            }
            HStack(spacing: 10) {
                Button {
                    informedConfirm = false
                    Task { await vm.accept(item, informedConfirm: true) }
                } label: {
                    Text("Accept").frame(minWidth: 70)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(vm.isUnverified(item) && !informedConfirm)
                .accessibilityIdentifier("maintenance-accept-\(item.id.uuidString)")

                Button(role: .destructive) {
                    Task { await vm.discard(item) }
                } label: {
                    Text("Discard").frame(minWidth: 60)
                }
                .accessibilityIdentifier("maintenance-discard-\(item.id.uuidString)")

                Spacer()
                Text("Nothing applies without your tap.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .controlSize(.small)
        }
    }

    private func syncFromItem() {
        monthsText = item.intervalMonths.map(String.init) ?? ""
        hoursText = item.intervalHours.map {
            $0 == $0.rounded() ? String(Int($0)) : String(format: "%.1f", $0)
        } ?? ""
        dueMonth = item.dueMonth
    }
}

/// "Add category" sheet for the maintenance queue — same rules and copy as
/// the WI-008 review flow (a new code enters only through this tap).
struct MaintenanceAddCategorySheet: View {
    let model: MaintenanceReviewModel
    let item: MaintenanceItem

    @Environment(\.dismiss) private var dismiss
    @State private var label: String = ""
    @State private var code: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a category").font(.headline)
            Text("For “\(item.title)”")
                .font(.callout)
                .foregroundStyle(.secondary)
            Form {
                TextField("Name", text: $label, prompt: Text("e.g. Transducer service"))
                    .accessibilityIdentifier("maintenance-add-category-label")
                TextField("Short code", text: $code, prompt: Text("transducer_service"))
                    .accessibilityIdentifier("maintenance-add-category-code")
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add category") {
                    let chosenCode = code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? label : code
                    Task {
                        await model.addCategory(code: chosenCode, label: label, assignTo: item)
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityIdentifier("maintenance-add-category-save")
            }
        }
        .padding(16)
        .frame(width: 360)
        .accessibilityIdentifier("maintenance-add-category-sheet")
    }
}
