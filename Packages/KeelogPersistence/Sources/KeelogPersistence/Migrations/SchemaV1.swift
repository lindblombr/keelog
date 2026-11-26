import Foundation

/// Schema v1 — the architecture §5 DDL transcribed *verbatim* (inline
/// comments and all three named indexes included). §5 line 114's
/// `PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;` are connection settings
/// applied on every `SQLDB` open, not migration DDL (`foreign_keys` is
/// per-connection by design; baking it into a migration would be a no-op).
///
/// If you are tempted to "fix" something here: §5 is a contract other lanes
/// build against — change the architecture doc first, then mirror it here in
/// a *new* SchemaVn migration. Never edit shipped v1 statements.
public enum SchemaV1 {
    public static let statements: [String] = [
        #"""
        CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID;      -- schema_version, created_at…
        """#,
        #"""
        CREATE TABLE vessels(
          id TEXT PRIMARY KEY,               -- UUID v4 strings throughout
          name TEXT NOT NULL, make TEXT, model TEXT, year INTEGER, hull_id TEXT,
          notes TEXT, archived INTEGER NOT NULL DEFAULT 0,
          created_at TEXT NOT NULL           -- ISO-8601 UTC everywhere
        );
        """#,
        #"""
        CREATE TABLE systems(                -- 'port engine', 'genset', 'hull', …
          id TEXT PRIMARY KEY, vessel_id TEXT NOT NULL REFERENCES vessels(id),
          kind TEXT NOT NULL,                -- engine|genset|drivetrain|hull|electrical|fuel|steering|safety|other
          name TEXT NOT NULL, sort INTEGER NOT NULL DEFAULT 0
        );
        """#,
        #"""
        CREATE TABLE documents(
          id TEXT PRIMARY KEY, vessel_id TEXT REFERENCES vessels(id),  -- set after vessel prompt
          kind TEXT NOT NULL,                -- invoice|manual|other   (manual_kind below when manual)
          manual_kind TEXT,                  -- owner|engine|generator|parts|wiring|other
          filename TEXT NOT NULL, mime TEXT NOT NULL, sha256 TEXT NOT NULL,
          stored_path TEXT NOT NULL,         -- relative to document store
          imported_at TEXT NOT NULL,
          status TEXT NOT NULL,              -- pending|queued|running|needsReview|done|failed|refusedDuplicate
          doc_class TEXT,                    -- finalInvoice|estimate|deposit|manual|unclear (classifier verdict)
          class_basis TEXT,                  -- provenance JSON for the verdict
          raw_extraction TEXT                -- last raw model payload (debug/re-run), JSON blob
        );
        """#,
        #"""
        CREATE UNIQUE INDEX doc_sha ON documents(sha256);
        """#,
        #"""
        CREATE TABLE invoices(
          document_id TEXT PRIMARY KEY REFERENCES documents(id),
          vendor TEXT, invoice_no TEXT, invoice_date TEXT,
          subtotal REAL, tax REAL, total REAL, currency TEXT DEFAULT 'USD',
          payment_status TEXT DEFAULT 'unknown',   -- paid|unpaid|unknown
          dedupe_key TEXT NOT NULL
        );
        """#,
        #"""
        CREATE UNIQUE INDEX inv_dedupe ON invoices(dedupe_key);  -- vendor|invoice_no|date|total (normalized)
        """#,
        #"""
        CREATE TABLE work_items(
          id TEXT PRIMARY KEY, vessel_id TEXT NOT NULL REFERENCES vessels(id),
          system_id TEXT REFERENCES systems(id),
          document_id TEXT REFERENCES documents(id),
          performed_on TEXT NOT NULL,
          description TEXT NOT NULL, part_number TEXT, qty REAL, unit_cost REAL, line_cost REAL,
          task_code TEXT REFERENCES task_codes(code),
          state TEXT NOT NULL,               -- draft|needsReview|confirmed|rejected|excludedBookkeeping|pendingEstimate
          is_maintenance INTEGER NOT NULL DEFAULT 1,
          source TEXT NOT NULL,              -- extraction|manual|estimateConfirmed
          provenance TEXT,                   -- {documentId,page,quote} JSON (docs/05 §4.b)
          created_at TEXT NOT NULL, updated_at TEXT NOT NULL
        );
        """#,
        #"""
        CREATE TABLE hour_entries(
          id TEXT PRIMARY KEY, vessel_id TEXT NOT NULL REFERENCES vessels(id),
          system_id TEXT NOT NULL REFERENCES systems(id),
          hours REAL NOT NULL, recorded_on TEXT NOT NULL,
          source TEXT NOT NULL,              -- manual|extracted
          note TEXT, confirmed INTEGER NOT NULL DEFAULT 0
        );
        """#,
        #"""
        CREATE TABLE maintenance_items(
          id TEXT PRIMARY KEY, vessel_id TEXT NOT NULL REFERENCES vessels(id),
          system_id TEXT REFERENCES systems(id),
          title TEXT NOT NULL, detail TEXT,
          task_code TEXT REFERENCES task_codes(code),
          part_numbers TEXT,                 -- JSON array
          interval_months INTEGER, interval_hours REAL, due_month INTEGER,  -- calendar trigger (1-12)
          warn_days INTEGER NOT NULL DEFAULT 30,
          baseline_date TEXT, baseline_hours REAL,      -- fallback anchors
          basis TEXT NOT NULL,               -- manual|web|user|modelInferred
          state TEXT NOT NULL,               -- draft|needsReview|confirmed|rejected
          provenance TEXT,                   -- {doc,page,quote,url?,sourceName?}
          enabled INTEGER NOT NULL DEFAULT 1
        );
        """#,
        #"""
        CREATE TABLE parts_index(
          id TEXT PRIMARY KEY, vessel_id TEXT NOT NULL REFERENCES vessels(id),
          document_id TEXT REFERENCES documents(id),
          part_number TEXT, name TEXT, system_id TEXT REFERENCES systems(id),
          provenance TEXT
        );
        """#,
        #"""
        CREATE TABLE matches(
          id TEXT PRIMARY KEY, maintenance_item_id TEXT NOT NULL REFERENCES maintenance_items(id),
          work_item_id TEXT NOT NULL REFERENCES work_items(id),
          method TEXT NOT NULL,              -- partNumber|taxonomy|model|user
          score REAL NOT NULL, confirmed INTEGER NOT NULL DEFAULT 0
        );
        """#,
        #"""
        CREATE UNIQUE INDEX match_pair ON matches(maintenance_item_id, work_item_id);
        """#,
        #"""
        CREATE TABLE task_codes(code TEXT PRIMARY KEY, label TEXT NOT NULL, grp TEXT, builtin INTEGER NOT NULL DEFAULT 0);
        """#,
        #"""
        CREATE TABLE jobs(
          id TEXT PRIMARY KEY, vessel_id TEXT, kind TEXT NOT NULL,   -- invoiceExtract|manualLearn|scheduleLookup
          state TEXT NOT NULL,               -- queued|running|paused|done|failed|cancelled
          progress_done INTEGER NOT NULL DEFAULT 0, progress_total INTEGER NOT NULL DEFAULT 0,
          detail TEXT, error TEXT, payload TEXT NOT NULL,            -- job params JSON
          created_at TEXT NOT NULL, updated_at TEXT NOT NULL
        );
        """#,
        #"""
        CREATE TABLE provider_endpoints(     -- non-secret config only; keys live in Keychain
          id TEXT PRIMARY KEY, label TEXT NOT NULL, wire TEXT NOT NULL,   -- anthropic|openai
          base_url TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1,
          allow_insecure INTEGER NOT NULL DEFAULT 0,
          default_model TEXT, vision_model TEXT, capabilities TEXT       -- JSON {vision,pdf,webSearch,listModels}
        );
        """#,
        #"""
        CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID;  -- currentVesselId, askEveryImport, …
        """#,
    ]

    public static let migration = Migration(
        version: 1,
        name: "schema-v1",
        statements: statements
    )
}
