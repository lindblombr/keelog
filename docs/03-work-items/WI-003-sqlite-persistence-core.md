# WI-003 — SQLite wrapper, schema v1, migrations

**Milestone:** M0 · **Depends on:** WI-002 · **Lane:** A

## Goal
Actor-based libsqlite3 wrapper + schema v1 exactly per architecture §5, with migration
infrastructure future lanes append to.

## Deliverables (`Packages/KeelogPersistence`)
- `SQLite/SQLDB.swift`: `public actor SQLDB` — open(path or `:memory:`), `exec(_:)`,
  `query(_ sql:, _ params:) -> [[ColumnValue]]`, `run(_:params:) -> Int64` (lastInsertRowid /
  changes), prepared-statement cache, `transaction { … }` nesting via SAVEPOINT, WAL +
  foreign_keys pragmas, `ColumnValue` enum (null/int/double/text) mapped to Swift types.
  Bind via `sqlite3_bind_*`, step/`sqlite3_finalize` discipline, no string interpolation of
  parameters anywhere (lint rule in tests: grep repo for `sql"` interpolation — test scans
  package sources).
- `Migrations/Migration.swift` + `Migrations/SchemaV1.swift`: ordered registry; `meta.schema_version`
  stamped; applies pending in a transaction. Schema v1 DDL copied from architecture §5 verbatim
  (indexes included).
- `SQLDB+Fixtures.swift` (testable export): helper to load fixture SQL files.
- Unit tests: open memory DB, migrate v0→v1, FK enforcement (delete vessel with children →
  constraint), UNIQUE doc_sha + inv_dedupe rejections, transaction rollback, nested savepoint,
  migration fixture (v1 DB byte-stable re-open), 1000-row insert/query perf sanity (<1s).

## Acceptance criteria
- [ ] Schema matches architecture §5 column-for-column (test asserts table+columns via PRAGMA table_info against an embedded expected map)
- [ ] `:memory:` usable from tests without file paths
- [ ] No raw string interpolation in any SQL construction (automated grep test)
- [ ] `swift test --package-path Packages/KeelogPersistence` green

## Verification
Test output tail + the PRAGMA-vs-spec assertion list.

## Notes for dependents
Repos (WI-004) add nothing to this card — keep wrapper generic.
