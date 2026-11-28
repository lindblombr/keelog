import Foundation
import KeelogDomain

/// `hour_entries` table (architecture §5).
public struct HourRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    private static let columns =
        "id, vessel_id, system_id, document_id, hours, recorded_on, source, note, confirmed"

    @discardableResult
    public func insert(_ entry: HourEntry) async throws -> HourEntry {
        try await db.run(
            "INSERT INTO hour_entries(id, vessel_id, system_id, document_id, hours, recorded_on,"
                + " source, note, confirmed) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?);",
            params: [
                entry.id.uuidString, entry.vesselId.uuidString, entry.systemId.uuidString,
                entry.documentId?.uuidString,
                entry.hours, KeelogDate.formatDay(entry.recordedOn), entry.source.rawValue,
                entry.note, entry.confirmed,
            ]
        )
        return entry
    }

    @discardableResult
    public func update(_ entry: HourEntry) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE hour_entries SET vessel_id = ?, system_id = ?, document_id = ?, hours = ?,"
                + " recorded_on = ?, source = ?, note = ?, confirmed = ? WHERE id = ?;",
            params: [
                entry.vesselId.uuidString, entry.systemId.uuidString,
                entry.documentId?.uuidString, entry.hours,
                KeelogDate.formatDay(entry.recordedOn), entry.source.rawValue,
                entry.note, entry.confirmed, entry.id.uuidString,
            ]
        ) > 0
   }

    public func fetch(id: UUID) async throws -> HourEntry? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM hour_entries WHERE id = ?;",
            params: [id.uuidString]
        ).first
        return try row.map(Self.hourEntry)
    }

    /// Per-system timeline, oldest first (the Hours chart feed).
    public func timeline(vesselID: UUID, systemID: UUID) async throws -> [HourEntry] {
        let rows = try await db.rows(
            "SELECT " + Self.columns + " FROM hour_entries"
                + " WHERE vessel_id = ? AND system_id = ?"
                + " ORDER BY recorded_on ASC, hours ASC, id ASC;",
            params: [vesselID.uuidString, systemID.uuidString]
        )
        return try rows.map(Self.hourEntry)
    }

    /// SQL mirror of `KeelogDomain.HoursResolver.hours(at:systemId:)` for
    /// list views (WI-004 card): latest **confirmed** reading with
    /// `recorded_on <= date`; inclusive boundary; same-date tie goes to the
    /// larger reading (meters only move forward). `recorded_on` is stored as
    /// `YYYY-MM-DD`, so lexicographic order equals chronological order.
    public func latest(onOrBefore date: Date, systemID: UUID) async throws -> HourEntry? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM hour_entries"
                + " WHERE system_id = ? AND confirmed = 1 AND recorded_on <= ?"
                + " ORDER BY recorded_on DESC, hours DESC LIMIT 1;",
            params: [systemID.uuidString, KeelogDate.formatDay(date)]
        ).first
        return try row.map(Self.hourEntry)
    }

    /// Confirm an extracted reading (FR-5: nothing counts until tapped).
    @discardableResult
    public func setConfirmed(id: UUID, confirmed: Bool) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE hour_entries SET confirmed = ? WHERE id = ?;",
            params: [confirmed, id.uuidString]
        ) > 0
   }

    @discardableResult
    public func delete(id: UUID) async throws -> Bool {
        return try await db.runReturningChanges("DELETE FROM hour_entries WHERE id = ?;", params: [id.uuidString]) > 0
   }

    /// Document-delete policy (WI-012 bundled ticket): unconfirmed
    /// proposals of a deleted document are invoice debris and vanish;
    /// confirmed readings are meter facts and stay. Returns the number of
    /// proposal rows removed.
    @discardableResult
    public func deleteUnconfirmed(documentID: UUID) async throws -> Int {
        return try await db.runReturningChanges(
            "DELETE FROM hour_entries WHERE document_id = ? AND confirmed = 0;",
            params: [documentID.uuidString]
        )
   }

    static func hourEntry(_ row: SQLDB.Row) throws -> HourEntry {
        let rowID = row.rowID()
        return HourEntry(
            id: try row.requireUUID("id", rowID: rowID),
            vesselId: try row.requireUUID("vessel_id", rowID: rowID),
            systemId: try row.requireUUID("system_id", rowID: rowID),
            documentId: try row.optionalUUID("document_id", rowID: rowID),
            hours: try row.requireDouble("hours", rowID: rowID),
            recordedOn: try row.requireDay("recorded_on", rowID: rowID),
            source: try row.requireEnum("source", rowID: rowID, as: HourEntry.Source.self),
            note: try row.optionalText("note", rowID: rowID),
            confirmed: try row.requireBool("confirmed", rowID: rowID)
        )
    }
}

