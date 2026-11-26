# Test & Evaluation Plan

Status: v1.0 · covers deterministic code, integration, UI, and — most importantly — the
**LLM extraction/schedule quality evaluation**, which is where product risk actually lives.
References FR-x from docs/01, contracts from docs/02 & docs/05, gates baked into WI-015's harness.

## 1. Risk-based strategy

| Risk (design §10) | Test answer | Where |
|---|---|---|
| Extraction wrong/silently missing | Golden-set eval gates + "no silent failure" failure-injection suite | §5, §4.4 |
| Due-date math wrong | Deterministic golden + property tests; LLM banned from math (grep-audit test) | §4.3 |
| Junk learned schedules | Quote-verification tests + review-queue invariants (zero auto-confirm) | §4.5, §5.2 |
| Provider API drift / proxy quirks | Transport contract tests (captured wire fixtures) + live eval matrix | §4.2, §5.3 |
| Secret leakage | Sentinel-value tests across DB/JSON/logs + redaction scan | §4.6 |
| Non-technical user blocked | Scripted usability walkthroughs, ≤time budgets | §7 |
| Data loss on import/export | Round-trip byte-stability + transaction-abort tests | §4.7 |

Layers: pure-unit (domain/persistence/AI) → package integration (pipelines + StubProvider
replay) → app UI tests (XCUITest, ~8 critical paths) → **LLM eval suite** (separate axis, live
or replay) → manual usability.

## 2. Environments & tooling

- Swift Testing for unit/integration; XCTest for XCUITest; macOS 14 runner (Xcode 16).
- **CI network policy: zero external calls.** Providers reached only via `StubProvider`
  (fixture replay) or in-process URLProtocol fakes. Live eval is an explicit, flagged, human-run
  step (cost + keys).
- Determinism: injected `nowProvider`, fixed timezones (tests run in UTC), seeded RNG only in
  property tests (swift-testing `Parameterized` + 200 cases for property-style checks).
- Privacy: fixtures are synthetic or **redacted-real** (vendor names → `Test Marine LLC`,
  amounts scaled ×1.13 and re-summed consistently, hull IDs/names/phones stripped; redaction
  is deterministic and reviewed once by the orchestrator). Real unredacted documents never
  enter the repo.

## 3. Coverage targets

Domain ≥ 95% line, Persistence ≥ 90%, AI ≥ 90% (wire fixtures), Pipelines ≥ 85%, App VMs ≥ 60%
(Views via XCUITest smoke). Hard gates per work-item card override upward. Coverage is a floor,
not a goal — the named scenarios below are the contract.

## 4. Deterministic test plan (what CI enforces)

### 4.1 Domain unit
- Dedupe keys: format/punctuation/`#`-prefix/currency-string variants (WI-002 cases);
  cross-vessel same-key = allowed (key namespace includes vessel id — verify).
- Lifecycle matrix every from→to pair (legal ✓/✗).
- HoursResolver: boundary same-date, unconfirmed ignored, multi-system isolation, gaps → nil.

### 4.2 AI transport contracts
Per wire (OpenAI, Anthropic): captured request fixtures for {chat-text, chat+schema,
chat+image, chat+pdf, webSearch-requested} incl. exact headers (auth prefix, anthropic-version,
beta header), body shape, `finish_reason`/`stop_reason` mapping, listModels parse, 401/403/429(+
Retry-After)/5xx/network-timeout mapping to `KeelogError`, retry counts/backoff timing (injected
clock), insecure-URL pre-flight refusal, header redaction (sentinel key value must not appear
in any captured log line).

### 4.3 Scheduler golden matrix (~40 named scenarios, JSON fixtures)
Each trigger type alone; months+hours combined (min wins); calendarMonth wrap; anchor from
confirmed match vs baseline vs none(needsInput); hour projection: sufficient usage / <5h
remaining-unknown / meter-reset note handling / projection cap; Jan-31 +1 month = Feb last-day;
leap Feb-29 anchor; DST-boundary performed dates; warn-window edges (exactly N days);
monotonicity property test (status never softens as now advances, given fixed data).
Matcher: thresholds 0.74 vs 0.75, part-normalization (`710-22-863786A1` vs `71022 863786a1`),
auto-confirm requires all three conditions (each-removed → suggestion); type-level proof
model-assist cannot confirm.

