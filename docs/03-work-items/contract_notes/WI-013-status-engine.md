# WI-013 contract notes — Status engine, matcher thresholds, hooks (for WI-014)

Landed in commits `7a6a24e` (domain), `6325f7c` (pipeline + ProgressSink fix),
`d48edee` (status view). Everything below is verified by green suites as of
2026-11-26 (Domain 56 / Persistence 104 / AI 71 / Keychain 19 / Pipelines 45;
hosted KeelogAppTests 76; `make eval` all gates PASS).

## 1. Matcher threshold table (binding for WI-014 review surfaces)

| Signal | Score | Outcome |
|---|---|---|
| Exact normalized part-number equality (`Matcher.normalizePartNumber`) | 1.0 | method `.partNumber`; ≥ threshold ⇒ card |
| Taxonomy/title token Jaccard | `0.6 + 0.3 × Jaccard` | method `.taxonomy` |
| Card boundary | score **≥ 0.75** (INCLUSIVE) | suggestion card exists |
| | score < 0.75 | no row at all (evidence 0.74 vs 0.75 in `MatcherTests`) |
| Auto-CONFIRM (no tap) | ONLY exact part + same system + same task code + **same vessel** | `Matcher.autoConfirm` → `ConfirmedMatch` |
| 2-of-3 (e.g. system+task, no shared part) | any score | suggestion only — NEVER confirm (pinned hosted + package) |
| Model-assist verdict | ≥ 0.75 ⇒ `MatchSuggestion(method: .model)`; below ⇒ dropped | can NEVER construct `ConfirmedMatch` (internal init) |
| User tap "Yes" | keeps the suggestion's score/method | `Matcher.userConfirm` (repo mirror: `MatchRepo.confirm(id:)`) |
| Record done | 1.0, method `.user` | `Matcher.recordedDone(maintenanceItemID:workItemID:)` |

Type barrier: `ConfirmedMatch.init` is **internal to KeelogDomain**; the only
construction sites are `userConfirm`, `autoConfirm`, `recordedDone`. The
Scheduler anchors a schedule ONLY on `confirmed` matches (structural — see
`NoAIImportAuditTests` + `SchedulerGoldenTests` 12 + hosted
`suggestionConfirmBarrier`).

## 2. Settings

- `SettingsKey.matchingModelAssist` ("matchingModelAssist"), **default false**.
  Deterministic accept-pass runs unconditionally; the assist batch (≤50
  pairs/call, strict JSON schema `matching_verdicts`) runs only when the key
  is true AND a provider is configured (`AppContainer.extractionPlan`).

## 3. MatchHooks wiring (App layer)

- `InvoiceReviewModel.accept(rows:)` → per successful
  draft/needsReview→confirmed transition: `MatchHooks.afterWorkAccepted`.
- `HistoryViewModel.onWorkLogged` seam (set in `AppContainer.bootstrap`) →
  `MatchHooks.afterWorkAccepted` after a manual work line lands.
- `MaintenanceReviewModel.onScheduleConfirmed` seam (single + bulk accept,
  verified rows only) → `MatchHooks.afterScheduleAccepted`.
- Hooks are best-effort: `try?` everywhere; a matcher failure must never
  block or roll back the user's accept.
- Blocked accepts (unverified quote without informed-confirm) fire NOTHING.

## 4. StatusViewModel seams

- Repos + `DocumentStore` in init, plus clock seam `now: @Sendable () -> Date`
  (tests pin 2026-11-26T12:00Z). `reload()` = full re-read + `Scheduler.snapshot`
  + immediate row rebuild; called after EVERY decision (record done, snooze,
  enable/disable, schedule save, suggestion confirm/dismiss).
- Sections: needsInput / overdue / due / upcoming / paused(snoozed ∪ disabled).
- `StatusFormat.dueText` — day math on the project DATE CONTRACT: scheduler
  due days are UTC-day midnights; `now` is reduced to its LOCAL calendar day
  as a UTC midnight (`localDayUTC`) before diffing (west-of-UTC off-by-one
  was caught by hosted tests — do not "simplify" back to `startOfDay`).
- `saveSchedule` stamps `baselineDate = utcDay(now)` ONLY when the user saves
  a trigger on an item that has no anchor at all (explicit "You set this"
  establishment; never implicit, never model-invented).
- snooze = `maintenance_items.snoozed_until` (SchemaV3; device-local, not in
  the JSON interchange); disable = `enabled = 0`; re-enable lifts snooze.

## 5. ProgressSink reopen semantics (WI-007 defect fix)

- Defect: `ProgressSink.close(jobID:)` added the job to `closed` at run
  finish; `report`/`performWrite` are guarded by `closed.contains`, so
  resume/retry re-dispatch of the SAME jobID reported zero progress forever.
- Fix: `ProgressSink.reopen(jobID:)` (drops the seal, clears stale `pending`)
  is invoked in `JobQueue.pump()` immediately before `startJob(fresh)` on the
  queued→running transition. First-run behavior unchanged (reopen on an
  unsealed job is a no-op).
- Regression test: `JobQueueTests` pause→resume asserts post-resume progress
  strictly advances past pre-pause values (green in Pipelines suite).

## 6. UI-runner auth failure (for WI-014 — environmental, NOT code)

- Symptom: `make test` (xcodebuild test, whole scheme) ends with
  `KeelogUITests-Runner … The test runner failed to initialize for UI
  testing. (Underlying Error: Authentication canceled. System
  authentication is running.)` — `com.apple.LocalAuthentication Code=-4`.
  Failure occurs at runner INIT, before any XCUITest code executes; all UI
  suites compile and self-skip via `KEELOG_UI_TESTS_ENABLED`.
- First observed this session: 2026-11-26 ~06:27 EST (three full `make test`
  runs 06:27 / 06:28 / 06:29 identical). Orchestrator logs show earlier
  `make test` runs TODAY (~05:00, gate-#1 era) completing cleanly, i.e. the
  host's auth stack entered this state between those runs; coreauthd/authd/
  biometrickitd were all "running normally" in `ps` — no interactive
  SecurityAgent dialog present to clear.
- Scoped verification that IS green and should be the interim gate:
  `xcodebuild test-without-building -project Keelog.xcodeproj -scheme Keelog
  -configuration Debug -destination 'platform=macOS' -derivedDataPath
  DerivedData -only-testing:KeelogAppTests` →
  `✔ Test run with 76 tests in 16 suites passed` /
  `** TEST EXECUTE SUCCEEDED **`.
- Also observed: `make test` needs `grep -E "Test run with|encountered"` —
  XCTest "Executed 0 tests" lines are the empty-UITests placeholder, not a
  signal.
