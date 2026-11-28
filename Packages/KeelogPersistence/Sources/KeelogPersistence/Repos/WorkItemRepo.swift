import Foundation
import KeelogDomain

/// Filter bundle for `WorkItemRepo.list` (WI-004 card: vessel / system /
/// date range / taskCode / state / free-text).
public struct WorkItemQuery: Sendable, Equatable {
    public var vesselId: UUID?
    /// SchemaV8: matches rows whose PRIMARY system **or** any
    /// `work_item_systems` association equals this id (a clubbed
    /// Port+Starboard row is found by either engine).
    public var systemId: UUID?
    /// Inclusive `performed_on` lower bound (day granularity).
    public var performedFrom: Date?
    /// Inclusive `performed_on` upper bound (day granularity).
    public var performedThrough: Date?
    public var taskCode: String?
    public var state: WorkItem.State?
    /// Case-insensitive substring of `description` (ASCII-only NOCASE, as
    /// SQLite spells it).
    public var freeText: String?
    /// Bookkeeping lines (`is_maintenance = 0`) are excluded unless true.
    public var includeNonMaintenance: Bool = false

    public init(
        vesselId: UUID? = nil,
        systemId: UUID? = nil,
        performedFrom: Date? = nil,
        performedThrough: Date? = nil,
        taskCode: String? = nil,
        state: WorkItem.State? = nil,
        freeText: String? = nil,
        includeNonMaintenance: Bool = false
    ) {
        self.vesselId = vesselId
        self.systemId = systemId
        self.performedFrom = performedFrom
        self.performedThrough = performedThrough
        self.taskCode = taskCode
        self.state = state
        self.freeText = freeText
        self.includeNonMaintenance = includeNonMaintenance
    }
}