### 4.4 Pipelines (StubProvider replay; the "no silent failure" suite)
Every fixture class → expected draft shape (counts, states, provenance pages).
Failure injection: truncated JSON (×2 → job failed, zero rows), fenced/bare-array/extra-prose
wrappers (parse OK), unknown enum value in payload (field-level needsReview, not crash),
Σ-lines≠subtotal (flag, no drop), estimate → pendingEstimate never `confirmed`, deposit-only →
`other/needsReview` per prototype rule, re-drop after confirm → dedupe refusal names original,
hour-meter proposals arrive unconfirmed, cancel mid-chunk → no partial chapter drafts,
quit/relaunch resume (WI-007/012 patterns).

### 4.5 Learning pipeline
Structure pass page-ranges vs synthetic TOC; quote verification success/failure paths; dedupe
merge across two manuals describing same interval; web lookup default-off assertion (recorder
counts zero calls); scheduleLookup invoked only for unresolved; re-learn after cancel yields
no duplicate maintenance drafts.

### 4.6 Security & privacy
Sentinel secret through settings→DB→export→logs→crash-context: must appear only in SecretStore
fake; Keychain attributes test (device-only flag); redaction middleware unit; copy-glossary
banned-word scan (WI-014); dependency-manifest audit (no remote deps).

### 4.7 Interchange
Spec fixtures §7 of docs/05 (full/minimal/unknown-enum/newer-version/forward-compat);
round-trip byte stability; merge/replace matrix; abort-mid-import leaves DB bit-stable;
non-embedded documents degrade gracefully.

### 4.8 XCUITest critical paths (8)
first-run create vessel · import invoice (stub) → review → accept → history row · add hour
reading + plausibility warning flow · status view renders seeded Overdue + Record-done flips it ·
manual learn (stub, tiny fixture) → review accept · export file lands · settings Test (stub) ✓ ·
banned-copy check on each screen pass.

## 5. LLM evaluation plan (the product-quality axis)

Live eval runs **before every release and on any prompt/schema/provider/model change**;
CI-safe replay mode runs the same scorers against recorded responses so scorer regressions
surface too. Harness = WI-015 (`make eval`, `--live` flagged, cost estimate first).

### 5.1 Invoice extraction eval
Fixtures: 6 classes × ≥3 docs (WI-015 §Deliverables). Gold annotations =
`{docClass, header{vendor,invoiceNo,date,subtotal,tax,total,paymentStatus}, lines:[{desc, part?, system, taskCode, cost±tol, isMaintenance}], hours:[{system, value, page}], bookkeeping: […]}`.

Metrics (per doc, then macro-avg):
- `class_acc` — document class exact
- `header_field_exact` per field; `date_within_1d` allowed for handwriting-ambiguity
- `total_abs_err ≤ $0.02` (else fail-doc flag)
- `line_recall` / `line_precision` — match = normalized-desc Jaccard-token-sim ≥0.82 AND
  |cost| within max($1, 1%); multi-system invoices scored **per-system** (L4 regression)
- `cost_coverage` — Σ(matched maintenance lines) vs gold maintenance subtotal ±$0.01
- `bookkeeping_exclusion` — precision on non-maintenance flags (L6)
- `hours_f1` — reading ±0.1 within ±2 pages
- `hard_failure_rate` — jobs ending `failed` (target: any failure is visible; count ≠ defect unless > 2× recorded baseline)

### 5.2 Manual/schedule extraction eval
Synthetic manual + (when available) one redacted real manual section with a human-built
checklist of every schedule statement (title, system, interval, page, quote). Metrics: schedule
`recall/precision` (interval exact-after-normalization: 100 h ≡ "one hundred hours"; "annually"
≡ 12 months), `interval_field_accuracy` (right trigger type), `provenance_validity` — quote
string found on cited page **deterministically** (hard gate 100% — this is checked by code, not
a judge), parts-index spot audit of 20 entries (number transcription accuracy ≥95%).

