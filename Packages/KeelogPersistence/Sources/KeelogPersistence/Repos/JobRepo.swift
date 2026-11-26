import Foundation
import KeelogDomain

/// `jobs` table (architecture §5/§11). Enqueue is idempotent per
/// (kind, documentId) while a job with that pair is non-terminal; the
/// documentId lives in the payload JSON (`jobs` has no document_id column —
/// matching is done by decoding candidate payloads, no SQL JSON functions
/// needed).
public struct JobRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    private static let columns =
        "id, vessel_id, kind, state, progress_done, progress_total, detail, error,"
            + " payload, created_at, updated_at"

    /// §11: `queued|running|paused` are resumable; anything else is terminal.
    private static let nonTerminalStates = "'queued', 'running', 'paused'"

    /// Idempotent enqueue (architecture §11 "Enqueue idempotent per (kind,
    /// documentId) while non-terminal"): when a non-terminal job of `kind`
    /// already carries the same payload `documentId`, the existing row is
    /// returned unchanged. `documentId == nil` disables the dedupe check
    /// (e.g. scheduleLookup runs that are not tied to one document).
    @discardableResult
    public func enqueue(
        kind: JobRecord.Kind,
        payload: String,
        vesselId: UUID? = nil,
        documentId: UUID? = nil,
        now: Date = Date()
    ) async throws -> JobRecord {
        try await db.transaction { db in
            if let documentId {
                let rows = try await db.rows(
                    "SELECT " + Self.columns + " FROM jobs"
                        + " WHERE kind = ? AND state IN (" + Self.nonTerminalStates + ")"
                        + " ORDER BY created_at ASC, id ASC;",
                    params: [kind.rawValue]
                )
                for row in rows {
                    let rawPayload = try row.requireText("payload", rowID: row.rowID())
                    if Self.documentId(inPayload: rawPayload) == documentId.uuidString {
                        return try Self.jobRecord(row)
                    }
                }
            }
            let job = JobRecord(
                vesselId: vesselId,
                kind: kind,
                state: .queued,
                payload: payload,
                createdAt: now,
                updatedAt: now
            )
            try await db.run(
                "INSERT INTO jobs(id, vessel_id, kind, state, progress_done, progress_total,"
                    + " detail, error, payload, created_at, updated_at)"
                    + " VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
                params: [
                    job.id.uuidString, job.vesselId?.uuidString, job.kind.rawValue,
                    job.state.rawValue, job.progressDone, job.progressTotal,
                    job.detail, job.error, job.payload,
                    KeelogDate.formatDateTime(job.createdAt),
                    KeelogDate.formatDateTime(job.updatedAt),
                ]
            )
            return job
        }
    }

    /// Full-row write for the JobQueue actor (progress/state/detail/error in
    /// one shot). False when the row is gone (cancelled + purged).
    @discardableResult
    public func update(_ job: JobRecord) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE jobs SET vessel_id = ?, kind = ?, state = ?, progress_done = ?,"
                + " progress_total = ?, detail = ?, error = ?, payload = ?, created_at = ?,"
                + " updated_at = ? WHERE id = ?;",
            params: [
                job.vesselId?.uuidString, job.kind.rawValue, job.state.rawValue,
                job.progressDone, job.progressTotal, job.detail, job.error, job.payload,
                KeelogDate.formatDateTime(job.createdAt),
                KeelogDate.formatDateTime(job.updatedAt),
                job.id.uuidString,
            ]
        ) > 0
   }

    public func fetch(id: UUID) async throws -> JobRecord? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM jobs WHERE id = ?;",
            params: [id.uuidString]
        ).first
        return try row.map(Self.jobRecord)
    }

    /// Jobs panel feed: active jobs newest-first by default.
    public func list(includeFinished: Bool = false) async throws -> [JobRecord] {
        var sql = "SELECT " + Self.columns + " FROM jobs"
        if !includeFinished {
            sql += " WHERE state IN (" + Self.nonTerminalStates + ")"
        }
        sql += " ORDER BY created_at DESC, id ASC;"
        let rows = try await db.rows(sql)
        return try rows.map(Self.jobRecord)
    }

    /// State flip with stamped `updated_at` (clock injectable per §16).
    @discardableResult
    public func setState(
        id: UUID,
        state: JobRecord.State,
        now: Date = Date()
    ) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE jobs SET state = ?, updated_at = ? WHERE id = ?;",
            params: [state.rawValue, KeelogDate.formatDateTime(now), id.uuidString]
        ) > 0
   }

    /// Progress + optional detail line for the Jobs panel.
    @discardableResult
    public func setProgress(
        id: UUID,
        done: Int,
        total: Int,
        detail: String? = nil,
        now: Date = Date()
    ) async throws -> Bool {
        return try await db.runReturningChanges(
            "UPDATE jobs SET progress_done = ?, progress_total = ?, detail = ?,"
                + " updated_at = ? WHERE id = ?;",
            params: [done, total, detail, KeelogDate.formatDateTime(now), id.uuidString]
        ) > 0
   }

    /// §11 resume-on-launch: every `running` row becomes `queued` again
    /// (the JobQueue actor re-dispatches with the payload's checkpoint).
    /// Returns how many rows were requeued.
    @discardableResult
    public func requeueRunningOnLaunch(now: Date = Date()) async throws -> Int {
        return try await db.runReturningChanges(
            "UPDATE jobs SET state = 'queued', updated_at = ? WHERE state = 'running';",
            params: [KeelogDate.formatDateTime(now)]
        )
   }

    @discardableResult
    public func delete(id: UUID) async throws -> Bool {
        return try await db.runReturningChanges("DELETE FROM jobs WHERE id = ?;", params: [id.uuidString]) > 0
   }

    /// Payload `"documentId"` probe. Payloads are our own job-params JSON
    /// (§11); a non-JSON object payload simply never matches.
    static func documentId(inPayload payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any]
        else { return nil }
        return dict["documentId"] as? String
    }

    static func jobRecord(_ row: SQLDB.Row) throws -> JobRecord {
        let rowID = row.rowID()
        return JobRecord(
            id: try row.requireUUID("id", rowID: rowID),
            vesselId: try row.optionalUUID("vessel_id", rowID: rowID),
            kind: try row.requireEnum("kind", rowID: rowID, as: JobRecord.Kind.self),
            state: try row.requireEnum("state", rowID: rowID, as: JobRecord.State.self),
            progressDone: try row.requireInt("progress_done", rowID: rowID),
            progressTotal: try row.requireInt("progress_total", rowID: rowID),
            detail: try row.optionalText("detail", rowID: rowID),
            error: try row.optionalText("error", rowID: rowID),
            payload: try row.requireText("payload", rowID: rowID),
            createdAt: try row.requireDateTime("created_at", rowID: rowID),
            updatedAt: try row.requireDateTime("updated_at", rowID: rowID)
        )
    }
}
