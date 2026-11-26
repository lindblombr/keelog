# WI-012 — manual learning + hour provenance (solo wave, 2026-11-26)

What actually landed here, the interfaces downstream lanes consume, and
what is NOT built (so nobody inherits a fiction).

## Job kinds & registration

- `JobRecord.Kind.manualLearn` / `.scheduleLookup` (Domain `References.swift`,
  pre-existing enum values; handlers ship here).
- Handler shape unchanged (`JobQueue.JobHandler` = `(JobRecord, JobContext) async throws -> ()`).
  **WI-007 contract still binding: register BEFORE `JobQueue.resumeAll()`.**
  Composition example: `ManualEvalHarness.runManualFixture` (KeelogEvalKit) —
  the App's `AppContainer` registration for these two kinds is WI-013 scope
  (the Learn-button UI that enqueues them is not built; see Gaps).
- Enqueue idempotency: the WI-007 rule — coalesce on
  `(kind, payload.documentId)` while non-terminal. `manualLearn` payloads
  carry `documentId` for exactly this reason.
- Cancellation: cooperative — `ManualLearningPipeline.run` calls
  `context.checkCancelled()` at every chunk boundary and on cancel resets
  the document to `queued` (durable, re-dispatchable) before rethrowing
  `CancellationError`.

## Payloads (canonical JSON, `sortedKeys`)

- `ManualLearningPipeline.Payload { documentId, webLookup = false, relearn = false }`
  — `relearn` clears the chunk ledger before running; `webLookup` is the
  FR-6 opt-in (see gate below).
- `ScheduleLookupPayload { documentId, itemIds: [UUID] = [] }` — empty
  `itemIds` = "resolve every still-open manual draft of this document"
  (resume path).

## What the pipeline writes (what WI-013's status engine consumes)

- `maintenance_items` rows: `basis = manual`, `state = needsReview`
  (NEVER confirmed — L3), triggers in the three existing columns:
  `interval_months INT?`, `interval_hours REAL?`, `due_month INT? (1-12,
  validated)`. An interval-less manual statement is drafted with ALL THREE
  null (visible as "no trigger — set one" in review; the eval gates
  fabricating an interval onto it as a defect).
  - Provenance (stored-column form; interchange JSON §4 does not carry
    `quoteVerified`): `{documentId, page, quote, quoteVerified: Bool}`.
    `quoteVerified` = normalized-whitespace, case-insensitive containment
    of the quote in the CITED page's PDFKit text (fallback: the whole
    chunk text). Mismatch ⇒ still drafted (never-fail-silently) but with
    `detail = "quote not verified"` + `quoteVerified: false`; the review
    queue MUST keep it in needsReview — the AC "100% accepted manual items
    quote-verifiable" is enforced at accept-time by the queue (UI is
    WI-013), and at eval-time by `manual_provenance_validity = 1.0`.
  - Dedupe/merge key (arch §7 step 4): `normalize(title) | system (resolved
    id, else normalized label) | months | hours | dueMonth` — a chunk
    re-run inserts zero duplicates even if a crash landed between the
    draft inserts and the ledger checkpoint.
- `parts_index`: one row per printed part number (`part_number` wire field
  snake_case in the model response), provenance `{documentId, page, quote}`
  with the part name as quote; case-insensitive existing-number dedupe.
- `learned_chunks` (SchemaV2): `LearnedChunkRepo` ledger —
  `record` is idempotent (`INSERT OR IGNORE` keyed on
  `UNIQUE(document_id, chunk_hash)`); `chunk_hash` = SHA-256 of the
  whitespace-normalized chunk text ⇒ stable across re-runs of the same
  file. Semantics: resume SKIPS ledger-complete chunks; `relearn` CLEARS
  the ledger first; document delete WIPES the ledger rows
  (`DocumentRepo.delete` transaction). Checkpoint happens AFTER the
  chunk's drafts+parts are inserted (dedupe covers a crash in between).
- `documents`: run parks the manual at `needsReview` with
  `raw_extraction = ManualLearnEnvelope {promptVersion, chunks, drafted,
  lastRaw}` (§12 parity with invoices).

## Hour provenance (SchemaV2, ticket 1)

- `hour_entries.document_id TEXT NULL REFERENCES documents(id)` +
  `hour_doc` index; `learned_chunks` table (registry `[1, 2]` contiguous).
