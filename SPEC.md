# Keelog — Specification

**Version:** 1.0.0
**Date:** 2026-12-06
**Status:** Active. Implementation: the Mac app (this repo) is feature-complete
against the v1 design (schema v8, multi-system work items, parts, manuals,
eval harness). The normative requirements live in `docs/01-design.md`
(product design, v1.0) and `docs/02-architecture.md` (modules, data model,
ADRs); this file is the spec-status and requirement-index document required
by the lab4t governance standard (lab4t-web `SPEC.md` §7.2, GOV-1).

**Spec format:** lab4t SPEC standard v1 — RFC 2119/8174 levels (MUST/SHOULD/MAY),
stable area-prefixed requirement IDs, EARS-style testability.

---

## 1. Vision & scope

Keelog is a macOS SwiftUI app for boat owners that turns paper chaos into a
maintenance program: drop in vendor invoices and the app reads them and logs
the work; import manuals and it learns the vessel's schedule; a deterministic
status view shows what's upcoming, due now, or overdue. The AI is invisible
plumbing — the user never sees "LLM", "model", "prompt", or "token", and every
AI-produced fact carries a plain-language source and needs a human tap.

**Non-goals (v1, per docs/01-design.md §4):** iOS/iPadOS, multi-user sync,
accounts/cloud, parts price tracking beyond curated web-lookup offers,
automated schedule changes without confirmation.

## 2. Requirement index (normative detail in docs/01-design.md §5)

| ID | Level | Requirement (summary — full text in docs/01-design.md) |
|---|---|---|
| FR-1 | MUST | Vessels & systems: multiple vessels; owner-owned system lists (add/rename/recategorize/reorder, guarded delete; quick chips are seeds only) — §18 ruling. Work items associate with MULTIPLE systems (schema v8 `work_item_systems`). |
| FR-2 | MUST | Document import: PDF/JPEG/PNG/TIFF/HEIC invoices, estimates, deposits, manuals; classifier distinguishes them; the same invoice re-dropped never double-logs (dedupe key vendor|invoice_no|invoice_date|total). |
| FR-3 | MUST | Extraction: text layer first (PDFKit), vision/OCR only when a page yields ~0 characters; structured output with schema enforcement; hard failure on truncation — never silent salvage. |
| FR-4 | MUST | Work history: every line item carries a system tag; collapsing mixed invoices is a defect; bookkeeping rows flagged non-maintenance, excluded from history but retained. |
| FR-5 | MUST | Hour meters: readings harvested from documents, logged by date, referenced by work items; interval math is deterministic code, never model arithmetic (lesson L5). |
| FR-6 | MUST | Manuals & learning: variant-aware scope-check up front; the owner picks the engine actually on the boat; learning extracts parts + schedules; web lookup only when the manual is silent. |
| FR-7 | MUST | Status: Upcoming / Due now / Overdue computed deterministically from logged work + hour readings, with evidence (document → page → quote) on every determination. |
| FR-8 | MUST | AI helper: Anthropic + OpenAI-compatible providers, custom host/port; keys in the login Keychain only, never exported; reasoning channel disabled on both wires. |
| FR-9 | MUST | JSON import/export per docs/05-json-interchange-v1.md; storage-local schema additions never change interchange v1 bytes. |
| FR-10 | MUST | Privacy: all data local; nothing leaves the machine except the configured provider calls; Activity Log tape is redacted and memory-only. |
| FR-11 | MUST | Reliability: jobs queue with idempotent enqueue, cooperative cancellation, honest failure surfacing; UI stays responsive (blocking work off the main thread). |
| FR-12 | MUST | Web safety: web content is untrusted data; deterministic SSRF/URL/content/part-number validation refuses unsafe output before storage; provenance and human review remain — `docs/security/web-search-hardening.md`. |

## 3. Hard constraints (fleet-level, per README)

| ID | Level | Requirement |
|---|---|---|
| KC-1 | MUST | Zero third-party runtime dependencies — Apple frameworks only (SwiftUI, PDFKit, Vision, Security, libsqlite3). CI-enforced via `Scripts/audit-deps.sh`. |
| KC-2 | MUST | Build from source only; no binaries distributed (lab4t standard GOV-8). Prerequisites: macOS 15+, Xcode toolchain, XcodeGen (`brew install xcodegen`). |
| KC-3 | MUST | Release builds carry no `get-task-allow`; Debug menu gated; secrets scrubbed (SecretRedaction) before any os_log. |

## 4. Milestones

| M | Scope | Exit criteria |
|---|---|---|
| K1–K5 | Foundation → domain → persistence → AI → pipelines (work items WI-001..WI-012) | All lanes landed with hosted tests + eval PASS — **DONE 2026-11-26..28** |
| K6 | Eval harness (KeelogEvalKit, gold fixtures, 14 gates) | `make eval` PASS with provenance checks — **DONE 2026-11-29** |
| K7 | Usability wave + parts + multi-system + icon | Schema v5→v8, parts list, multi-system credits, app icon — **DONE 2026-11-28..29** |
| K8 | Product presence (site page + releases) | lab4t-web integration — **DONE 2026-12-06** |

## 5. Decision log

1. **SwiftUI successor to the Python prototype (2026-11-23):** the prototype
   ran the real workflow against a 2007 Sea Ray 280; its 11 lessons (L1–L11,
   docs/01-design.md §2) became product requirements, not implementation
   details.
2. **Deterministic schedule core (L5):** LLMs computing due dates produce wrong
   arithmetic; all date/hour math is code. The AI extracts and maps only.
3. **Keychain-only keys:** API keys never exported, never in config files;
   login-Keychain path with honest error copy (-34018 root-caused via env-gated
   selftest).
4. **Storage-local schema evolution:** schema versions add columns locally;
   JSON interchange bytes stay stable so old exports remain valid.