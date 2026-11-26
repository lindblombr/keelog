# WI-014 — Onboarding, settings, copy pass

**Milestone:** M5 · **Depends on:** WI-007, WI-008 (flows exist) · **Lane:** C

## Goal
FR-8 + design §3: a first-run experience and AI-helper setup a non-technical owner completes in
≤5 minutes, plus the app-wide plain-language copy audit.

## Deliverables
- First-run: welcome sheet → "Tell us about your boat" (name, year, engine quick-add chips
  Port/Starboard/Generator with editable names) → drop nudge. Skippable, re-showable.
- Settings ▸ "AI Helper": provider picker (Claude / OpenAI / Advanced connection…) → access-code
  secure field → **Test** (spinner → ✓ connected w/ model dropdown from WI-005 presets ∩
  WI-006 probe list, tags shown; ✗ w/ one-paragraph fix-it text per KeelogError mapping) →
  default model + optional "faster helper for quick checks" (advanced disclosure).
  Advanced connection sheet: wire-format picker, server address field w/ live validation,
  `allow insecure` checkbox (warning copy), model id field, per-endpoint delete ⇒ Keychain purge w/ confirmation.
- "What Keelog sends" disclosure screen: last 3 provider calls rendered (system prompt redacted
  to summary line + user content + doc/page counts + token/cost estimate) — reads from a
  rolling local call-log table (content stored ≤30 days, secrets never).
- Jobs panel badge + menu (⌥ access) integration; "Waiting to retry" chip.
- Copy audit: `Strings+User.swift` single source for user-facing strings; automated test scans
  for glossary-banned tokens (`model|LLM|prompt|token|API key|OCR|endpoint`) outside the
  Advanced sheet allowlist; VoiceOver labels added across review/status/settings screens.
- Vessel management screen: create/edit/archive/switch (menu bar + sidebar), archived section.
- Tests: onboarding creates vessel+systems end-to-end (headless VM), Test button flow w/
  StubProvider happy+unauthorized+insecure variants, code never leaves SecretStore (sentinel),
  copy-scan test green, disclosure screen redacts correctly (fixture call log).
- XCUITest: onboarding → import-menu presence → settings Test with stub ⇒ ✓ state renders.

## Acceptance criteria
- [ ] Fresh install → first vessel + "no AI, manual mode" usable in ≤3 screens
- [ ] Anthropic and OpenAI preset setup each ≤5 steps to ✓ (scripted walkthrough in report with screenshots)
- [ ] Copy-scan + redaction tests green

## Verification
Test tails + step count table for both provider setups.
