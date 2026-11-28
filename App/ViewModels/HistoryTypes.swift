import Foundation
import KeelogDomain

// MARK: - Work-history display types (WI-011, design FR-4)

/// One history row fully resolved for display: what the table shows plus
/// the names/lookups it needs (system label, task label, hours-at-service
/// via `KeelogDomain.HoursResolver`, source document name).
struct HistoryRow: Identifiable, Hashable {
    let item: WorkItem
    /// Every associated system's name, main first, comma-joined
    /// ("Port, Starboard" — SchemaV8); nil renders "No system yet".
    let systemName: String?
    let taskLabel: String?
    let taskGroup: String?
    let documentName: String?
    /// Latest confirmed hour reading at-or-before `performedOn` for the
    /// row's system; nil renders "hours unknown" (FR-5 AC), never 0.
    let hoursAtService: Double?

    var id: UUID { item.id }
}

/// Rows bucketed for the group-by toggle.
struct HistoryGroup: Identifiable, Hashable {
    let id: String
    let title: String
    var rows: [HistoryRow]
}

enum HistoryDatePreset: String, CaseIterable, Identifiable {
    case ninetyDays = "Past 90 days"
    case oneYear = "Past year"
    case all = "All time"
    var id: String { rawValue }
}

enum HistorySortColumn: String, CaseIterable, Identifiable {
    case date = "Date"
    case system = "System"
    case description = "Description"
    case part = "Part #"
    case task = "Category"
    case cost = "Cost"
    case hours = "Hours at service"
    var id: String { rawValue }
}

enum HistoryGroupMode: String, CaseIterable, Identifiable {
    case none = "List"
    case bySystem = "By system"
    case byDate = "By day"
    var id: String { rawValue }
}

/// Field bundle the "+ Add work done" sheet hands to the view-model.
/// Everything except system / date / description is optional (WI-011 card).
struct ManualWorkDraft {
    var systemID: UUID?
    /// SchemaV8: extra systems the line covers beyond the main one
    /// (`systemID`). Kept in tick order after the main system.
    var additionalSystemIDs: [UUID] = []
    var performedOn: Date = Date()
    var description: String = ""
    var partNumber: String = ""
    var qtyText: String = ""
    var unitCostText: String = ""
    var lineCostText: String = ""
    var taskCode: String?
    /// Optional inline meter reading (FR-5): logged as a confirmed manual
    /// entry alongside the work item — against the MAIN system.
    var hoursText: String = ""

    /// Checklist order: main system first, extras after (what
    /// `SystemChecklistMenu` binds to).
    var associatedOrder: [UUID] {
        get { ([systemID] + additionalSystemIDs).compactMap { $0 } }
        set {
            systemID = newValue.first
            additionalSystemIDs = Array(newValue.dropFirst())
        }
    }

    var trimmedDescription: String {
        description.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var isValid: Bool { systemID != nil && !trimmedDescription.isEmpty }
}

/// Edit bundle the detail sheet hands back (all fields first-class truth).
struct WorkItemEdit {
    var systemID: UUID?
    /// SchemaV8 extra associations beyond the main system, tick order.
    var additionalSystemIDs: [UUID] = []
    var performedOn: Date
    var description: String
    var partNumber: String
    var qtyText: String
    var unitCostText: String
    var lineCostText: String
    var taskCode: String?

    /// Checklist order: main system first, extras after.
    var associatedOrder: [UUID] {
        get { ([systemID] + additionalSystemIDs).compactMap { $0 } }
        set {
            systemID = newValue.first
            additionalSystemIDs = Array(newValue.dropFirst())
        }
    }

    var trimmedDescription: String {
        description.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var isValid: Bool { !trimmedDescription.isEmpty }
}

/// Everything the "Show what Keelog read" panel needs (L11).
struct WhatKeelogRead {
    var headline: String
    var quote: String?
    var page: Int?
    var documentName: String?
}

/// Parse helpers shared by the add/detail sheets: the sheets keep plain
/// `String` fields and the view-model converts once, deterministically.
enum HistoryInputs {
    /// Money text → Double. "$1,234.50" and "1234.5" both parse; empty/nil
    /// text is nil (absent), unparseable text is nil too (fields resync).
    static func money(_ text: String) -> Double? {
        let cleaned = text
            .replacingOccurrences(of: "$", with: "")
            .replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        return Double(cleaned)
    }

    static func number(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        return Double(cleaned)
    }

    static func optionalText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Deterministic line-cost rule (L5: our code does the arithmetic):
    /// an explicit line cost wins; else unit × qty; else the unit cost
    /// alone when no qty was given.
    static func resolvedLineCost(
        unit: Double?, qty: Double?, explicitLine: Double?
    ) -> Double? {
        if let explicitLine { return explicitLine }
        if let unit, let qty { return unit * qty }
        return unit
    }
}
