# WI-015 — eval harness (KeelogEvalKit): contract notes

Audience: lanes that run, extend, or gate on the eval harness. Read
`contract_notes/WI-008-invoice-extraction.md` first — this consumes, never
reinvent, its fixture/recording layout.

## 1. Packaging (binding)

* Standalone SwiftPM package `Packages/KeelogEvalKit` (library + executable
  `keelog-eval`). Rationale: `swift run`/`swift test` work headless without
  the Xcode workspace, without `xcodegen`, and without importing the
  non-package App target. Path-deps: Domain, Persistence, AI, Keychain,
  Pipelines — nothing else. No third-party deps ever.
* Run: `swift run --package-path Packages/KeelogEvalKit keelog-eval …`
  Tests: `swift test --package-path Packages/KeelogEvalKit`.
  CI entry: `make eval` (replay; zero network; exit 1 = gate violation,
  2 = config/harness error, 0 = pass). `EVAL_ARGS` forwards CLI flags.
* `Eval/Suite/main.swift` (workspace `KeelogEval` tool placeholder) is
  UNTOUCHED and compiles nothing new. `Eval/main.swift` is a 3-line launcher
  importing KeelogEvalKit for the lane that later adds
  `packages: KeelogEvalKit` to `project.yml`; until then no workspace target
  sources it (the KeelogEval target sources `Eval/Suite` only).

## 2. Fixture layout (adding fixtures = zero code changes)

* Invoices `Eval/Fixtures/invoices/`: gold files are the discovery unit.
  `<name>.pdf|png` + `stub_recordings/<name>.stub.json` (WI-008 recording) +
  `gold/<name>.gold.json` (§5.1 annotation: docClass, textLayer, header
  fields, lines[{desc,part,system,taskCode,cost,isMaintenance,page}],
  hours[{system,value,page}], bookkeeping desc ids, per-fixture notes).
  A gold whose document or recording is missing is a hard discovery error —
  never skipped (a skipped fixture would fake a green gate).
* Manuals `Eval/Fixtures/manuals/`: `sea_ray_280_manual.pdf` (40 pages,
  cover/TOC/content, six schedule statements incl. one deliberately
  interval-less) + `gold/sea_ray_280_manual.gold.json` (ManualGold checklist
  §5.2). Regenerate both with
  `swift Packages/KeelogEvalKit/scripts/make_manual_fixture.swift` (run from
  repo root). Invoice gold derives from
  `Packages/KeelogEvalKit/scripts/gen_invoice_gold.py` (recordings +
  generator ground truth). Never hand-edit gold; regenerate.
* Deviation accepted on card §Deliverables "6 classes × ≥3 docs": the WI-008
  wave shipped six documents total (finalInvoice×3 incl. scan + multi-system,
  estimate, deposit, hours-bearing). The harness scores whatever exists;
  drop more triples in to extend coverage — no code change.

## 3. What replay actually runs (never a mock)

`EvalHarness.runInvoiceFixture` composes the product path in-process exactly
like the WI-008 pipeline tests: `SQLDB.openMemory()` + migrations + real
repos + a FRESH `StubProvider(fixtureFile:)` per run + `JobQueue` with the
`invoiceExtract` handler registered from KeelogPipelines +
`ImportPipeline.ingest`. Rows are read back from SQLite into `ExtractedDoc`
and scored against gold. Live mode swaps the provider source only
(`--live --base-url --model --key-env NAME`); the harness takes the NAME of
the key env var, never a value, and prints the token/price estimate before
the first call (cost guard, card §"Cost guard").

## 4. Provenance policy (two deterministic tiers — flag for WI-008 lane)

docs/04 §5.4 `provenance_validity = 1.0` is enforced by
`ProvenanceCheck` (code, never a judge):

* **Line claims: strict** — contiguous token run on the CITED page.
* **Header/class claims: layout-spanning tier** — contiguous on cited page,
  else ordered token subsequence of the cited page (PDFKit reflows
  multi-column text), else present anywhere in the document (cited-page
  mismatch recorded as a soft `provenanceNotes` entry, gate-neutral).

Why the tier exists: the SHIPPED WI-008 recordings themselves cite header
fields on page 2 where the text actually sits on pages 1/5
(deposit_only_4471, multi_system_mix_771, southeastern_ro_5412), quote
"SUBTOTAL 709.5"/"897.0" against printed "709.50"/"897.00" (float-format
artifact in the recording generator), and one estimate class-quote spans a
layout gap. Recordings are a frozen contract, so gold was NOT bent around
them and they were NOT edited — **flagging for the next fixture wave**: fix
`Scripts/make_invoice_stub_recordings.py` page citations (header block page
per fixture, not hardcoded 2) and money formatting ("%.2f"), then delete
the soft tier if all claims pass strict.
Normalizer rules (both tiers): upper-case; thousands commas transparent;
in-number decimals kept so numeric tokens compare by value
("709.5" ≡ "709.50"); ISO `YYYY-MM-DD` header-date special case.

## 5. Gates & report (constants live in `Gates.swift`)

§5.4 ship gates as `GateSet.defaults` with the per-class override
`class_acc(text-layer) ≥ 0.98`; the replay hard invariant
`no_auto_confirmed_rows == 0` gates every CI run; §5.1 hard-failure "count
≠ defect unless > 2× recorded baseline" is `hardFailureMaxDocsReplay = 0`
for replay (recorded baseline 0). Metrics aggregate macro per doc except
provenance and system tags (micro, per §5.1 note). Human table → stderr,
JSON report → stdout (pure JSON under `make eval`; include `probe()`-style
provider/capability + token estimate-vs-actual fields so the §5.3 matrix
rows can be recorded from the report itself). Repeats: `--repeats n`,
median per metric + `lineErrorSpread` (variance metric §5.3), n=3 live.

## 6. Eval-side findings worth keeping in the product lane's eye

* Scorer units: swift-testing 2074 (Xcode 27 beta) mis-evaluates
  `#expect(!f(.init(…), .init(…)))` — hoist implicit-member args to locals
  before negating inside macro arguments (see ManualScorerTests note).
* `IntervalNormalization` keeps numeric/word quantities ahead of adverbs so
  "every 100 operating hours or annually" normalizes to 100 hours primary
  (the gold carries `monthsFallback: 12`), matching §5.2 intent.
