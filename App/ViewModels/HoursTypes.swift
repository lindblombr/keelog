import Foundation
import KeelogDomain

// MARK: - Hours display types (WI-009, design FR-5)

/// One hour-log line fully resolved for display: the entry plus the
/// system name it belongs to (the Hours table is grouped by system).
struct HourRow: Identifiable, Hashable {
    let entry: HourEntry
    let systemName: String

    var id: UUID { entry.id }
}

/// Rows bucketed under a system heading.
struct HourSystemSection: Identifiable, Hashable {
    let id: UUID
    let title: String
    var rows: [HourRow]
}

/// Latest-reading card on the vessel home: one confirmed reading per
/// system, or `entry == nil` when that meter has no confirmed reading yet
/// (renders "no readings yet" — never a fabricated 0, FR-5 AC).
struct LatestSystemReading: Identifiable, Hashable {
    let system: SystemNode
    let entry: HourEntry?

    var id: UUID { system.id }
}

/// Field bundle the "+ Add reading" / edit sheet hands to the view-model.
/// The sheets keep plain `String` fields; the VM converts once (same
/// contract as `ManualWorkDraft`).
struct HourDraft {
    var systemID: UUID?
    /// Calendar-day pick (local noon from the DatePicker; the VM stores
    /// the UTC day through the `HistoryViewModel.utcDay` contract).
    var recordedOn: Date = Date()
    var hoursText: String = ""
    var noteText: String = ""

    var hoursValue: Double? { HistoryInputs.number(hoursText) }
    var trimmedNote: String? { HistoryInputs.optionalText(noteText) }
    var isValid: Bool { systemID != nil && (hoursValue ?? -1) >= 0 }
}

/// Plausibility verdict for a new/edited reading against the last
/// *confirmed* reading for that system at-or-before the reading's date
/// (WI-009 card). A lower verdict never inserts silently: the UI must
/// surface the meter-reset question first.
enum HourPlausibility: Equatable, Hashable {
    /// Nothing confirmed at-or-before this date for this system — no warn.
    case noPreviousReading
    /// Higher than the previous confirmed reading — plain ok.
    case higher
    /// Exactly equal — ok, but say so ("the meter hasn't moved").
    case sameAsPrevious(previousHours: Double, previousDate: Date)
    /// Lower — amber warning, decision required before anything lands.
    case lowerThanPrevious(previousHours: Double, previousDate: Date)

    /// True when the flow must stop and ask (the "never silently accept"
    /// acceptance criterion).
    var requiresDecision: Bool {
        if case .lowerThanPrevious = self { return true }
        return false
    }
}

/// Outcome of a save attempt in the add/edit sheet.
enum HourSaveOutcome: Equatable {
    /// The row landed (or the edit stuck).
    case saved
    /// The reading is lower than the previous confirmed one; nothing was
    /// written. `reset` inserts with `note = "meter replaced/reset"` +
    /// confirmed, `fix` just returns the user to the editor.
    case needsDecision(HourPlausibility)
    /// Bad input (no system, unparseable hours).
    case rejected
}

/// Sort columns for the hour table (per FR-5 the table is grouped by
/// system and sorted by date; the column picker adds the reading sort).
enum HourSortColumn: String, CaseIterable, Identifiable {
    case date = "Date"
    case reading = "Reading"
    var id: String { rawValue }
}

/// Unconfirmed extracted proposals bucketed by the document they came
/// from, so the batch button can read "Confirm 3 new readings from
/// Invoice 9396.pdf". The bucket key is parsed from the provenance note
/// ("From page 4 of <filename>") because `hour_entries` has no
/// document_id column — see the schema flag in the WI-009 report.
struct HourProposalGroup: Identifiable, Hashable {
    let id: String
    /// Human-readable origin shown in the batch button; nil for
    /// proposals whose note carries no document name.
    let sourceName: String?
    var entries: [HourEntry]
}
