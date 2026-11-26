import Foundation
import KeelogKeychain

/// The rolling call log behind "What Keelog sends" (WI-014, design FR-8).
///
/// Rules the card pins down, enforced HERE rather than trusting callers:
/// * content lives at most 30 days — every `record` prunes older rows
///   (and a hard size cap keeps the table small no matter the clock);
/// * secrets are structurally impossible — callers pass summaries, not
///   payloads — AND redaction is applied defensively to every string on
///   the way in (CONTEXT rule 5 belt-and-braces);
/// * this table is storage-local: interchange v1 does not carry it.
public struct CallLogRepo: Sendable {
    /// One rolling log row (see `SchemaV4`).
    public struct Entry: Sendable, Equatable {
        public var id: Int64
        public var calledAt: Date
        public var helper: String
        public var purpose: String
        public var systemSummary: String
        public var userSummary: String
        public var attachmentCount: Int
        public var estimatedCostUSD: Double?

        public init(
            id: Int64 = -1,
            calledAt: Date = Date(),
            helper: String,
            purpose: String,
            systemSummary: String,
            userSummary: String,
            attachmentCount: Int,
            estimatedCostUSD: Double?
        ) {
            self.id = id
            self.calledAt = calledAt
            self.helper = helper
            self.purpose = purpose
            self.systemSummary = systemSummary
            self.userSummary = userSummary
            self.attachmentCount = attachmentCount
            self.estimatedCostUSD = estimatedCostUSD
        }
    }

    /// What the disclosure screen states as totals over its horizon.
    public struct Stats: Sendable, Equatable {
        public var calls: Int
        public var attachments: Int
        public var estimatedCostUSD: Double?   // nil ⇒ nothing priced yet

        public init(calls: Int, attachments: Int, estimatedCostUSD: Double?) {
            self.calls = calls
            self.attachments = attachments
            self.estimatedCostUSD = estimatedCostUSD
        }
    }

    public static let horizonDays = 30
    public static let sizeCap = 100

    private let db: SQLDB
    private let redaction: SecretRedaction

    public init(db: SQLDB, redaction: SecretRedaction = .shared) {
        self.db = db
        self.redaction = redaction
    }

    /// Store one summary row, then prune. Redaction happens on the way in,
    /// so a summary that accidentally embeds a registered secret persists
    /// only as `[REDACTED]`.
    public func record(_ entry: Entry) async throws {
        let helper = redaction.redact(entry.helper)
        let purpose = redaction.redact(entry.purpose)
        let systemSummary = redaction.redact(entry.systemSummary)
        let userSummary = redaction.redact(entry.userSummary)
        let cutoff = KeelogDate.formatDateTime(
            entry.calledAt.addingTimeInterval(-Double(Self.horizonDays) * 86_400)
        )
        try await db.run(
            """
            INSERT INTO provider_call_log(
              called_at, helper, purpose, system_summary, user_summary,
              attachment_count, estimated_cost_usd)
            VALUES(?, ?, ?, ?, ?, ?, ?);
            """,
            params: [
                KeelogDate.formatDateTime(entry.calledAt), helper, purpose,
                systemSummary, userSummary, entry.attachmentCount,
                entry.estimatedCostUSD,
            ]
        )
        try await db.run(
            "DELETE FROM provider_call_log WHERE called_at < ?;",
            params: [cutoff]
        )
        try await db.run(
            """
            DELETE FROM provider_call_log WHERE id NOT IN (
              SELECT id FROM provider_call_log ORDER BY id DESC LIMIT ?);
            """,
            params: [Self.sizeCap]
        )
    }

    /// Newest first, capped — the disclosure screen reads `recent(limit: 3)`.
    public func recent(limit: Int) async throws -> [Entry] {
        let rows = try await db.rows(
            """
            SELECT id, called_at, helper, purpose, system_summary, user_summary,
                   attachment_count, estimated_cost_usd
            FROM provider_call_log ORDER BY id DESC LIMIT ?;
            """,
            params: [limit]
        )
        return try rows.map { row in
            let id = try row.requireInt("id", rowID: row.rowID())
            return Entry(
                id: Int64(id),
                calledAt: try row.requireDateTime("called_at", rowID: row.rowID()),
                helper: try row.requireText("helper", rowID: row.rowID()),
                purpose: try row.requireText("purpose", rowID: row.rowID()),
                systemSummary: try row.requireText("system_summary", rowID: row.rowID()),
                userSummary: try row.requireText("user_summary", rowID: row.rowID()),
                attachmentCount: try row.requireInt("attachment_count", rowID: row.rowID()),
                estimatedCostUSD: try row.optionalDouble("estimated_cost_usd", rowID: row.rowID())
            )
        }
    }

    /// Totals across everything the log still holds (≤ 30 days by rule).
    public func stats() async throws -> Stats {
        let row = try await db.rows(
            """
            SELECT COUNT(*) AS calls, COALESCE(SUM(attachment_count), 0) AS docs,
                   SUM(estimated_cost_usd) AS cost
            FROM provider_call_log;
            """
        ).first
        return Stats(
            calls: row?["calls"]?.intValue.map(Int.init) ?? 0,
            attachments: row?["docs"]?.intValue.map(Int.init) ?? 0,
            estimatedCostUSD: row?["cost"]?.doubleValue
        )
    }
}
