# WI-009 — Engine hours tracking

**Milestone:** M2 · **Depends on:** WI-008 (history rows exist) · **Lane:** C

## Goal
FR-5: hour-meter log per system with manual entry, plausibility warnings, confirmation flow for
extracted proposals, and hours-at-service references surfaced on work items.

## Deliverables
- Hours view (per vessel): table by system — reading, date, note, source badge, confirmed
  checkmark; "+ Add reading" sheet (system, hours, date, note); edit/delete.
- Unconfirmed extracted proposals (from WI-008) shown inline with "Confirm / Dismiss" and the
  provenance quote; also batch: "Confirm 3 new readings from invoice 9396".
- Plausibility: new/edited reading < previous confirmed for that system ⇒ amber
  "Lower than your last reading (412.0 h on 2026-06-05) — meter reset? Yes, reset / No, fix it"
  (reset sets `note="meter replaced/reset"` + confirms; fix opens editor). Never silently accept.
- `HoursResolver` integration: history rows show "≈412 h at service" or "hours unknown";
  recalc on hour/date edits (view-model level; no stored denormalization except the loose ref
  computed at query time).
- Sort/search by system; hour trend listed (latest reading big number per system on vessel home).
- Tests: resolver recompute cases (date edit of a work item picks different reading; unconfirmed
  ignored), plausibility matrix (higher ok, lower warns, equal = ok-but-note, first-reading no warn),
  confirm/dismiss persistence, deleted document cascades proposals sensibly (unconfirmed
  proposals vanish; confirmed readings stay — they're facts about the meter, not the invoice).

## Acceptance criteria
- [ ] Unknown hours never render as 0 or fabricated (tests assert nil-render "hours unknown")
- [ ] Extracted proposals inert until confirmed
- [ ] Reset warning blocks silent bad data

## Verification
Test tails.
