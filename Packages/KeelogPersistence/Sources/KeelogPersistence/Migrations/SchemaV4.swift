import Foundation

/// Schema v4 — WI-014 wave (trust screen).
///
/// One additive step: `provider_call_log`, the rolling record behind the
/// "What Keelog sends" screen (design FR-8: the owner can see what left
/// their Mac). Rolling means BOTH a time horizon and a size cap —
/// `CallLogRepo` prunes rows older than 30 days on every write.
///
/// Secrets are NEVER stored here (CONTEXT rule 5): the table holds
/// summaries only — a static line standing in for the instructions sent,
/// counts and sizes standing in for the content — and every string column
/// additionally passes through `SecretRedaction` at the write boundary
/// (`CallLogRepo.record`), so even a mis-built summary can't persist a
/// secret. Like `snoozed_until` (SchemaV3 precedent), this is
/// storage-local: the JSON interchange v1 does NOT carry it.
public enum SchemaV4 {
    public static let statements: [String] = [
        #"""
        CREATE TABLE provider_call_log(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          called_at TEXT NOT NULL,             -- ISO-8601 UTC (§5 convention)
          helper TEXT NOT NULL,                -- endpoint label (non-secret)
          purpose TEXT NOT NULL,               -- plain-language "Reading an invoice"…
          system_summary TEXT NOT NULL,        -- summary line, never the raw instructions
          user_summary TEXT NOT NULL,          -- counts/sizes standing in for content
          attachment_count INTEGER NOT NULL DEFAULT 0,
          estimated_cost_usd REAL              -- null = can't honestly estimate
        );
        """#,
        #"CREATE INDEX provider_call_log_called_at ON provider_call_log(called_at);"#,
    ]

    public static let migration = Migration(
        version: 4,
        name: "schema-v4",
        statements: statements
    )
}
