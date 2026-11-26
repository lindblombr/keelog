# WI-007 contract notes — Intake + JobQueue + vessel prompt

For downstream lanes: **WI-008 (invoice pipeline)** is the primary consumer
(handler registration); WI-012 (manual learning) and WI-013 (schedule
lookup) reuse the same JobQueue surface. App lane: `AppContainer.bootstrap()`
is the only composition root.

## JobQueue (KeelogPipelines) — `public actor JobQueue`

Handler registration (WI-008 calls this in `AppContainer.bootstrap()`,
before `resumeAll()`):

```swift
public typealias JobHandler = @Sendable (JobRecord, JobContext) async throws -> Void
public func register(kind: JobRecord.Kind, handler: @escaping JobHandler)
```

- One handler per `JobRecord.Kind`; re-registering replaces. Kinds with no
  registered handler stay `queued` (never fail, never fake).
- Default concurrency is **one running job at a time** (constructor param
  `maxConcurrent`, default 1). Dispatch is event-driven (enqueue /
  completion / control calls pump) — no timers.

Enqueue (idempotent):

```swift
@discardableResult
public func enqueue(kind: JobRecord.Kind, payload: String,
                    vesselId: UUID? = nil, documentId: UUID? = nil) async throws -> JobRecord
```

- Idempotency is JobRepo's rule: same `(kind, documentId)` while any row is
  `queued|running|paused` → **returns the existing row** (no duplicate).
  `documentId` is also embedded in the payload JSON when the payload has a
  `documentId` field (the jobs table has no `document_id` column; the repo
  matches on `payload->documentId`).

Failure contract — a handler throws `JobQueue.JobFailure` to control what
lands in `jobs.error`:

```swift
public struct JobFailure: Error { public let message: String; public let rawPayload: String? }
```

`message` is plain-language copy (§14); `rawPayload` is the model's raw
reply reference (blob ref or short excerpt, secret-redacted) — it is
persisted with the failed row so "failed keeps error + raw ref" holds.
Any *other* error still fails the job with `String(describing:)` as the
message, but logs stay redacted (all os_log strings pass SecretRedaction).

## JobContext — handed to every handler

```swift
public struct JobContext: Sendable {
    public let jobID: UUID
    public var isCancelled: Bool { get async }          // pause OR cancel
    public func checkCancelled() async throws            // throws CancellationError
    public func progress(done: Int, of total: Int, detail: String? = nil) async
}
```

- **Cooperative pause/cancel**: `pause` and `cancel` both flip the flag;
  the handler must observe `isCancelled` (or call `checkCancelled()`)
  between units of work and return promptly. The queue then writes
  `paused` / `cancelled`; a handler that returns normally after a cancel
  lands `cancelled`, not `done`.
- `progress` writes are **debounced** (default 250 ms, injectable
  `progressDebounceNanoseconds`) and always flushed before the terminal
  state write. Handlers may call it per page; DB writes coalesce.
- Handlers must not assume MainActor; they run on the queue's executor.

## Lifecycle / launch

- `resumeAll() async throws -> Int` — re-queues persisted `running` rows
  (§11 crash recovery) and pumps; called by `AppContainer.bootstrap()`
  (already wired — WI-008 only adds `register` before it). Returns the
  count of re-rescued rows.
- `pause/resume/cancel/retry(jobID:)`; `retry` re-queues `failed|cancelled`
  rows in place (same id, payload untouched).
- `list(includeFinished:)` / `fetch(jobID:)` back the Jobs panel;
  `waitForIdle(timeout:)` (throwing `IdleTimeout`) is the test/Eval hook.

## ImportPipeline (KeelogPipelines) — headless front door

```swift
public actor ImportPipeline {   // init(store:documents:vessels:systems:settings:queue:)
    public func ingest(urls: [URL], via source: ImportSource,
                       policy: ImportPolicy) -> [ImportOutcome]
    public func assignVessel(_ assignment: VesselAssignment,
                             to documentIDs: [UUID]) async throws -> [VesselDocument]
}
```

- **WI-015 eval CLI drives `ingest` exactly as the UI does** — keep it free
  of SwiftUI/AppKit (enforced: KeelogPipelines imports no UI frameworks).
- Per-file outcome order: type-check (UTType set pdf/jpeg/png/tiff/heic;
  folders/missing → `.unsupported(reason:)`) → sha256 duplicate refusal
  (`.duplicateOf(existingDocumentId, filename, vesselName, importedAt)` —
  the App formats FR-2's "Already imported (in Vessel, date)" from this) →
  DocumentStore import (+1 ref) → documents row `pending` → vessel
  assignment per `ImportPolicy` → `queued` + `invoiceExtract`/`manualLearn`
  idempotent enqueue → status `queued`.
- Vessel-prompt matrix (policy `.askEvery` / `.currentOrAsk`, settings
  `askEveryImport` + `currentVesselId`): outcome `.imported(id, ...,
  needsVessel: true)` means the document is stored `pending` and the App
  must show the prompt; answer via `assignVessel`, which sets
  `documents.vessel_id`, flips `pending → queued` and enqueues. Deferred
  prompts leave rows `pending` (nothing lost).
- `ImportPolicy.invoice()` / `.manual()` carry kind intent; drops default
  to invoice (manual-detection heuristic deliberately deferred per card).

## App composition (`App/`)

- `AppContainer.bootstrap() async throws -> AppContainer` — DB at
  `KeelogPaths.databaseURL` → `migrate(Migrations.all)` →
  `seedBuiltinTaxonomy()` → repos → `DocumentStore` →
  `ProviderSettingsService(db:secrets:)` → `JobQueue` → `resumeAll()` →
  `ImportPipeline`; injected via `.environment`. View-models
  (`IntakeViewModel`, `JobsViewModel`, `SettingsViewModel`) take narrow
  dependencies, never the container back-pointer.
- Env overrides: `KEELOG_DATA_ROOT` (data dir), `KEELOG_INMEMORY_SECRETS=1`
  (InMemorySecretStore — the Eval CLI/tests must set this so they never
  touch the user's Keychain).
- XCUITest execution gate: `KEELOG_UI_TESTS_ENABLED=1` (skeleton tests
  otherwise `XCTSkip`, beta-toolchain flakiness; the target always builds).

## Deviations / flags

- `KeelogPipelines` now depends on `KeelogKeychain` (JobQueue logs pass
  `SecretRedaction` at the storage boundary) and on `KeelogAI` only for the
  shared `KeelogError` taxonomy (tracked consolidation; handler
  registration is a Pipelines API so the import is intentional).
- Menu import copies picked files into a staging dir synchronously while
  the powerbox grant is alive, then the actor reads staged copies
  (sandbox-safe; originals never mutated).
- `AppContainer` constructs the queue and calls `resumeAll()` with **zero
  registered handlers** until WI-008 registers `invoiceExtract` — invoice
  jobs sit `queued` (durable, visible in the Jobs panel), never dropped.
