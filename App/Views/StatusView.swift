import AppKit
import SwiftUI

import KeelogDomain

/// WI-013: the Maintenance Status board. Three urgency sections plus
/// "Needs your input" and "Paused"; every row states WHY it is due in
/// the card's voice, shows the last-done evidence with its document,
/// and offers exactly four actions: Record done, Snooze, Disable, Edit.
/// All dates come pre-computed from the Scheduler — this view renders
/// strings and forwards taps.
struct StatusView: View {
    @Environment(AppContainer.self) private var container
    private var vm: StatusViewModel { container.statusVM }

    var body: some View {
        @Bindable var vm = container.statusVM
        return Group {
            if !vm.hasVessels {
                ContentUnavailableView(
                    "No boats yet",
                    systemImage: "sailboat",
                    description: Text("Add a boat and Keelog will keep its maintenance calendar here.")
                )
            } else {
                board
            }
        }
        .navigationTitle("Maintenance Status")
        .accessibilityIdentifier("status-pane")
        .task { await vm.load() }
        .sheet(item: $vm.recordingRow) { row in
            RecordDoneSheet(viewModel: vm, row: row)
        }
        .sheet(item: $vm.editingRow) { row in
            EditScheduleSheet(viewModel: vm, row: row)
        }
    }

    private var board: some View {
        List {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("As of \(vm.now().formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let note = vm.actionNote {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("status-action-note")
                    }
                }
                Spacer()
                Button {
                    Task { await vm.reload() }
                } label: {
                    Label("Recompute", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("status-recompute")
            }

            ForEach(vm.sectioned(), id: \.0) { section, rows in
                Section(section.rawValue) {
                    ForEach(rows) { row in
                        StatusRowView(viewModel: vm, row: row)
                            .accessibilityIdentifier("status-row-\(row.id.uuidString)")
                    }
                }
            }
        }
    }
}

/// One schedule row: title, urgency chip, basis badge, last-done
/// evidence with its document link, suggestion cards, actions.
private struct StatusRowView: View {
    let viewModel: StatusViewModel
    let row: StatusViewModel.Row

    @Environment(AppContainer.self) private var container
    /// "Log this work →" opens Add Work prefilled with this item.
    @State private var logWorkTarget: LogWorkTarget?
    /// The latest confirmed reading "Start from current meter" would use.
    @State private var meterProposal: HourEntry?
    @State private var confirmScheduleDelete = false