/// `work_items` table (architecture §5) + the SchemaV8 `work_item_systems`
/// join table. The only writer of draft rows the extraction pipeline
/// produces; lifecycle transitions stay legal via `KeelogDomain.Lifecycle`
/// (callers check; storage does not police them).
///
/// SchemaV8 multi-system discipline: `work_items.system_id` remains the
/// PRIMARY/display system; the full association set (primary included)
/// lives in `work_item_systems` and lands on `WorkItem.additionalSystemIds`
/// (storage-local — the extra ids, primary excluded) on every fetch.
public struct WorkItemRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    private static let columns =
        "id, vessel_id, system_id, document_id, performed_on, description, part_number,"
            + " qty, unit_cost, line_cost, task_code, state, is_maintenance, source,"
            + " provenance, created_at, updated_at"

    private static let insertSQL =
        "INSERT INTO work_items(id, vessel_id, system_id, document_id, performed_on,"
            + " description, part_number, qty, unit_cost, line_cost, task_code, state,"
            + " is_maintenance, source, provenance, created_at, updated_at)"
            + " VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"

    /// Join-table write path: the FULL association set (primary first,
    /// extras after, deduped by `associatedSystemIds`). OR IGNORE keeps a
    /// hand-edited duplicate from ever colliding with the composite PK.
    private static let joinInsertSQL =
        "INSERT OR IGNORE INTO work_item_systems(work_item_id, system_id) VALUES(?, ?);"

    /// Chunked `IN (…)` page size (SQLite variable limits; vessel-scale
    /// lists stay far below it anyway).
    private static let joinReadChunk = 500

    @discardableResult
    public func insert(_ item: WorkItem) async throws -> WorkItem {
        try await db.transaction { db in
            try await db.run(Self.insertSQL, params: [item.id.uuidString] + (try Self.bind(item)))
            try await Self.writeJoins(item, db: db)
        }
        return item
    }

    /// Batch insert inside ONE transaction (extraction drafts; also the
    /// actor-reentrancy discipline WI-003 mandates: a logical unit's writes
    /// share one transaction body). Returns the inserted count.
    @discardableResult
    public func insertBatch(_ items: [WorkItem]) async throws -> Int {
        try await db.transaction { db in
            for item in items {
                try await db.run(Self.insertSQL, params: [item.id.uuidString] + (try Self.bind(item)))
                try await Self.writeJoins(item, db: db)
            }
            return items.count
        }
    }

    @discardableResult
    public func update(_ item: WorkItem) async throws -> Bool {
        return try await db.transaction { db in
            let changed = try await db.runReturningChanges(
                "UPDATE work_items SET vessel_id = ?, system_id = ?, document_id = ?,"
                    + " performed_on = ?, description = ?, part_number = ?, qty = ?, unit_cost = ?,"
                    + " line_cost = ?, task_code = ?, state = ?, is_maintenance = ?, source = ?,"
                    + " provenance = ?, created_at = ?, updated_at = ? WHERE id = ?;",
                params: try Self.bind(item) + [item.id.uuidString]
            ) > 0
            // Join rows are rewritten wholesale inside the same
            // transaction (only when the row exists — a no-such-id
            // UPDATE must not plant FK-violating joins): the
            // association set is `item`'s, and a failed UPDATE never
            // leaves orphan joins behind.
            if changed {
                try await db.runReturningChanges(
                    "DELETE FROM work_item_systems WHERE work_item_id = ?;",
                    params: [item.id.uuidString]
                )
                try await Self.writeJoins(item, db: db)
            }
            return changed
        }
    }

    public func fetch(id: UUID) async throws -> WorkItem? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM work_items WHERE id = ?;",
            params: [id.uuidString]
        ).first
        guard let item = try row.map(Self.workItem) else { return nil }
        return try await withJoins([item]).first
    }

    /// Filtered list, most recent work first. SQL text is assembled from
    /// static fragments only (bind discipline, WI-003 audit).
    public func list(_ query: WorkItemQuery = WorkItemQuery()) async throws -> [WorkItem] {
        var sql = "SELECT " + Self.columns + " FROM work_items WHERE 1 = 1"
        var params: [any SQLParameter] = []
        if let vesselId = query.vesselId {
            sql += " AND vessel_id = ?"
            params.append(vesselId.uuidString)
        }
        if let systemId = query.systemId {
            // SchemaV8: the filter matches the PRIMARY system OR any
            // join-table association (one bound value twice; static
            // fragments only — no interpolation).
            sql += " AND (system_id = ? OR id IN"
                + " (SELECT work_item_id FROM work_item_systems WHERE system_id = ?))"
            params.append(systemId.uuidString)
            params.append(systemId.uuidString)
        }
        if let from = query.performedFrom {
            sql += " AND performed_on >= ?"
            params.append(KeelogDate.formatDay(from))
        }
        if let through = query.performedThrough {
            sql += " AND performed_on <= ?"
            params.append(KeelogDate.formatDay(through))
        }
        if let taskCode = query.taskCode {
            sql += " AND task_code = ?"
            params.append(taskCode)
        }
        if let state = query.state {
            sql += " AND state = ?"
            params.append(state.rawValue)
        }
        if let freeText = query.freeText {
            sql += " AND description LIKE '%' || ? || '%' COLLATE NOCASE"
            params.append(freeText)
        }
        if !query.includeNonMaintenance {
            sql += " AND is_maintenance = 1"
        }
        sql += " ORDER BY performed_on DESC, id ASC;"
        let rows = try await db.rows(sql, params: params)
        return try await withJoins(rows.map(Self.workItem))
    }

    public func list(documentID: UUID) async throws -> [WorkItem] {
        let rows = try await db.rows(
            "SELECT " + Self.columns + " FROM work_items WHERE document_id = ?"
                + " ORDER BY performed_on DESC, id ASC;",
            params: [documentID.uuidString]
        )
        return try await withJoins(rows.map(Self.workItem))
    }

    /// Σ `line_cost` per vessel. Non-maintenance (bookkeeping) lines are
    /// excluded unless asked for, and rows parked in `rejected` /
    /// `excludedBookkeeping` / `pendingEstimate` never count toward totals
    /// ("estimates never count as maintenance spend" — design L2,
    /// orchestrator ruling 2026-11-26 folded into WI-010).
    /// SchemaV8 cost honesty: the join table NEVER enters this sum — one
    /// logged row counts once, however many systems it covers.
    public func totalCost(vesselID: UUID, includeNonMaintenance: Bool = false) async throws -> Double {
        var sql = "SELECT COALESCE(SUM(line_cost), 0) FROM work_items"
            + " WHERE vessel_id = ? AND state NOT IN ('rejected', 'excludedBookkeeping', 'pendingEstimate')"
        if !includeNonMaintenance {
            sql += " AND is_maintenance = 1"
        }
        sql += ";"
        let value = try await db.scalar(sql, vesselID.uuidString)
        return value?.doubleValue ?? 0
    }

    /// Estimate lines awaiting confirmation (design L2 flow).
    public func pendingEstimates(vesselID: UUID? = nil) async throws -> [WorkItem] {
        var sql = "SELECT " + Self.columns + " FROM work_items WHERE state = 'pendingEstimate'"
        var params: [any SQLParameter] = []
        if let vesselID {
            sql += " AND vessel_id = ?"
            params.append(vesselID.uuidString)
        }
        sql += " ORDER BY created_at DESC, id ASC;"
        let rows = try await db.rows(sql, params: params)
        return try await withJoins(rows.map(Self.workItem))
    }

    /// Delete-by-document (re-run of an extraction drops its drafts first).
    /// Returns the deleted count.
    @discardableResult
    public func delete(documentID: UUID) async throws -> Int {
        return try await db.runReturningChanges(
            "DELETE FROM work_items WHERE document_id = ?;",
            params: [documentID.uuidString]
        )
   }

    @discardableResult
    public func delete(id: UUID) async throws -> Bool {
        return try await db.runReturningChanges("DELETE FROM work_items WHERE id = ?;", params: [id.uuidString]) > 0
   }

    /// Write the row's full association set (primary first, extras after
    /// — deduped inside `associatedSystemIds`) into the join table.
    private static func writeJoins(_ item: WorkItem, db: SQLDB) async throws {
        for systemID in item.associatedSystemIds {
            try await db.run(
                joinInsertSQL,
                params: [item.id.uuidString, systemID.uuidString]
            )
        }
    }

    /// Attach join-table extras to freshly read rows: one batched
    /// `WHERE work_item_id IN (…)` SELECT per ≤ `joinReadChunk` rows
    /// (vessel-scale lists — the WI-004 no-per-row-queries discipline).
    private func withJoins(_ items: [WorkItem]) async throws -> [WorkItem] {
        guard !items.isEmpty else { return items }
        var extras: [UUID: [UUID]] = [:]
        for chunk in stride(from: 0, to: items.count, by: Self.joinReadChunk).map({
            Array(items[$0..<min($0 + Self.joinReadChunk, items.count)])
        }) {
            let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
            let rows = try await db.rows(
                "SELECT work_item_id, system_id FROM work_item_systems"
                    + " WHERE work_item_id IN (" + placeholders + ")"
                    + " ORDER BY work_item_id, system_id;",
                params: chunk.map { $0.id.uuidString }
            )
            for row in rows {
                let rowID = row.rowID()
                let workID = try row.requireUUID("work_item_id", rowID: rowID)
                let systemID = try row.requireUUID("system_id", rowID: rowID)
                extras[workID, default: []].append(systemID)
            }
        }
        return items.map { item in
            var updated = item
            // The join table stores the FULL set (primary included);
            // the storage-local field carries only the extras.
            updated.additionalSystemIds = (extras[item.id] ?? [])
                .filter { $0 != item.systemId }
            return updated
        }
    }

    /// Column-order params for the shared INSERT/UPDATE bodies **without**
    /// the id: insert prepends it, update appends it (WHERE id = ?).
    private static func bind(_ item: WorkItem) throws -> [any SQLParameter] {
        [
            item.vesselId.uuidString, item.systemId?.uuidString,
            item.documentId?.uuidString, KeelogDate.formatDay(item.performedOn),
            item.description, item.partNumber, item.qty, item.unitCost, item.lineCost,
            item.taskCode, item.state.rawValue, item.isMaintenance, item.source.rawValue,
            try StoredJSON.encodeProvenance(item.provenance),
            KeelogDate.formatDateTime(item.createdAt),
            KeelogDate.formatDateTime(item.updatedAt),
        ]
    }

    static func workItem(_ row: SQLDB.Row) throws -> WorkItem {
        let rowID = row.rowID()
        return WorkItem(
            id: try row.requireUUID("id", rowID: rowID),
            vesselId: try row.requireUUID("vessel_id", rowID: rowID),
            systemId: try row.optionalUUID("system_id", rowID: rowID),
            documentId: try row.optionalUUID("document_id", rowID: rowID),
            performedOn: try row.requireDay("performed_on", rowID: rowID),
            description: try row.requireText("description", rowID: rowID),
            partNumber: try row.optionalText("part_number", rowID: rowID),
            qty: try row.optionalDouble("qty", rowID: rowID),
            unitCost: try row.optionalDouble("unit_cost", rowID: rowID),
            lineCost: try row.optionalDouble("line_cost", rowID: rowID),
            taskCode: try row.optionalText("task_code", rowID: rowID),
            state: try row.requireEnum("state", rowID: rowID, as: WorkItem.State.self),
            isMaintenance: try row.requireBool("is_maintenance", rowID: rowID),
            source: try row.requireEnum("source", rowID: rowID, as: WorkItem.Source.self),
            provenance: try row.optionalProvenance("provenance", rowID: rowID),
            createdAt: try row.requireDateTime("created_at", rowID: rowID),
            updatedAt: try row.requireDateTime("updated_at", rowID: rowID)
        )
    }
}
