# WI-012 — "Learning Vessel Features" (manual learning) + review queue

**Milestone:** M3 · **Depends on:** WI-006, WI-007 (+ WI-009 hours exist) · **Lane:** C

## Goal
FR-6: associate manuals with a vessel; background job extracts parts index + maintenance
schedule statements with verified quotes; opt-in web lookup for silent schedules; everything
lands in a human review queue. Architecture §7 is the spec.

## Deliverables
- Manuals view (per vessel): list manuals (kind badge), per-manual actions: Learn/Re-learn
  (cost estimate chip before start on big books — page count × tok estimate), web-lookup
  checkbox with plain disclosure ("Only if the manual doesn't say. Keelog searches the internet
  and always shows you where it found something."), greyed with explanation when provider
  lacks web search.
- `ManualLearning.swift` job handler:
  1. structure pass (TOC pages → chapter ranges; fallback 20-page windows w/ 3 overlap),
  2. per-chunk maintenance+parts extraction call (`MaintenanceChunkSchema`; text mode default;
     per-chunk retry ×2; cancel-at-boundary via JobContext; progress chunks),
  3. **quote verification** (normalized quote must appear in chunk text — mismatch ⇒
     needsReview + "quote not verified" flag),
  4. dedupe/merge vs existing maintenance_items (normalized title+system+interval),
  5. `ScheduleLookup` handler (kind `scheduleLookup`, opt-in): unresolved items batch → web-search
     tool per wire (arch §10) → suggestions w/ URLs, `basis=web`,
  6. drafts: `maintenance_items state=needsReview basis=manual|web` + `parts_index`
     (`state` n/a; parts are reference info).
- Maintenance review queue UI: grouped by basis; per card: title, trigger(s) editable
  (months/hours/calendarMonth), system picker, quote/source link ("Volvo Penta manual p.42" →
  opens stored PDF), Accept / Edit / Discard; bulk accept by basis=manual high-confidence;
  new-category suggestion same as WI-008 flow. Accepted ⇒ `state=confirmed`.
- Jobs panel view: progress bar, detail ("34/212 pages"), pause/resume/cancel/retry, error
  strings from KeelogError copy table.
- Tests (StubProvider fixtures — create synthetic 40-page manual fixture with known TOC +
  6 schedule statements incl. one ambiguous/no-interval): structure pass ranges, quote verify
  pass+fail paths, dedupe/merge, cancel mid-job then re-learn completes, resume from checkpoint,
  web-lookup gated off by default (test: flag absent ⇒ zero web calls recorded), scheduleLookup
  only called for unresolved, review accept persists confirmed + part index queryable.

## Acceptance criteria
- [ ] Zero confirmed maintenance items without a user tap anywhere in the flow
- [ ] Quote-provenance test: 100% of accepted manual items carry verifiable page quote
- [ ] Cancel/quit/resume leaves no duplicate drafts (dedupe by (kind,docId)+chunk hash)

## Verification
Test tails + one synthesized draft-item JSON with quote provenance.