    /// Sheet payload for "Log this work" (private to this file).
    private struct LogWorkTarget: Identifiable {
        let id = UUID()
        let title: String
        let systemID: UUID?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.item.title)
                    .font(.body.weight(.medium))
                Spacer()
                Text(viewModel.dueText(for: row))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(urgencyColor)
                    .accessibilityIdentifier("status-due-text")
            }
            HStack(spacing: 8) {
                badge(viewModel.basisBadge(for: row), symbol: badgeSymbol)
                if let systemName = systemName {
                    Text(systemName).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if let last = row.lastDoneWork {
                lastDoneLine(last)
            } else if row.status.status == .needsInput {
                Text(row.status.needsInputReason
                     ?? "Keelog doesn't know when this is due — tell it once.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(row.suggestions) { suggestion in
                SuggestionCard(
                    suggestion: suggestion,
                    work: row.suggestionWork[suggestion.id],
                    confirm: { Task { await viewModel.confirmSuggestion(suggestion) } },
                    dismiss: { Task { await viewModel.dismissSuggestion(suggestion) } }
                )
            }
            actions
        }
        .padding(.vertical, 2)
        // noHourData needs the latest confirmed reading for its button
        // label; loaded once per row state, never on a timer.
        .task(id: "\(row.id.uuidString)-\(row.status.status.rawValue)-\(row.status.needsInputReason ?? "")") {
            meterProposal = nil
            if row.status.status == .needsInput, row.status.needsInputReason == "noHourData" {
                meterProposal = await viewModel.meterBaselineProposal(row: row)
            }
        }
        .sheet(item: $logWorkTarget) { target in
            AddWorkSheet(
                container: container,
                prefill: AddWorkSheet.Prefill(description: target.title, systemID: target.systemID)
            )
        }
        // Standing rule (user): an actionable state must carry the way
        // out. Deleting a schedule item confirms HERE, and the copy is
        // TRUE about history: logs and hours stay, only the plan goes.
        .confirmationDialog(
            UserCopy.statusScheduleDeleteTitle(name: row.item.title),
            isPresented: $confirmScheduleDelete,
            titleVisibility: .visible
        ) {
            Button(UserCopy.statusScheduleDeleteAction, role: .destructive) {
                Task {
                    await viewModel.deleteScheduleItem(row: row)
                    await container.refreshBoatMenu()
                }
            }
            Button(UserCopy.jobDeleteKeepButton, role: .cancel) {}
        } message: {
            Text(UserCopy.statusScheduleDeleteBody(name: row.item.title))
        }
        .contextMenu {
            Button(UserCopy.statusScheduleDeleteAction) { confirmScheduleDelete = true }
        }
    }

    @ViewBuilder
    private func lastDoneLine(_ last: WorkItem) -> some View {
        HStack(spacing: 4) {
            Text("Last done \(last.performedOn.formatted(date: .abbreviated, time: .omitted))")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let doc = row.lastDoneSourceDocument {
                Button(doc.filename) {
                    let url = viewModel.documentURL(for: doc)
                    NSWorkspace.shared.open(url)
                }
                .buttonStyle(.link)
                .font(.caption)
                .accessibilityIdentifier("status-evidence-doc")
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if row.status.status == .needsInput {
                Button("Tell Keelog") { viewModel.editingRow = row }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("status-tell-keelog")
                // noHourData closes on the spot (standing rule): start
                // from the latest meter reading, or route to Hours with
                // the system ready when no reading exists yet.
                if row.status.needsInputReason == "noHourData" {
                    if let meterProposal {
                        Button(
                            UserCopy.statusMeterBaselineAction(
                                hours: StatusViewModel.hoursText(meterProposal.hours)
                            )
                        ) {
                            // No local clearing needed after the tap: the
                            // reload below flips the row's state, which
                            // re-runs the id-keyed `.task` and refreshes
                            // the proposal.
                            Task { await viewModel.setMeterBaseline(row: row) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("status-meter-baseline")
                    }
                    Button(UserCopy.statusMeterAddAction) {
                        container.hoursVM.pendingAddSystemID = row.item.systemId
                        container.shell.selection = .hours
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("status-meter-add")
                }
            } else if row.status.status != .disabled {
                Button("Record done") { viewModel.recordingRow = row }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("status-record-done")
                Button("Snooze 30 days") {
                    Task { await viewModel.snooze30(row: row) }
                }
                .controlSize(.small)
                .accessibilityIdentifier("status-snooze")
                if row.status.status == .overdue || row.status.status == .due {
                    Button(UserCopy.statusLogThisWorkAction) {
                        logWorkTarget = LogWorkTarget(
                            title: row.item.title, systemID: row.item.systemId
                        )
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("status-log-this-work")
                }
            }
            Button("Edit schedule") { viewModel.editingRow = row }
                .controlSize(.small)
                .accessibilityIdentifier("status-edit-schedule")
            Button(row.item.enabled ? "Disable" : "Enable") {
                Task { await viewModel.setEnabled(row: row, enabled: !row.item.enabled) }
            }
            .controlSize(.small)
            .accessibilityIdentifier("status-disable")
            Button(UserCopy.statusScheduleDeleteAction) { confirmScheduleDelete = true }
                .controlSize(.small)
                .accessibilityIdentifier("status-schedule-delete")
        }
    }

    private var systemName: String? { row.systemName }

    private var urgencyColor: Color {
        switch row.status.status {
        case .overdue: .red
        case .due: .orange
        case .upcoming: row.status.snoozed ? .secondary : .blue
        case .needsInput: .purple
        case .disabled: .secondary
        }
    }

    private func badge(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.quaternary.opacity(0.5), in: Capsule())
            .accessibilityIdentifier("status-basis-badge")
    }

    private var badgeSymbol: String {
        switch row.item.basis {
        case .manual: "book"
        case .web, .modelInferred: "globe"
        case .user: "person"
        }
    }
}

/// "Is this the same job?" card. A tap here is the ONLY thing that can
/// turn a suggestion into a confirmed link (architecture §9 barrier).
private struct SuggestionCard: View {
    let suggestion: KeelogDomain.WorkMatch
    let work: String?
    let confirm: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Is this the same job?")
                .font(.caption.weight(.semibold))
            if let work {
                Text("Logged work: \(work)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button("Yes, same job", action: confirm)
                    .controlSize(.small)
                    .accessibilityIdentifier("status-suggestion-yes")
                Button("No, different job", action: dismiss)
                    .controlSize(.small)
                    .accessibilityIdentifier("status-suggestion-no")
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityIdentifier("status-suggestion-card")
    }
}

/// Record-done sheet: date + optional inline meter reading. Saving
/// writes a CONFIRMED work item (+CONFIRMED hour reading when given),
/// auto-confirms the match, and recomputes immediately.
struct RecordDoneSheet: View {
    let viewModel: StatusViewModel
    let row: StatusViewModel.Row

    @Environment(\.dismiss) private var dismiss
    @State private var performedOn = Date()
    @State private var hoursText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Record done: \(row.item.title)")
                .font(.headline)
            Form {
                DatePicker("Performed on", selection: $performedOn, displayedComponents: .date)
                    .accessibilityIdentifier("record-done-date")
                TextField("Engine hours now (optional)", text: $hoursText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("record-done-hours")
                Text("A reading you enter here is trusted as-is and moves every hours-based schedule in this system.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .accessibilityIdentifier("record-done-cancel")
                Button("Save") {
                    Task {
                        let ok = await viewModel.recordDone(
                            row: row, performedOn: performedOn, hoursText: hoursText
                        )
                        if ok { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("record-done-save")
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}

/// Edit-schedule sheet: triggers + warn window. Doubles as the
/// needsInput "Tell Keelog" flow — an item with no trigger opens here
/// with an explicit prompt.
struct EditScheduleSheet: View {
    let viewModel: StatusViewModel
    let row: StatusViewModel.Row

    @Environment(\.dismiss) private var dismiss
    @State private var monthsText = ""
    @State private var hoursText = ""
    @State private var monthText = ""
    @State private var warnDaysText = "30"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit schedule: \(row.item.title)")
                .font(.headline)
            if row.status.status == .needsInput {
                Text("Keelog doesn't know when this is due. Set at least one reminder — every one you set moves the calendar.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Form {
                TextField("Every N months", text: $monthsText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("edit-months")
                TextField("Every N engine hours", text: $hoursText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("edit-hours")
                TextField("Every year in month (1-12)", text: $monthText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("edit-month-of-year")
                TextField("Warn me N days ahead", text: $warnDaysText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("edit-warn")
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    Task {
                        let ok = await viewModel.saveSchedule(
                            row: row, monthsText: monthsText, hoursText: hoursText,
                            monthText: monthText, warnDaysText: warnDaysText
                        )
                        if ok { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("edit-schedule-save")
            }
        }
        .padding(16)
        .frame(width: 400)
        .onAppear {
            monthsText = row.item.intervalMonths.map(String.init) ?? ""
            hoursText = row.item.intervalHours.map(Self.trimmedString) ?? ""
            monthText = row.item.dueMonth.map(String.init) ?? ""
            warnDaysText = String(row.item.warnDays)
        }
    }

    private static func trimmedString(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value.rounded())) : String(value)
    }
}
