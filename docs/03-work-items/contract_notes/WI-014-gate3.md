# WI-014 contract notes — Gate 3 (File ▸ Export/Import, money sweep, VoiceOver, UI test)

Landed with commit at gate 3 (2026-11-26). Hosted `KeelogAppTests`:
94/94 (19 suites). Persistence 108/108, Pipelines 45/45 (glossary scan
covers every new App file; `*Advanced*` allowlist keeps
AdvancedConnectionSheet.swift the documented exemption).

## Export / Import (WI-010 deferral closed)
- File ▸ Export Vessel Data… (⌥⌘E) → `DataTransferViewModel.prepareExport`
  (Exporter, all-vessel scope) → report sheet: what's inside, byte size,
  plain-language notes (unassigned docs skipped / extractions written as
  null / missing stored files / 200 MB embedding warning) → *only then*
  `.fileExporter` opens the save panel.
- File ▸ Import Vessel Data… (⌥⌘I) → JSON picker → `beginImport` **plans
  only** (dry-run). The sheet renders counts per entity, skip/reject
  reasons, merge/replace picker (re-plans on change, replace carries its
  own warning), and the Import button appears *only* when
  `plan.canCommit`. `commitImport` is the sole write moment; a failed
  commit leaves the DB untouched and says so.
- Hosted proof (`DataTransferTests`): export produces canonical bytes;
  plan leaves the target DB byte-for-byte unchanged; commit lands the
  rows; re-import = all skips; junk file = plain refusal, nothing moved.

## Money (single helper, USD v1)
`UserCopy.money(_:)` is the one home. `historyMoney` delegates to it;
`InvoiceReviewPane.money` (the last stray `.formatted(.currency…)` in
App) now delegates too.

## VoiceOver
Sentence labels added (all via Strings+User): review row's
count-as-maintenance toggle (both states), AI-helper code field, Test
button, reading-helper picker. Job waiting chip / onboarding panes got
theirs in gates 1-2. Due-date text in the status board already spells
urgency in words (color is a redundant accent only) — verified, no change.

## Gated XCUITest (compiles; self-skips without KEELOG_UI_TESTS_ENABLED=1)
`OnboardingSettingsUITests` walks the whole card flow: fresh root →
welcome → boat name → nudge → File menu Export/Import present →
Settings ▸ AI helper Test button renders and answers the ✗ paragraph.
Also new: `UITestSupport.dismissOnboardingTourIfNeeded` — every older
gated UI test now clears the first-run tour after launch (they predate
it). Runner *execution* stays blocked while the GUI session is locked
(LocalAuthentication -4; ENV-NOTES) — screenshots: blocked-not-faked.
