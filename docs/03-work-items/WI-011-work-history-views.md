# WI-011 — Work history views + manual entry

**Milestone:** M2 · **Depends on:** WI-008 · **Lane:** A

## Goal
FR-4: the vessel's maintenance history — list, detail, filters, totals, manual "+ Add work done",
document click-through.

## Deliverables
- History view: table (date, system, description, part, task, cost, source badge,
  "≈N h at service"), sort by any column, filters (system multi, date range presets
  90d/1y/all, task group, text search — SQLite FTS optional; LIKE fine at v1 scale),
  group-by system/date toggle, header stats (item count, maintenance spend excl.
  bookkeeping/non-maintenance per L6).
- Detail sheet: all fields editable (edits are first-class truth — set `updated_at`, keep
  provenance), source document "Open document" (reveal stored file via `NSWorkspace`,
  sandbox: security-scoped copy or stored-path open — document chosen), "Show what Keelog read"
  (provenance quotes), delete with undo (view-model undo buffer).
- "+ Add work done" sheet: system, performed date (default today), description, part #, qty,
  costs (all optional except date+description), task picker (+ "add category"), optional new
  hour reading inline; creates `source=manual, state=confirmed`.
- Bookkeeping/`pendingEstimate` visibility: muted section "Not counted as maintenance" (expandable).
- Empty states + plain-language copy per glossary.
- Tests (view-model level): filter combination matrix against seeded :memory: DB, totals
  exclude `isMaintenance=false` + `rejected`, search hits description+part, manual-create
  appears immediately with hours-at-service computed, delete-undo restores.
- XCUITest: open History, apply system filter, add manual item via sheet, assert row.

## Acceptance criteria
- [ ] Bookkeeping rows never appear in totals or default list
- [ ] Every row traces to confirmed extraction or manual entry (data test)
- [ ] 10k-row history scrolls smoothly (dev-profile timing noted in report)

## Verification
Test tails + timing note.