/// `maintenance_items` table (architecture §5).
public struct MaintenanceRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    private static let columns =
        "id, vessel_id, system_id, title, detail, task_code, part_numbers,"
            + " interval_months, interval_hours, due_month, warn_days, baseline_date,"
            + " baseline_hours, snoozed_until, basis, state, provenance, enabled"

    @discardableResult
    public func insert(_ item: MaintenanceItem) async throws -> MaintenanceItem {
        try await db.run(
            "INSERT INTO maintenance_items(id, vessel_id, system_id, title, detail, task_code,"
                + " part_numbers, interval_months, interval_hours, due_month, warn_days,"
                + " baseline_date, baseline_hours, snoozed_until, basis, state, provenance, enabled)"
                + " VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
            params: [item.id.uuidString] + (try Self.bind(item))
        )
        return item
    }

    @discardableResult
    public func update(_ item: MaintenanceItem) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE maintenance_items SET vessel_id = ?, system_id = ?, title = ?, detail = ?,"
                + " task_code = ?, part_numbers = ?, interval_months = ?, interval_hours = ?,"
                + " due_month = ?, warn_days = ?, baseline_date = ?, baseline_hours = ?,"
                + " snoozed_until = ?, basis = ?, state = ?, provenance = ?, enabled = ? WHERE id = ?;",
            params: try Self.bind(item) + [item.id.uuidString]
        ) > 0
   }

    public func fetch(id: UUID) async throws -> MaintenanceItem? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM maintenance_items WHERE id = ?;",
            params: [id.uuidString]
        ).first
        return try row.map(Self.maintenanceItem)
    }

    /// Scheduler feed: all confirmed+enabled items for a vessel by default;
    /// pass `state: nil, enabledOnly: false` to see the whole review board.
    public func list(
        vesselID: UUID,
        state: MaintenanceItem.State? = .confirmed,
        enabledOnly: Bool = true
    ) async throws -> [MaintenanceItem] {
        var sql = "SELECT " + Self.columns + " FROM maintenance_items WHERE vessel_id = ?"
        var params: [any SQLParameter] = [vesselID.uuidString]
        if let state {
            sql += " AND state = ?"
            params.append(state.rawValue)
        }
        if enabledOnly {
            sql += " AND enabled = 1"
        }
        sql += " ORDER BY title ASC, id ASC;"
        let rows = try await db.rows(sql, params: params)
        return try rows.map(Self.maintenanceItem)
    }

    @discardableResult
    public func setEnabled(id: UUID, enabled: Bool) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE maintenance_items SET enabled = ? WHERE id = ?;",
            params: [enabled, id.uuidString]
        ) > 0
   }

    /// Repo delete for a schedule item. `matches` rows are child rows of
    /// the item (`maintenance_item_id NOT NULL REFERENCES
    /// maintenance_items(id)`, `foreign_keys=ON` immediate), so they go
    /// FIRST — same order DocumentRepo's cascade established. Logged
    /// work is untouched: `work_items` never references the item, and
    /// the hours you recorded reference systems, not plans.
    /// Single transaction; false when the item row is gone.
    @discardableResult
    public func delete(id: UUID) async throws -> Bool {
        try await db.transaction { db in
            _ = try await db.runReturningChanges(
                "DELETE FROM matches WHERE maintenance_item_id = ?;",
                params: [id.uuidString]
            )
            return try await db.runReturningChanges(
                "DELETE FROM maintenance_items WHERE id = ?;",
                params: [id.uuidString]
            ) > 0
        }
   }

    /// Params **without** the id: insert prepends it, update appends it.
    private static func bind(_ item: MaintenanceItem) throws -> [any SQLParameter] {
        [
            item.vesselId.uuidString, item.systemId?.uuidString,
            item.title, item.detail, item.taskCode,
            try StoredJSON.encodeStringArray(item.partNumbers),
            item.intervalMonths, item.intervalHours, item.dueMonth, item.warnDays,
            item.baselineDate.map(KeelogDate.formatDay), item.baselineHours,
            item.snoozedUntil.map(KeelogDate.formatDay),
            item.basis.rawValue, item.state.rawValue,
            try StoredJSON.encodeProvenance(item.provenance),
            item.enabled,
        ]
    }

    static func maintenanceItem(_ row: SQLDB.Row) throws -> MaintenanceItem {
        let rowID = row.rowID()
        return MaintenanceItem(
            id: try row.requireUUID("id", rowID: rowID),
            vesselId: try row.requireUUID("vessel_id", rowID: rowID),
            systemId: try row.optionalUUID("system_id", rowID: rowID),
            title: try row.requireText("title", rowID: rowID),
            detail: try row.optionalText("detail", rowID: rowID),
            taskCode: try row.optionalText("task_code", rowID: rowID),
            partNumbers: try row.optionalStringArray("part_numbers", rowID: rowID),
            intervalMonths: try row.optionalInt("interval_months", rowID: rowID),
            intervalHours: try row.optionalDouble("interval_hours", rowID: rowID),
            dueMonth: try row.optionalInt("due_month", rowID: rowID),
            warnDays: try row.requireInt("warn_days", rowID: rowID),
            baselineDate: try row.optionalDay("baseline_date", rowID: rowID),
            baselineHours: try row.optionalDouble("baseline_hours", rowID: rowID),
            snoozedUntil: try row.optionalDay("snoozed_until", rowID: rowID),
            basis: try row.requireEnum("basis", rowID: rowID, as: MaintenanceItem.Basis.self),
            state: try row.requireEnum("state", rowID: rowID, as: MaintenanceItem.State.self),
            provenance: try row.optionalProvenance("provenance", rowID: rowID),
            enabled: try row.requireBool("enabled", rowID: rowID)
        )
    }
}
