# WI-008 — Invoice extraction pipeline + review sheet

**Milestone:** M1 (feature crown jewel) · **Depends on:** WI-006, WI-007 · **Lane:** C

## Goal
End-to-end: queued `invoiceExtract` job reads the document, extracts headers/lines/hour meters
through the configured provider with schema enforcement, drafts work items, and presents the
Review sheet. Implements lessons L1–L10 (design §2) and FR-3.

## Deliverables
- `DocReading.swift`: PDFKit text-layer extraction per page (char counts); if <~20 chars/page
  average → rasterize 150dpi (`PDFDocument.page.draw` → NSImage → PNG data) and route via
  provider vision (or Vision OCR `VNRecognizeTextRequest(.accurate, rev3)` to pre-fill text and
  let the model work on text when pdf/vision flags absent — Vision-only offline path for
  classify/headers; lines require provider).
- `InvoiceExtraction.swift` (job handler):
  1. classify + header extraction call (schema: docClass finalInvoice|estimate|deposit|manual|unclear,
     vendor, invoiceNo, date, subtotal, tax, total, paymentStatus, per-field provenance quote+page;
     classifier rules in system prompt: estimate has signature/Accepted By/rows don't sum; deposit
     single row "Deposit against estimate"; never trust filename L8; QuickBooks `BALANCE DUE $0.00` = paid).
  2. line-item + hour-meter extraction (schemas per WI-006; per-line system tag from vessel's
     systems list L4; bookkeeping-row flagging L6; `Odom/Hrs In`/`GENSET HRS` harvesting L7;
     Σlines-vs-subtotal invariant check → yellow flags, never drops L9/§12).
  3. taxonomy map: lines → existing task_codes or `proposedNewCode` (review queue acceptance
     extends taxonomy L10).
  4. dedupe-key check vs InvoiceRepo (post-classification refusal possible).
  5. insert drafts: invoices row, work_items `needsReview`/`excludedBookkeeping`/
     `pendingEstimate` (docClass estimate), hour_entries `confirmed=0`; store raw payload.
  6. prompts user: cost guard before vision mode (FR-11), "couldn't read" states on failure.
- Prompts in `Prompts/InvoicePrompts.swift` — versioned (`promptVersion` stored in raw payload).
- **Review sheet UI**: header summary card w/ provenance, grouped lines (green confident /
  yellow needs-check with reason / grey bookkeeping), inline edit (description, system picker,
  task picker, cost), hour-entry proposals, "Accept all / Accept these / Discard", tax
  reconciliation banner ("Σ lines 1,275.41 vs subtotal 1,352.41 — difference matches 'SERVICE
  CALL + SHOP SUPPLIES' lines" auto-noted). Editing a task to a new code offers "Add category".
  Plain-language copy per glossary.
- Tests (StubProvider replay, fixture `Eval/Fixtures/invoices/*` — create synthetic Coastal-Wave-style +
  Southeastern-RO-style + estimate + deposit-only + scanned-no-textlayer here if absent):
  happy path end-to-end (drop→drafts→accept→confirmed), estimate never counted as done,
  deposit-only path, dedupe refusal after confirm, truncated response → failed job w/ retry,
  bare-array normalization, Σ-mismatch flagging, taxonomy new-code flow, hour proposals land
  unconfirmed.
- XCUITest: drop simulated via open-file menu w/ fixture + StubProvider (debug-build DI hook) →
  review sheet → Accept all → history row count increases.

## Acceptance criteria
- [ ] All six fixture scenarios pass headless (`ImportPipeline` + StubProvider)
- [ ] Zero confirmed rows without user accept tap (test)
- [ ] Failed parse shows visible failed state + saved raw payload (test)
- [ ] Copy review: no glossary-banned words in any user-facing string (automated scan test)

## Verification
Test tails + one draft-row dump (JSON) from the happy-path run in the report.
