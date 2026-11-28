import KeelogDomain
import SwiftUI

/// "+ Add reading" / edit sheet (FR-5). System + reading + date are the
/// core; the note is optional. Saving a reading lower than the previous
/// confirmed one stops here: the amber box asks the card's exact
/// question, and only "Yes, reset" (which stores
/// `note = "meter replaced/reset"`) or a corrected number ever writes.
struct AddHourSheet: View {
    let container: AppContainer
    /// nil = add a new reading; otherwise the `hour_entries` row being
    /// edited (resolved fresh from the VM by id, like History's sheet).
    let editing: UUID?
    /// Usability wave: a noHourData row's "Add meter reading…" arrives
    /// with the item's system already picked (add-mode only).
    var presetSystemID: UUID? = nil

    init(container: AppContainer, editing: UUID?, presetSystemID: UUID? = nil) {
        self.container = container
        self.editing = editing
        self.presetSystemID = presetSystemID
        var seeded = HourDraft()
        if editing == nil { seeded.systemID = presetSystemID }
        _draft = State(initialValue: seeded)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var draft = HourDraft()
    @State private var pendingWarning: HourPlausibility?
    @State private var saving = false

    private var vm: HoursViewModel { container.hoursVM }
    private var editedEntry: HourEntry? {
        editing.flatMap { vm.entry(id: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(editing == nil ? "Add meter reading" : "Edit meter reading")
                    .font(.title3.weight(.semibold))
                Text("What the meter shows today. Keelog keeps the hour log and every “hours at service” in your history in step.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)

            Form {
                Picker("System", selection: $draft.systemID) {
                    Text("Pick which meter…").tag(UUID?.none)
                    ForEach(vm.boatSystems) { system in
                        Text(system.name).tag(Optional(system.id))
                    }
                }
                .accessibilityIdentifier("hours-add-system")

                TextField("Meter reading (hours)", text: $draft.hoursText,
                          prompt: Text("Required — e.g. 412.3"))
                    .multilineTextAlignment(.leading)
                    .accessibilityIdentifier("hours-add-hours")

                DatePicker("Reading date", selection: $draft.recordedOn, displayedComponents: .date)
                    .accessibilityIdentifier("hours-add-date")

                TextField("Note (optional)", text: $draft.noteText,
                          prompt: Text("e.g. after the mechanic's visit"))
                    .accessibilityIdentifier("hours-add-note")

                if let equal = liveEqualNote {
                    Text(equal)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("hours-equal-note")
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            if let pendingWarning {
                plausibilityBox(pendingWarning)
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .accessibilityIdentifier("hours-add-cancel")
                Spacer()
                Button(editing == nil ? "Add reading" : "Save changes") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.isValid || saving)
                    .accessibilityIdentifier("hours-add-save")
            }
            .padding(16)
        }
        .frame(width: 440, height: pendingWarning == nil ? 380 : 470)
        .onAppear { prefill() }
        .accessibilityIdentifier("add-hour-sheet")
    }

    /// The card's amber question with its two answers.
    private func plausibilityBox(_ verdict: HourPlausibility) -> some View {
        let warning = warningText(for: verdict)
        return VStack(alignment: .leading, spacing: 8) {
            Text(warning)
                .font(.callout.weight(.medium))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("hours-plausibility-warning")
            HStack {
                Button("Yes, reset") { confirmReset() }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .accessibilityIdentifier("hours-reset-yes")
                Button("No, fix it") { pendingWarning = nil }
                    .accessibilityIdentifier("hours-reset-fix")
            }
        }
        .padding(12)
        .background(.orange.opacity(0.10))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.orange.opacity(0.5)))
        .padding(.horizontal, 16)
        .accessibilityIdentifier("hours-plausibility-box")
    }

    /// Live "equal" remark (ok, but say so) shown while typing.
    private var liveEqualNote: String? {
        guard let systemID = draft.systemID, let value = draft.hoursValue,
              case let .sameAsPrevious(hours, date) = vm.plausibility(
                  hours: value, systemID: systemID,
                  recordedOn: HoursViewModel.utcDay(of: draft.recordedOn),
                  excluding: editedEntry?.id
              )
        else { return nil }
        return UserCopy.plausibilityEqualNote(hours: hours, on: date)
    }

    private func warningText(for verdict: HourPlausibility) -> String {
        switch verdict {
        case let .lowerThanPrevious(hours, date):
            return UserCopy.plausibilityWarning(hours: hours, on: date)
        case let .sameAsPrevious(hours, date):
            return UserCopy.plausibilityEqualNote(hours: hours, on: date)
        default:
            return ""
        }
    }

    private func prefill() {
        if draft.systemID == nil { draft.systemID = vm.boatSystems.first?.id }
        if let entry = editedEntry {
            draft.systemID = entry.systemId
            draft.hoursText = HoursViewModel.hoursText(entry.hours)
            draft.recordedOn = HoursViewModel.localDay(entry.recordedOn)
            draft.noteText = entry.note ?? ""
        } else {
            draft.recordedOn = vm.today
        }
    }

    private func save() {
        saving = true
        pendingWarning = nil
        Task {
            let outcome: HourSaveOutcome
            if let original = editedEntry {
                outcome = await vm.requestSave(of: original, draft)
            } else {
                outcome = await vm.requestAdd(draft)
            }
            saving = false
            switch outcome {
            case .saved:
                dismiss()
            case let .needsDecision(verdict):
                // Nothing was written — the question comes first.
                pendingWarning = verdict
            case .rejected:
                break   // fields stay open; the button guards validity
            }
        }
    }

    /// "Yes, reset" — the card's remedy: the reading lands confirmed
    /// with the reset note, and the hour log explains the drop later.
    private func confirmReset() {
        saving = true
        Task {
            let outcome: HourSaveOutcome
            if let original = editedEntry {
                outcome = await vm.requestSave(of: original, draft, asReset: true)
            } else {
                outcome = await vm.requestAddAsReset(draft)
            }
            saving = false
            if outcome == .saved { dismiss() }
        }
    }
}
