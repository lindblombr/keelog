# WI-004 — Repositories + DocumentStore

**Milestone:** M0 · **Depends on:** WI-003 · **Lane:** A

## Goal
Row-mapping repository layer + content-addressed document file store; the only SQLite surface
pipelines/UI ever see.

## Deliverables (`Packages/KeelogPersistence/Repos`, `DocumentStore.swift`)
- Repos (structs over `SQLDB` actor), full CRUD + the queries the app needs:
  - `VesselRepo` (+`SystemRepo`): vessels incl. archived filter; systems ordered by `sort`.
  - `DocumentRepo`: insert (computes nothing — caller passes sha/mime), status transitions,
    `findBySha`, `findByVessel(kind:)`, sets `vessel_id` post-prompt, stores `raw_extraction`.
  - `InvoiceRepo`: upsert header, `matchesDedupe(key)`.
  - `WorkItemRepo`: CRUD, batch insert (extraction drafts), filters
    (vessel/system/date range/taskCode/state/free-text), totals per vessel, delete-by-document
    option used later, `pendingEstimate` queries.
  - `HourRepo`: insert, per-system timeline, latest ≤ date (mirror of HoursResolver in SQL for list views).
  - `MaintenanceRepo`, `PartsRepo`, `MatchRepo` (incl. `upsert pair with score/method`),
    `TaskCodeRepo` (seed builtin taxonomy on first migration into `task_codes` — idempotent),
    `JobRepo` (enqueue with idempotency rule: existing non-terminal same (kind, docId) returns
    existing), `SettingsRepo` (typed get/set + `currentVesselId`, `askEveryImport`).
- Row↔domain mapping here (provenance JSON blobs decoded via KeelogDomain Codable types);
  invalid enum strings from DB surface `KeelogError.storageCorrupt(id:)`.
- `DocumentStore`: actor rooted at a configurable `URL`. `import(fileURL:) -> StoredDoc`
  (SHA-256 via CryptoKit, dedupe by content, stores `<sha256>.<ext>` under `documents/`,
  never mutates original), `url(for:)`, `delete(sha) if unreferenced`, `totalSize`.
  MIME from UTType; supported types list per FR-2.
- `KeelogPaths`: app container `Application Support/Keelog/` resolution + injectable root for tests.
- Tests: per-repo round-trips against `:memory:` + temp-dir DocumentStore: taxonomy seed
  idempotency, dedupe-key collisions, batch insert of 500 draft items, job enqueue idempotency,
  doc-store duplicate import returns same sha + refcount logic, unicode filenames.

## Acceptance criteria
- [ ] No repository returns raw rows; all typed domain values
- [ ] DocumentStore survives moving original file post-import (test)
- [ ] `swift test --package-path Packages/KeelogPersistence` green

## Verification
Test output tail.
