# WI-007 — Document intake + JobQueue + vessel prompt

**Milestone:** M1 · **Depends on:** WI-004, WI-005 · **Lane:** C

## Goal
The front door: drag-drop/menu import → dedupe → vessel assignment → stored document + queued
job, plus the persistent job runner every pipeline uses.

## Deliverables
- `KeelogPipelines/Intake.swift`: `ImportPipeline.ingest(urls:[URL], via: .drop|.menu, policy:)`
  — headless-callable test entry. Per file: type-check (UTType set FR-2) →
  sha256/duplicate refuse (`KeelogError.duplicate` w/ existing location info) → DocumentStore
  import → `documents` row `pending` → needs-vessel? (policy + settings `askEveryImport`,
  `currentVesselId`) → enqueue `invoiceExtract` or tag manual `pending` (manuals route to
  WI-012 later; here just classify by `kind` chosen at import: menu items Import Invoice… vs
  Import Manual…; drop defaults invoice unless doc looks manual — defer heuristic, keep menu-intent).
- `JobQueue.swift` actor: registers job kinds via handlers dict
  (`register(kind:) { job, ctx in … }`), one-concurrent default, polling-free
  (continuations + notification), idempotent enqueue (JobRepo rule), cooperative cancel flag in
  `JobContext` (`isCancelled`, `progress(done:of:detail:)` → debounced DB writes), `resumeAll()`
  on launch (running→queued), pause/resume manual, `failed` retains error text + raw payload ref.
- App wiring: `AppContainer` builds DB/repos/store/provider registry/JobQueue; start
  `resumeAll()` at launch; **dropDestination** on root view (macOS 14 `.dropDestination(for: URL.self)`),
  `File ▸ Import Invoice…` / `Import Manual…` commands via `.fileImporter`
  (pdf/jpeg/png/tiff/heic, allowsMultiple), vessel-prompt **sheet** (pick existing | create new:
  name + engine quick-add chips port/stbd/genset), Settings toggles `askEveryImport`, default vessel picker.
- Minimal placeholder views so flows are clickable (real Review/History land in 008/011).
- Tests: headless intake — happy drop, duplicate sha refusal, unsupported type refusal, vessel
  prompt decision matrix (3 settings states), job enqueue idempotency, cancel mid-handler,
  resume-after-"relaunch" (simulate: running row + fresh queue → requeued), progress updates land.
- XCUITest skeleton: File menu exists + import panel opens (no extraction).

## Acceptance criteria
- [ ] Dropping a fixture PDF twice → second refusal names vessel + import date of the first
- [ ] No UI blocking during store+enqueue (test with 20 files)
- [ ] Job survives simulated app relaunch (persisted row resumed)
- [ ] Vessel prompt never mis-assigns vessel_id (test asserts final row vessel)

## Verification
Test tails; note contract for WI-008: handler registration signature + JobContext API.