### 5.3 Provider matrix & regression policy
Matrix rows: {Anthropic preset model, OpenAI preset model, one OpenAI-wire proxy (e.g.
LiteLLM/Omlx-style base URL incl. `http://` allowed path)} × {vision-capable, text-only} —
capability flags verified live once per release (`probe()` results recorded in eval report).
Policy: any metric drop > 3 pts vs prior baseline on same fixture set ⇒ block release, triage
prompt-vs-model cause (diff promptVersion). Flaky docs (known-habitual-offenders list) tracked
individually, not averaged away. Repeats n=3 live, median reported; variance itself is a
tracked metric (max-min ≤ 1 doc-worth of line errors).

### 5.4 Ship gates (v1)
Per fixture class unless noted; all measured on the full set:
- `class_acc ≥ 0.95` (text-layer docs ≥ 0.98) — estimate-as-invoice is the cardinal sin (L2)
- header `invoice_no`/`date`/`vendor` exact ≥ 0.90; `total_abs_err ≤ $0.02` ≥ 0.95
- `line_recall ≥ 0.85`, `line_precision ≥ 0.90`; per-system tagging accuracy ≥ 0.95
- `cost_coverage ≥ 0.98` on matched-line sums (catches silent line drops)
- `bookkeeping_exclusion` precision ≥ 0.95
- `provenance_validity = 1.0` (deterministic code check)
- schedule `recall ≥ 0.80` / `precision ≥ 0.85` on manual eval; interval accuracy ≥ 0.90
- **hard requirement:** in replay tests, 0 rows reach `confirmed` without review-queue passage
  (product invariant, tested at §4.4/§4.5 level, not an eval stat)

Rationale: extraction imperfection is tolerable **only because** review is mandatory; gates
exist so the review burden stays small (≈ minutes/doc) rather than eliminating error — 100%
accuracy is not required, invisible error is.

## 6. Performance / NFR tests

Cold start <2s (metric: time-to-first-frame via XCTest metric); review sheet open <1s after
200-draft job; 10k work items history scroll (frame-time metric p95 < 16ms); status recompute
200 items × 5k work < 50ms; 500-doc export < 20s w/ streaming; job idle CPU 0%; memory: 200-page
learning job < 350 MB peak (leaks: Instruments note in report). Energy: no timers <1s (audit).

## 7. Usability evaluation (non-technical proxy user)

Scripted, undocumented-hell test: person who has never heard "API key":
1. First run → create vessel "Test Boat" with 2 engines: ≤3 min, 0 asks to helper.
2. Connect OpenAI preset with fresh key: ≤5 min from key-creation page (walkthrough quality
   measured); forbidden-word count in UI during flow = 0 (screen-scrape check).
3. Import provided fixture invoice → review → accept: ≤3 min; can name where each field came from.
4. Answer "which boat has overdue items and why?" from Status view alone, correctly, twice.
Pass = both 1–2 without intervention; 3–4 with ≤1 nudge. Recorded notes feed copy fixes.

## 8. Dogfood acceptance (exit criterion for v1)

Ingest the Python prototype's verified real invoice set (redacted copy provided by user;
`Eval/Fixtures/dogfood/`): SwiftUI results must reconcile to prototype's human-verified history
(64 items, Σ-spend, per-engine split, hour readings) within the §5.4 gates; every delta
individually explained (extraction miss vs gold error). Export v1 JSON from prototype-side
adapter → import into SwiftUI app → round-trip stable.

## 9. CI layout

- PR: build + all deterministic suites + StubProvider eval replay (`make eval`) — no network.
- Nightly (optional once Mac runner exists): live eval matrix `--live` w/ stored test key
  (env/Keychain on runner), report artifact, gate badge on repo wiki page.
- Release checklist: gates re-run, provider matrix probed, usability script executed,
  dogfood §8 reconciled, secret-scan (§4.6) green, App Store/notarization dry-run.

## 10. What we deliberately do NOT test

Multi-device sync/iOS/email (non-goals), provider-side correctness of web-search results
(sources are shown to humans; we verify citation *presence*, not truth), adversarial invoice
fraud detection, Vision OCR accuracy beyond "text-layer fallback yields usable text on the
scanned fixture class", localization (single-locale v1).
