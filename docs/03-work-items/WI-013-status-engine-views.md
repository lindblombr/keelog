# WI-013 — Status engine (Scheduler + Matcher) + Status view

**Milestone:** M4 · **Depends on:** WI-004, WI-009, WI-012 · **Lane:** C

## Goal
Architecture §8/§9 in code + the "Upcoming / Due now / Overdue" experience (FR-7). This card
makes the whole product trustworthy.

## Deliverables
- `Scheduler.swift` (domain, pure): full algorithm — anchor selection (newest **confirmed**
  match → baseline → nil⇒needsInput), triggers (months/hours/calendarMonth), hour→date
  projection with usage-rate rule (≥5h/90d trailing, cap +2× interval; else "N h remaining"),
  `next_due = min(defined)`, warn window, statuses `overdue|due|upcoming|needsInput|disabled`.
  Calendar arithmetic via `Calendar(identifier:.gregorian)` w/ injected `now` — golden tests
  incl. Jan-31 +M months, Feb-29 leap, DST-day anchors, year boundaries.
- `Matcher.swift` (domain, pure): scoring per arch §9; **API type-enforces** that model-assist
  output cannot set `confirmed` (separate types `MatchSuggestion` vs `ConfirmedMatch`).
- `Matching.swift` (pipeline): on accept of work items (hook from 008/011) + on schedule accept
  (012) run deterministic pass; exact part-number+same-system+same-task auto-confirms ONLY when
  all three hold; else suggestions table → "Is this the same job?" cards; optional batched
  model-assist pass (settings toggle, default off; ≤50 pairs/call, schema `[{workItemId,
  maintenanceItemId, match, why}]`).
- Status view: three sections sorted by urgency; per card: title, system, due expression
  ("overdue by 18 h" / "due in 12 days" / "92 h remaining"), last-done evidence (date + source
  doc link), basis badge ("Your manual, p.42" / "Found online: …" / "You set this"); actions:
  **Record done** (sheet: date, hours reading inline optional ⇒ creates confirmed work item +
  hour entry + auto-confirms match ⇒ immediate recompute), Snooze 30d (sets warn adjust w/ note),
  Disable, Edit schedule (all interval fields + warn days); needsInput cards w/ "Tell Keelog"
  (baseline date/hours entry).
- Recompute on any relevant edit (view-model observation; no stored denormalization), <50ms for
  200 items × 5k work items (report timing).
- Tests: golden JSON fixture matrix (~40 scenarios: each trigger type, missing data variants,
  multi-trigger min-wins, projection cap, leap/DST edges, reset-meter w/ note), status monotone
  property test (advance `now`, never regress overdue→due), matcher thresholds, auto-confirm
  guard (2-of-3 match ⇒ suggestion not confirm), model-assist type-can't-confirm (compile-time
  evidence in report), record-done round trip (item flips to upcoming incl. new hours anchor).

## Acceptance criteria
- [ ] Golden suite green; zero floating point/Date ambiguity (all via injected now)
- [ ] No UI path exists where an unconfirmed suggestion affects a due date (code review + test)
- [ ] LLM does zero arithmetic (grep audit test: Scheduler/Matcher files contain no AI imports)

## Verification
Test tails, timing note, grep-audit output.
