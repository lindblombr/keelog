import Foundation
import KeelogDomain

/// Executes an already-validated ``ImportPlan``. Lives in its own actor so
/// the write counter (including the test fault-injection seam) can mutate
/// under strict concurrency without `@unchecked` hacks, and so every write
/// of the logical unit funnels through exactly one `SQLDB.transaction` body
/// (WI-003 discipline — all-or-nothing per docs/05 §6 "failure = zero
/// partial state").
actor ImportCommitExecutor {
    private let db: SQLDB
    private let store: DocumentStore
    private let faultAfterWrites: Int?
    private var writes = 0

    init(db: SQLDB, store: DocumentStore, faultAfterWrites: Int?) {
        self.db = db
        self.store = store
        self.faultAfterWrites = faultAfterWrites
    }

    /// Wipe order matters: `foreign_keys=ON` and the §5 DDL declares no
    /// `ON DELETE CASCADE`, so children leave before parents. Stored files
    /// are never touched here (§6 replace mode: "documents with matching
    /// sha256 keep storage files"; content-addressed rows re-inserted with
    /// the same sha point at the same bytes).
    private static let wipeStatements: [String] = [
        "DELETE FROM matches WHERE maintenance_item_id IN (SELECT id FROM maintenance_items WHERE vessel_id = ?)"
            + " OR work_item_id IN (SELECT id FROM work_items WHERE vessel_id = ?);",
        "DELETE FROM invoices WHERE document_id IN (SELECT id FROM documents WHERE vessel_id = ?);",
        "DELETE FROM work_items WHERE vessel_id = ?;",
        "DELETE FROM hour_entries WHERE vessel_id = ?;",
        "DELETE FROM parts_index WHERE vessel_id = ?;",
        "DELETE FROM maintenance_items WHERE vessel_id = ?;",
        "DELETE FROM documents WHERE vessel_id = ?;",
        "DELETE FROM systems WHERE vessel_id = ?;",
        "DELETE FROM vessels WHERE id = ?;",
    ]

    /// Unknown task codes become user-defined custom codes (§6 "never
    /// dropped"); known codes hit `ON CONFLICT DO NOTHING` and keep their
    /// taxonomy labels.
    private static let ensureTaskCodeSQL =
        "INSERT INTO task_codes(code, label, grp, builtin) VALUES(?, ?, NULL, 0)"
            + " ON CONFLICT(code) DO NOTHING;"

    func run(_ prepared: PreparedImport, baseReport: ImportReport) async throws -> ImportReport {
        let counts: [ImportEntity: Int] = try await db.transaction { tx in
            var counts: [ImportEntity: Int] = [:]
            func add(_ entity: ImportEntity) { counts[entity, default: 0] += 1 }

            for vesselID in prepared.replacedVesselIDs {
                try await Self.wipe(vesselID: vesselID, on: tx)
            }
            for code in prepared.taskCodes {
                try await tx.run(Self.ensureTaskCodeSQL, params: [code, code])
            }

            for record in prepared.vessels where record.decision == .insert {
                try await self.gate()
                try await VesselRepo(db: tx).insert(record.value)
                add(.vessels)
            }
            for record in prepared.systems where record.decision == .insert {
                try await self.gate()
                try await SystemRepo(db: tx).insert(record.value)
                add(.systems)
            }
            for record in prepared.documents where record.decision == .insert {
                try await self.gate()
                try await DocumentRepo(db: tx).insert(record.document)
                add(.documents)
                if let invoice = record.invoice {
                    try await self.gate()
                    try await InvoiceRepo(db: tx).upsert(invoice)
                    add(.invoices)
                }
            }
            for record in prepared.workItems where record.decision == .insert {
                try await self.gate()
                try await WorkItemRepo(db: tx).insert(record.value)
                add(.workItems)
            }
            for record in prepared.hourEntries where record.decision == .insert {
                try await self.gate()
                try await HourRepo(db: tx).insert(record.value)
                add(.hourEntries)
            }
            for record in prepared.maintenanceItems where record.decision == .insert {
                try await self.gate()
                try await MaintenanceRepo(db: tx).insert(record.value)
                add(.maintenanceItems)
            }
            for record in prepared.partsIndex where record.decision == .insert {
                try await self.gate()
                try await PartsRepo(db: tx).insert(record.value)
                add(.partsIndex)
            }
            for record in prepared.matches where record.decision == .insert {
                try await self.gate()
                try await MatchRepo(db: tx).upsert(record.value)
                add(.matches)
            }
            return counts
        }

        // The database is the commitment. Stored files land only after the
        // commit succeeded, so a rolled-back import leaves no files behind;
        // a file write that fails afterwards degrades the document to
        // metadata-only (docs/05 §6) and is reported, never fatal.
        var report = baseReport
        report.inserted = counts
        for record in prepared.documents where record.decision == .insert {
            guard let bytes = record.fileBytes else { continue }
            do {
                _ = try await store.ingest(
                    data: bytes,
                    filename: record.document.filename,
                    mimeHint: record.document.mime
                )
            } catch {
                report.fileErrors.append(
                    "Could not store the file for document " + interchangeID(record.id) + ": "
                        + String(describing: error)
                )
            }
        }
        return report
    }

    /// One entity write through the fault-injection seam.
    private func gate() throws {
        guard let limit = faultAfterWrites else { return }
        writes += 1
        if writes > limit {
            throw ImportDebugFault(afterWrites: limit)
        }
    }

    private static func wipe(vesselID: UUID, on db: SQLDB) async throws {
        let bind = vesselID.uuidString
        try await db.run(wipeStatements[0], params: [bind, bind])
        for sql in wipeStatements.dropFirst() {
            try await db.run(sql, params: [bind])
        }
    }
}
