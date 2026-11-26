import Foundation

/// Schema v2 — WI-012 wave (orchestrator ruling, ENV-NOTES 2026-11-26).
///
/// Two additive steps:
/// 1. `hour_entries.document_id` — the nullable provenance link the WI-009
///    report flagged as a schema gap. Extracted hour proposals carry their
///    source document so the Hours view batches proposals by the link
///    (never filename parsing), and "unconfirmed proposals of a deleted
///    document vanish" becomes implementable. SQLite `ALTER TABLE … ADD
///    COLUMN … REFERENCES` is legal with a NULL default; FK enforcement
///    (`foreign_keys=ON`) only rejects *new* non-NULL values without a
///    target, so existing rows are untouched.
/// 2. `learned_chunks` — the per-chunk completion ledger of the
///    `manualLearn` job (architecture §7/§11 resume-from-checkpoint). The
///    ledger is what makes cancel/quit/resume produce no duplicate drafts:
///    a resumed run skips chunks whose hash is recorded, and the durable
///    (kind, documentId) enqueue idempotency keeps a second job from
///    existing while one is non-terminal.
///
/// Statements are literal SQL with `?` params nowhere (migrations cannot
/// bind — the NoStringInterpolation audit applies to the repo layer; DDL
/// here is compile-time constant).
public enum SchemaV2 {
    public static let statements: [String] = [
        #"""
        ALTER TABLE hour_entries ADD COLUMN document_id TEXT REFERENCES documents(id);
        """#,
        #"""
        CREATE INDEX hour_doc ON hour_entries(document_id);   -- proposal batching + delete cascade
        """#,
        #"""
        CREATE TABLE learned_chunks(
          id TEXT PRIMARY KEY,
          document_id TEXT NOT NULL REFERENCES documents(id),
          chunk_hash TEXT NOT NULL,          -- normalized text of the chunk (sha256 hex)
          pages TEXT NOT NULL,               -- "6-8" for the Jobs panel resume note
          completed_at TEXT NOT NULL,
          UNIQUE(document_id, chunk_hash)
        );
        """#,
    ]

    public static let migration = Migration(
        version: 2,
        name: "schema-v2",
        statements: statements
    )
}
