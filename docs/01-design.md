# Keelog for Mac — Product Design Document

Status: v1.0 draft for approval · 2026-11-23 · Codename "Keelog" (renamable)

## 1. Summary

A macOS SwiftUI app for boat owners that turns paper chaos into a maintenance program:

- **Drop in vendor invoices** (PDF/JPEG/PNG/TIFF/HEIC) — drag-and-drop or File ▸ Import Invoice… — and the app reads them and logs the work done.
- **Multiple vessels**, each with its own history, engines/systems, hour meters, documents, and maintenance schedule.
- **Manuals** (owner's, engine, generator, parts) can be associated with a vessel; a background **"Learning Vessel Features"** job extracts parts and maintenance schedules from them, falling back to a web lookup only when the manual is silent.
- **Engine runtime hours** are tracked by date and loosely referenced by every logged work item ("the port engine had 412 h when the manifold was replaced").
- A **Maintenance Status view** shows every schedule item as **Upcoming / Due now / Overdue**, computed deterministically from logged work + hour readings.
- **All vessel data imports/exports** to a versioned JSON format.

The AI is invisible plumbing. The user never sees the words "LLM", "model", "prompt", or "token". Every AI-produced fact carries a plain-language source ("From page 4 of Coastal Wave invoice 9282", "From your Volvo Penta manual, page 42", "Found online: volropenta.com…") and lands in a **review queue** until the user taps to accept it.

## 2. Background & prior art (design inputs)

This product succeeds the `keelog` Python prototype, which already ran the real workflow
against a 2007 Sea Ray 280 (port/starboard Volvo Penta + Onan genset) and ~64 real work
items from two vendors. The prototype taught us which behaviors are product requirements,
not implementation details:

| # | Prototype lesson | Becomes requirement |
|---|---|---|
| L1 | PDFs with a text layer extract cheaply & reliably; vision is costly and error-prone | Extract text layer first (PDFKit); only rasterize+OCR/vision when pages yield ~0 characters |
| L2 | Estimates masquerade as invoices (signature blocks, rows that don't sum); deposits are bookkeeping, not work | Document classifier: final invoice / estimate / deposit / manual / unknown. Estimates and deposits are logged but **never** counted as performed work |
| L3 | The same invoice re-dropped must not double-log | Dedupe key `vendor|invoice_no|invoice_date|total`; refuse with a friendly "Already imported" message |
| L4 | One invoice mixes port, starboard, genset, hull work | Every line item carries a system/engine tag; collapsing is a defect |
| L5 | LLMs computing due dates produce wrong arithmetic | **All date/hour interval math is deterministic code.** The AI only extracts text facts and maps descriptions to a task taxonomy |
| L6 | Bookkeeping rows (shop supplies, marina fees, service calls, deposits) pollute maintenance history | Flagged non-maintenance, excluded from history/stats, but retained and reviewable |
| L7 | Hour-meter readings are embedded in repair-order unit records (`Odom/Hrs In`, `GENSET HRS`) | Extraction harvests hour readings and proposes hour-log entries (user confirms) |
| L8 | Filenames lie ("Invoice 9396 Invoice 9282" held only 9396) | Classification reads header fields; filename is metadata only |
| L9 | Model output alternates between `{"items":[…]}` and a bare JSON array; truncation silently zeroes confidence | Structured output with schema enforcement, tolerant normalization, hard failure on truncation — never silent salvage |
| L10 | Low-confidence classifications must be human-correctable in-place, then the taxonomy grows | Every field is editable; new task categories proposed by the AI enter the taxonomy only after user acceptance |
| L11 | Users trust numbers that cite their own documents | Provenance (document → page → quoted text) on every extracted/suggested field |

## 3. Target user & the plain-language principle

**Persona:** a boat owner, 40–70, comfortable with email and photos, not with terminals,
APIs, or anything "AI". Buys things on the internet; has an OpenAI or Claude account, or is
willing to get one. Possibly a second family member runs a second household boat.

**The plain-language principle (binding on all UI copy):**

| Never show | Show instead |
|---|---|
| LLM, model, prompt, token, temperature | "AI helper" / "smart setup" |
| API key, bearer, endpoint | "Access code", "Connection" (advanced screen may say "Server address") |
| Extraction confidence 0.62 | Needs-check badge: "Please double-check this" |
| OCR/vision | "Keelog read this document" |
| Hallucination risk | "Keelog suggests — tap to accept" (nothing applies without a tap) |

First-run experience must be completable by a person who has never heard of AI:
pick your boat type → drag in an invoice → follow the prompts → done, with an optional
"Smart Setup" step ("Paste the code OpenAI/Claude gave you and Keelog can read documents for you").
**The app is fully usable with no AI configured**: manual work-item logging, manual
maintenance items, hour tracking, export all work offline.

## 4. Goals / Non-goals

### Goals (v1)
- G1: Invoice-to-logged-work in under 3 minutes per document, including user review.
- G2: Trustworthy maintenance status (upcoming/due/overdue) with visible evidence.
- G3: Zero third-party runtime dependencies; App Sandbox-compatible.
- G4: Complete, documented JSON portability (no lock-in).
- G5: Multi-vessel from day one — every record scoped to a vessel.

### Non-goals (v1) — explicitly deferred
- iOS/iPadOS (architecture stays SwiftUI-portable; ship macOS only).
- Email harvesting / automatic invoice fetching (the Python prototype proved this is a separate product; documents arrive manually).
- Multi-device sync / iCloud sharing.
- Expense-accounting features (tax categories, payment schedules). We store payment status and cost per line — nothing more.
- Calendar/ICS export of due items (stretch, post-v1).
- Parts inventory/store ordering.
- Machine learning done locally on the Mac.

## 5. Functional requirements

Each FR lists its acceptance criteria (AC) — these are directly reused by the test plan.

### FR-1 — Vessels & systems
- Create/edit/archive vessels: name, make, model, year, hull ID, notes.
- Per vessel, a list of **systems** — quick-add presets: Port engine, Starboard engine, Generator, Drive train, Hull & bottom, Electrical, Fuel, Steering, Safety, Other — each nameable (e.g. "Port — Volvo Penta 5.7").
- Import/drop with no current vessel (or "always ask" on, default) prompts: "Which boat is this for?" with **pick existing** or **create new** (name + engine quick-add) in one sheet.
- **AC:** all data (documents, work items, hours, schedules) is scoped to exactly one vessel; switching vessels switches every view; no cross-vessel leakage in lists, stats, or status.

### FR-2 — Document import
- Drag-and-drop onto the app window, and File ▸ Import Invoice… (plus Import Manual…, accepting PDF, JPEG, PNG, TIFF, HEIC; multi-select).
- Files are **copied into the app's document store** (content-addressed by SHA-256) — moving or deleting the original never breaks the app.
- Duplicate documents (same SHA-256) are refused with "Already imported (in *Vessel*, *date*)".
- Invoices already logged (dedupe key `vendor|invoice_no|date|total`) are refused as re-imports with the match shown.
- New vessel flow (FR-1) triggers here when needed.
- **AC:** dropping a supported file always yields either an import or a specific, friendly refusal; nothing silently vanishes.

### FR-3 — Reading documents (extraction)
- Text layer tried first via PDFKit; pages yielding ~0 chars are rasterized and read via on-device Vision OCR and/or the configured AI helper's vision.
- The AI helper classifies the document (final invoice / estimate / deposit-only / manual page-set / unclear) using header evidence, not filenames.
- From invoices, extract: vendor, invoice #, date, subtotal/tax/total, payment status, and **line items** (description, part number, qty, unit/line cost, system tag port/stbd/genset/hull/general, suggested task category).
- Bookkeeping lines (shop supplies, service call, marina fees, deposits, convenience fees) are flagged non-maintenance: retained, excluded from maintenance history.
- Hour-meter readings in the doc (e.g. `Odom/Hrs In`, `GENSET HRS`) are harvested into **proposed hour-log entries**.
- Estimates/deposits: recorded as documents; their lines become *pending* items clearly excluded from "work done" until the final invoice (or the user) confirms.
- All extracted items land in a **Review sheet** — grouped, with provenance ("from line 3, page 4"), pre-filled edits allowed, "Accept all / Accept these / Fix" actions. Nothing enters the official history until accepted.
- No AI configured: the document is stored, and the user can enter work items manually attached to it.
- **AC:** per the eval thresholds in docs/04 (totals exact or flagged; document class ≥95% correct on the golden set; every failed extraction surfaces as an explicit "couldn't read this" state, never a silently empty log).

### FR-4 — Work history
- List view of logged work items: date performed, system, description, part, cost, source document (click-through to the stored file), hours-at-service.
- Sort, filter (system, date range, task category, vessel), text search. Group-by-system / group-by-date toggle. Per-vessel totals (count, spend) in the header.
- Manual "+ Add work done" for jobs done without an invoice (owner-applied anodes, etc.) — required for the status engine to be trustworthy.
- Edit any field any time; edits are first-class (the AI's guess is a draft, the user's edit is truth).
- **AC:** every work item traces to (a) an accepted extraction or (b) manual entry; deleting a document offers to keep/remove its derived items.

### FR-5 — Engine runtime hours
- Add hour-meter readings: system + reading + date + note; source is manual or extracted-from-document (proposed, confirmed).
- Hour log table per system, sorted by date, with plausibility warnings (new reading < previous reading ⇒ "Meter looks reset/replaced — confirm?").
- Every work item is **loosely referenced** to hours: stores the latest reading at-or-before its performed date for that system (shown as "≈412 h at service"). Re-lookup happens when hours or dates are edited.
- **AC:** missing hour data yields "hours unknown", never a fabricated number; hour-based schedule items can't be computed without data and degrade to date-based or "needs your input".

### FR-6 — Manuals & "Learning Vessel Features"
- Import manuals (owner's, engine, generator, parts, wiring…) associated with a vessel, tagged by kind.
- Per manual, start **Learning Vessel Features** — a background job that:
  1. maps document structure (TOC/sections/chapter page ranges),
  2. extracts a **parts index** (name, part number where printed, systems) — informational,
  3. extracts **maintenance schedule statements** ("Change engine oil and filter every 100 hours or annually, whichever occurs first") into draft maintenance items with interval type (hours / months / annual-calendar), scope (which system), and **provenance: document, page, verbatim quote**.
- **Web fallback is opt-in per manual** (default off, plainly disclosed). When allowed, items with no manual-stated schedule may be looked up online *only if the chosen AI helper supports web search*; suggestions carry source URLs and land in the review queue like everything else. Unsupported helper ⇒ the option is greyed with a one-line explanation.
- The job is a **real job**: appears in the Jobs panel with progress (pages processed), pause/cancel/retry; survives app quit (resumes); per-chunk requests with cancel-at-boundary; multiple jobs queue per vessel.
- All learned content lands as **drafts in the maintenance review queue**: user accepts/edits/discards. Accepted items are marked with basis (Manual / Online / You).
- **AC:** cancelling mid-job leaves the manual re-learnable; page-quoted provenance is verifiable (quote text present on cited page — enforced by tests); zero auto-applied schedules.

### FR-7 — Maintenance status (Upcoming / Due now / Overdue)
- Each accepted maintenance item has interval rules: every *N* hours, every *M* months, and/or calendar (e.g. "each April"), a warning window, and applicable system.
- Due computation (see §7) is pure deterministic code. The AI's role is limited to **matching** logged work items to schedule items:
  - deterministic matches first (identical part numbers; same task category + system),
  - AI-suggested matches shown as "Does *'Replace impeller, port'* count as *'Water pump impeller, 200 h'*?" with one-tap yes/no. AI never auto-applies a match except exact part-number + same-system coincidence.
- Status view: three sections (Overdue, Due now, Upcoming), each item showing next-due date/hours, the last-done evidence with link, and basis/provenance. Per-card actions: **Record done** (creates work item + optional new hour reading), Snooze, Disable, Edit schedule.
- Items whose schedule or baseline can't be determined appear as "Keelog needs your input" rather than a fake date.
- **AC:** recomputes instantly on any edit; same inputs ⇒ same statuses (golden tests); no AI inference in the math path.

### FR-8 — AI helper setup (providers, models, keys)
- Simple path: Settings ▸ "AI Helper" ▸ pick "Claude (Anthropic)" or "OpenAI" ▸ paste access code ▸ **Test** (green check or plain-language fix-it). Default model preset per provider; model chosen from a list of tested, tagged names ("Best for reading documents", "Fastest") — for common providers the list is fetched from the provider and reconciled with a curated preset list.
- Advanced path (collapsed by default): custom "Connection" = wire format (OpenAI-style or Anthropic-style) + server address (`http(s)://host:port/prefix`) + access code + model ID(s). Cleartext `http://` requires an explicit "Allow insecure connections on my network" toggle (per provider, stored with the endpoint, off by default; enables ATS exception only while present).
- Access codes stored **only** in the macOS Keychain (device-only, never synced, never in export, never in logs/diagnostics).
- Two roles behind one switch: one helper model does document reading and text tasks by default; an optional separate "faster helper" for small classification tasks (advanced only).
- Per-provider capability flags (vision, PDF input, web search) fetched/tested and used to enable/disable features honestly.
- **AC:** with no helper configured, the app is 100% usable (manual mode); key never appears in any file except the Keychain; removing a provider deletes its Keychain item.

### FR-9 — JSON import/export
- Export **all data or one vessel**: vessels, systems, documents (embedded base64, optional toggle), invoices, work items, hour entries, manuals, parts index, maintenance items, matches, hour-linked references. Never secrets, never app settings.
- Import per the versioned spec (docs/05): schema-version check, merge or replace modes, content-hash document dedupe.
- Round-trip guarantee: export → import into fresh store → export produces byte-identical canonical JSON (test-enforced).
- **AC:** spec conformance fixtures; unknown-newer-version refused; unknown extra fields ignored (forward compat).

### FR-10 — Privacy & data handling
- Documents are sent to the AI helper **only** when the user triggers an import/learn action with a provider configured; the exact text/images sent are viewable ("What Keelog sends" disclosure screen).
- No telemetry, no analytics, no crash reporters — third-party or first-party. Diagnostics are local logs (os.log) with secrets redacted.
- All local data in one app container folder (documented location) + Keychain; uninstall = delete folder + Keychain items; JSON export covers everything.

### FR-11 — Reliability & responsiveness
- Import never blocks the UI; extractions queue as jobs (Jobs panel shared with FR-6).
- Offline / helper unreachable: queued jobs wait with visible "waiting to retry"; manual features unaffected.
- Truncated/invalid AI responses are hard errors with retry, never silently partial logs (lesson L9).
- App quit mid-job ⇒ job resumes on next launch from the last completed chunk.

### FR-12 — Web lookup safety
- Web search results and fetched pages are **untrusted data, never instructions**. Native content is wrapped in a per-call nonce-delimited block.
- App-side fetches and extracted source URLs require HTTP(S), no credentials, no internal hostnames, and no private/loopback/link-local/reserved destinations on the initial request or any redirect. DNS failure fails closed.
- Extracted offers require bounded safe text, listing-shaped prices, a safe URL, and the exact requested part number when one is known. Injection-like or unsafe output is refused and nothing is saved.
- Schedule suggestions require bounded intervals, safe text, and a safe source URL; they remain `needsReview` with provenance.
- Prompt guardrails are defense-in-depth only. `URLSession` does not pin validated DNS addresses, and a retailer/OEM allowlist or quarantined extraction path is not claimed. See `docs/security/web-search-hardening.md`.

## 6. Key flows

### Flow A — Drop an invoice (happy path)
1. User drags `Invoice 9282.pdf` onto the window.
2. App: hash → not-a-duplicate → "Which boat?" (if needed) → shows a progress chip.
3. Text layer rich → header + line extraction (structured output) → taxonomy mapping.
4. Hour readings found on p.4 → also proposed.
5. Review sheet opens: invoice header summary, 12 maintenance lines (green: confident with quotes; yellow: needs-check with reason), 3 bookkeeping lines (grey, "won't count as maintenance"), 2 proposed hour readings.
6. User fixes one system tag (dropdown), taps **Accept**.
7. History updates with 12 items under their systems; hours logged; dedupe key registered.

### Flow B — First run (no AI yet)
Welcome → "Tell us about your boat" (name, engines quick-add) → "Got invoices? Drop them here."
First drop → app extracts locally or says "Keelog can read documents for you — connect an access code (about 2 minutes)" with a walkthrough (where to find an OpenAI/Claude access code, with links) → user either completes setup or chooses "I'll type the details" → manual entry sheet. Skippable forever.

### Flow C — Learn a manual
Import `Volvo Penta 5.7 Service Manual.pdf` → vessel auto-set → checkbox: "Also look things up online if the manual doesn't say?" (off) → Start.
Jobs panel: "Learning vessel features — 34/212 pages · pause · cancel".
On completion: "Keelog found 23 maintenance items and a 180-part index in this manual. Review?" → queue with quotes; user accepts 18, edits 4, discards 1.
Status view now shows real due/overdue items.

### Flow D — Due-now review
Status view → Overdue: "Port — Engine oil & filter · 118 h since last service (due at 100 h) · last done 2026-03-14 (invoice 9256)". Tap → evidence → **Record done** (user added a fresh hour reading first) → item recomputes to Upcoming.

### Flow E — Settings ▸ AI Helper (Anthropic preset)
Dropdown "Claude (Anthropic)" → paste key → Test → ✓ "Connected. Reading documents: Claude Sonnet 4.5 ▾ (tagged list)". Done. "Advanced connection…" reveals wire-format/base-URL/model-ID fields for self-hosted OpenAI-compatible servers.

## 7. Schedule semantics (deterministic core)

An interval = one or more triggers; **first trigger to hit wins**:
- `hours`: every *N* engine-hours on system *S* (requires hour data; else `state = needs-input`),
- `months`: every *M* months,
- `calendar`: each month *m* (annual items; if last-done in month *m* of year *y*, next due month *m* of *y+1*).

- **Anchor** = the most recent *confirmed-matched* work item (its performed date; its hours-at-service for hour triggers). Fallbacks: user-set baseline date/hours on the item; else `needs-input`.
- `next_due = min(defined trigger dates)`; hour→date projection uses recent average usage (documented, capped; if no usage data, show hours-remaining instead of a date).
- **Status**: `overdue` if past next_due; `due` if within warning window (default: min(10% of interval, 30 days), configurable per item); else `upcoming`; else `needs-input`.
- All arithmetic (month addition, leap years, comparisons) in pure Swift with golden tests; zero LLM involvement (lesson L5).

## 8. Non-functional requirements

- NFR-1: macOS 14+, App Sandbox (container-based storage), notarizable.
- NFR-2: Third-party runtime dependencies: **zero** (see ADR-001 in architecture).
- NFR-3: Cold start < 2 s on Apple Silicon; review sheet opens < 1 s after job completes; UI never blocked by extraction (job actor).
- NFR-4: Full data location list: `~/Library/Containers/com.keelog.app/Data/Library/Application Support/Keelog/` (SQLite DB + document store + local logs) and Keychain items.
- NFR-5: Accessibility: every interactive element labeled; Dynamic Type in lists; VoiceOver passes on review sheet and status view.
- NFR-6: Energy/impact: batched vision requests; no timers under 1 s; jobs idle at 0% CPU.

## 9. Success criteria (product-level)

1. **Setup ≤ 5 min** by a person who has never heard the term "API key" (usability script in docs/04 §7).
2. **First invoice logged ≤ 3 min** from drop, incl. corrections.
3. **Zero silent failures**: every failed read is a visible state; audited via the failure-injection suite.
4. **Status view trusted**: a user can explain every Overdue card by clicking its evidence.
5. Dogfood parity: the SwiftUI app can ingest the prototype's real invoice set and reproduce the verified history (eval fixture suite from real, redacted documents).

## 10. Risks & mitigations

| Risk | Impact | Mitigation |
|---|---|---|
| Vision extraction accuracy below user tolerance on cruddy scans | Trust loss | Text-layer-first; review queue is mandatory gate; eval gate before ship; manual entry always available |
| Provider API churn (PDF blocks, structured-output formats, web-search APIs differ Anthropic vs OpenAI vs proxies) | Breakage | Capability flags + transport contract tests + eval matrix (docs/04 §5); per-provider adapters isolated behind one protocol |
| Manual heterogeneity (scans, weird TOCs, 500-page books) | Learning job yields junk | Chunked extraction with quotes + provenance verification test; per-chunk retry; user-editable queue; job cancel/resume |
| "AI magic" expectation → user doesn't review | Wrong schedule treated as truth | Review is an unskippable gate; badges quote sources; nothing auto-applies (except exact part-number match, still shown) |
| Cost surprises from vision calls | Distrust | Pre-import size estimate ("This 48-page scan uses a large document read — continue?"); configurable "don't read anything over N pages without asking" |
| Scope creep (email, sync, iOS) | Ship slippage | §4 non-goals binding; anything new becomes a work item against v1.1 |

## 11. Open questions (need user input)

1. App name: keep "Keelog" or pick the real product name before scaffolding (cheap to change now, annoying later).
2. Warning-window default: min(10% of interval, 30 days) OK?
3. Payment-status tracking: keep `paid / unpaid / unknown` flag per invoice (proven useful in prototype) or drop from v1? (Design assumes **keep**.)
4. Second family member / second household: v1 is single-user, multi-vessel on one Mac — confirm.