- `InvoiceExtraction` stamps `documentId` on every hour proposal.
- `HoursViewModel.proposalGroups` batches by that LINK through
  `DocumentRepo` (the note-text filename parse is DELETED;
  `HourProposalGroup.sourceName` = linked document's stored filename).
- Document delete: unconfirmed proposals of the document DELETE;
  confirmed readings STAY with `document_id` detached to NULL (the note
  remains the human trail).
- Interchange §4.c addendum (docs/05): optional `sourceDocumentId` on
  `hourEntries`, key emitted ONLY when non-null, appended last; import
  resolves the uuid, else degrades to null + a soft report note. Existing
  goldens stay byte-identical (asserted).

## Recordings & eval (tickets 2 + 3)

- Invoice recordings regenerated: per-fixture totals/payment pages +
  `%.2f` printed money (`Scripts/make_invoice_stub_recordings.py`).
  The estimate class quote changed to `"ESTIMATE #4471"` (PDFKit reorders
  the signature-block line, breaking the contiguous-run rule).
- `ProvenanceCheck` soft tier DELETED — one strict tier for ALL claims
  (line/header/class), ISO-date special case retained.
- Manual recordings: `Eval/Fixtures/manuals/stub_recordings/
  sea_ray_280_manual.stub.json`, hash-keyed against the REAL request
  builder. Regenerate ONLY with
  `swift run --package-path Packages/KeelogEvalKit keelog-manual-recordings`
  after ANY intentional prompt/schema change (prompt versions:
  `manual-learn.v1`, `schedule-lookup.v1`). Any drift is a loud
  "no fixture for this request", never a half-match. The generator lives
  as a dev-only executable product of KeelogEvalKit (it must import the
  pipeline to key requests; the shipped app never links KeelogEvalKit).
  Fixture + gold under `Eval/Fixtures/manuals/` were NOT altered.
- `make eval` runs invoices AND manuals; §5.2 manual gates come from the
  constants on `ManualScorer` (recall 0.80 / precision 0.85 / interval
  value 0.90 / provenance 1.0 / fabricated 0 / auto-confirmed 0 /
  hard-failures 0). Manual replay is recorded-mode-only even under
  `--live` and runs once per invocation (deterministic).

## Web lookup (`scheduleLookup`, FR-6)

- Runs ONLY for items the manual left interval-less, ONLY when
  `webLookup` was opted in, and ONLY when `Capabilities.webSearch` is on
  (callers grey the option otherwise).
- A suggestion needs BOTH a trigger and a URL to create anything; it
  becomes a SEPARATE `basis = web needsReview` draft (provenance carries
  `url` + `sourceName`) so the manual's own silence stays visible.
  Never confirms. Refusals per-item are logged and counted, job continues.

## Gaps (honest state — NOT built in this wave)

- App UI: Manuals view, Learn/Re-learn sheet + cost chip, maintenance
  review queue (grouped by basis, accept/edit/discard, bulk-accept),
  jobs-panel pause/resume. App-side handler registration + enqueueing
  therefore absent; `Strings+User.swift` already words `.manualLearn`.
- End-to-end cancel-mid-run→resume no-duplicate-drafts test: the
  mechanism is covered piecewise ((kind,docId) enqueue coalescing from
  WI-007, ledger idempotency + resume filter in `DocumentDeleteCascade
  Tests`, dedupe-key path in the pipeline) but no test drives a real
  cancel between chunks. Add with the WI-013 jobs-panel work.
- Jobs-panel progress "34/212 pages" string: the pipeline reports
  progress in PAGES (`done: covered.count, of: pageCount`) — rendering
  is WI-013.

## WI-012b closed the App-surface gaps (2026-11-26)

- Shipped: Manuals view + cost chip + Learn/Re-learn sheet (web-lookup
  opt-in default OFF, FR-6 disclosure, capability grey-out), AppContainer
  handler registration for `manualLearn` + `scheduleLookup` BEFORE
  `resumeAll()`, post-import learn OFFER (never auto-start), maintenance
  review queue grouped by basis with accept/edit/discard, bulk-accept
  (manual+quoteVerified only) and the accept-policy ruling (unverified
  rows accept ONLY via informed-confirm and keep their permanent badge).
  Jobs panel renders "N/M pages" via `UserCopy.jobProgress`.
- Evidence: `ManualCancelResumeE2Etests` (this package) drives the real
  JobQueue + shipped handler + the `sea_ray_280_manual` StubProvider
  recording: cancel while chunk 4 is in flight → `cancelled` with
  exactly the first two drafts standing + ledger checkpointed; `retry`
  re-dispatch → all six gold findings EXACTLY ONCE, zero confirmed
  throughout, recording consumed exactly once per chunk. Hosted
  KeelogAppTests suites pin the VM-level rulings (22 new tests, 67
  total). Gated XCUITest `ManualLearnUITests` walks import → offer →
  page progress → accept-one-draft.

### DEFECT flagged for WI-013 (found by the e2e; NOT fixed — backend is read-only in this wave)

`JobQueue.ProgressSink` SEALS a jobID permanently on run finish
(`JobQueue.swift:526 closed.insert`, guards at :510/:538). A
re-dispatched run (resume after pause, retry after cancel) therefore
reports NO progress at all — the row keeps the zeros `retry` wrote and
the Jobs panel shows nothing for the whole second run. Fix shape:
un-seal (or key the seal per run/attempt) when a job leaves a terminal
state, e.g. clear `closed[jobID]` in `retry`/`resume` pumping paths.
The e2e test asserts the durable invariants instead and documents the
behavior inline; upgrade its progress assertion when fixed.
