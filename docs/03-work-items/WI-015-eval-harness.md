# WI-015 — Eval harness (KeelogEval CLI) + golden fixtures

**Milestone:** M5 (start fixtures early — parallel with M1) · **Depends on:** WI-006 · **Lane:** B

## Goal
Build the measurement system from docs/04: a CLI that runs the real extraction/learning
pipelines against golden fixtures for any provider/model, scores them, and exits non-zero on
gate violations; plus the curated fixture set with gold annotations.

## Deliverables
- `Eval/Fixtures/invoices/` — 6 classes × ≥3 docs each (redact real docs if provided by the
  orchestrator; else author synthetic in the prototype's documented shapes: Coastal-Wave
  QuickBooks, Southeastern DocuSign RO, estimate, deposit-only, multi-system mixed, scanned
  image invoice) + `gold/*.json` per docs/04 §5 schema (header fields, line set w/ tolerance
  bands, system tags, class, bookkeeping list, hour meters, Σ-subtotal relation).
- `Eval/Fixtures/manuals/` — synthetic 40-page manual w/ known TOC + 6 schedule statements +
  1 no-interval; gold checklist w/ page+quote spans.
- `Eval/Suite/`: `extraction` runner (drives `ImportPipeline.ingest` headless against
  StubProvider replay in CI mode, or live provider via `--provider/--model/--base-url` +
  keychain/env key), `manual` runner, scorers (header exact/±1d date, total ±$0.02, line
  precision/recall w/ desc-similarity ≥0.82 + cost ±$1, class acc, hours F1, Σ-relation),
  gates as constants matching docs/04 §6. Report: JSON + human table; exit code per gate.
- Cost guard: `--live` requires explicit flag; prints estimated token/price before running.
- Determinism: n=1 per doc in CI mode; `--repeats 3` for live regression reports (median).
- Wire into `make eval` (+ CI job runs StubProvider mode only — zero network, zero key).
- Tests: scorers unit-tested (gold vs perturbed extracts), gate logic, report golden.

## Acceptance criteria
- [ ] `make eval` green offline in <2 min on fixture set
- [ ] Live run demonstrated once against at least one configured provider (orchestrator supplies key at run time; results pasted in report; failures are findings, not blockers for this card)
- [ ] Adding a fixture = drop files + gold JSON, zero code changes

## Verification
`make eval` output tail (offline) + one live run report.
