# Keelog JSON Interchange — Format v1

Status: binding spec · schemaVersion `1` · this file is the source of truth for WI-010 and eval fixtures.

## 1. Envelope

```json
{
  "format": "keelog-export",
  "schemaVersion": 1,
  "minAppVersion": "1.0",
  "exportedAt": "2026-11-23T18:04:22Z",
  "includes": ["vessels"],
  "vessels": [ /* §3 */ ]
}
```

- `format` must equal `"keelog-export"` (rejects foreign files early).
- Import refuses `schemaVersion > current`; unknown *fields* are ignored (forward compat); unknown *enum values* cause a refusal with a per-item error report.
- **Secrets are never part of this format** — no API keys, no endpoint auth, no Keychain material. Provider/endpoint config is deliberately excluded.

### Canonical form (round-trip contract)

UTF-8, 2-space indent, LF, trailing newline. Object keys in the order they appear in this spec. Arrays sorted by `id` **except** `systems` (by `sort`) and `hourEntries` (by `recordedOn`, then `id`). Dates are UTC ISO-8601 `YYYY-MM-DD` or `...T…Z`. Numbers: no trailing zeros; costs rounded to 2 decimals; hours to 1 decimal. `null` for absent optional strings; omitted for absent optional numbers. Test: `export → import → export` yields byte-identical canonical bytes.

## 2. Identity & references

All `id`s are lowercase UUIDv4 strings, stable across exports. References are ids; referential integrity is validated on import (dangling ref ⇒ item refused and reported, or full import fails in `replace` mode).

## 3. Vessel object

```json
{
  "id": "0f6f3a1e-…",
  "name": "Second Wind",
  "make": "Sea Ray",
  "model": "280 Sundancer",
  "year": 2007,
  "hullId": "…),
  "notes": null,
  "archived": false,
  "createdAt": "2026-01-04T12:00:00Z",
  "systems": [ {"id":"…","kind":"engine","name":"Port — Volvo Penta 5.7","sort":10} ],
  "documents":    [ /* §4.a */ ],
  "workItems":    [ /* §4.b */ ],
  "hourEntries":  [ /* §4.c */ ],
  "maintenanceItems": [ /* §4.d */ ],
  "partsIndex":   [ /* §4.e */ ],
  "matches":      [ /* §4.f */ ]
}
```

`systems[].kind` ∈ `engine | genset | drivetrain | hull | electrical | fuel | steering | safety | other`
`systems[].name` is user-editable free text; `sort` controls display order.

## 4. Nested objects

### a. documents
| field | type | notes |
|---|---|---|
| id | uuid | |
| kind | `"invoice"|"manual"|"other"` | |
| manualKind | `"owner"|"engine"|"generator"|"parts"|"wiring"|"other"`\|null | when kind=manual |
| filename | string | original name, metadata only (never used for classification) |
| mime | string | e.g. `application/pdf` |
| sha256 | string(64) | content hash; import dedupes on this |
| importedAt | ISO datetime | |
| status | enum | `pending|queued|running|needsReview|done|failed|refusedDuplicate` |
| docClass | `"finalInvoice"|"estimate"|"deposit"|"manual"|"unclear"`\|null | classifier verdict |
| invoice | object\|null | `{vendor, invoiceNo, invoiceDate, subtotal, tax, total, currency, paymentStatus}` |
| extraction | object\|null | raw model payload (kept for reproducibility of drafts) |
| data | string\|null | **base64 file bytes**; present unless export ran with `embedDocuments:false` (then a `dataOmitted:true` flag appears) |

### b. workItems
`{id, systemId, documentId, performedOn(YYYY-MM-DD), description, partNumber, qty, unitCost, lineCost, taskCode, state, isMaintenance(bool), source("extraction"|"manual"|"estimateConfirmed"), provenance{documentId,page,quote}, createdAt, updatedAt}`
`state` ∈ `draft|needsReview|confirmed|rejected|excludedBookkeeping|pendingEstimate`. Bookkeeping lines export with `isMaintenance:false, state:"excludedBookkeeping"`.

### c. hourEntries
`{id, systemId, hours(number), recordedOn(YYYY-MM-DD), source("manual"|"extracted"), note, confirmed(bool)}`

**§4.c addendum (WI-012 wave, additive; `schemaVersion` stays 1):** hourEntries may carry an optional `sourceDocumentId` — the uuid of the document an `extracted` reading was proposed from. Rules:

- **Emitted only when non-null** — the key is *absent* (not `null`) whenever there is no link, so every file written before the addendum re-exports byte-identical, and pre-addendum readers ignore it (§7 forward-compat).
- Key order: appended **last** after `confirmed` (§1 "order they appear in this spec").
- Import: resolved by uuid against documents in the file, then the target library. A reference that cannot be honored (no such document after merge/replace decisions) **degrades to null with a soft report note** — the reading itself is never rejected. An invalid uuid string likewise degrades to null + note.

### d. maintenanceItems
`{id, systemId, title, detail, taskCode, partNumbers(string[]), intervalMonths(number?) , intervalHours(number?), dueMonth(1-12?), warnDays(int), baselineDate(YYYY-MM-DD?), baselineHours(number?), basis("manual"|"web"|"user"|"modelInferred"), state, enabled(bool), provenance{documentId?,page?,quote?,url?,sourceName?}}`
Invariant validated on import: at least one of `intervalMonths|intervalHours|dueMonth` **or** item must be `state:"needsReview"` — never a confirmed item with no trigger.

### e. partsIndex
`{id, documentId, partNumber, name, systemId, provenance{documentId,page,quote}}`

### f. matches
`{id, maintenanceItemId, workItemId, method("partNumber"|"taxonomy"|"model"|"user"), score(number), confirmed(bool)}`

## 5. Export options (UI)

- Scope: **everything** or one vessel.
- `embedDocuments`: default **on** (warning when > 200 MB). Off still exports all database content minus bytes.
- File name suggestion: `keelog-export-<vessel|-all>-<YYYY-MM-DD>.json`.

## 6. Import semantics

- Modes: **Merge** (default) — same UUID ⇒ existing wins and the item is reported as skipped, except `documents` which dedupe by `sha256`; new ids inserted; conflicts listed. **Replace** — wipe vessels whose id appears in the file (cascade their rows), then insert; documents with matching sha256 keep storage files.
- Documents without `data` (from a non-embedded export) import metadata-only: `dataOmitted` badge; work items remain but click-through to the file shows "file not in this library".
- Task taxonomy: unknown `taskCode`s import as custom codes (user-defined), never dropped.
- Result report: inserted/skipped/rejected counts per entity, file-backed error log.

## 7. Example (truncated)

```json
{
  "format": "keelog-export",
  "schemaVersion": 1,
  "minAppVersion": "1.0",
  "exportedAt": "2026-11-23T18:04:22Z",
  "includes": ["vessels"],
  "vessels": [
    {
      "id": "6e0c4a10-2b47-4a1b-9a5f-9a52f0f6d3aa",
      "name": "Second Wind", "make": "Sea Ray", "model": "280 Sundancer",
      "year": 2007, "hullId": null, "notes": null, "archived": false,
      "createdAt": "2026-01-04T12:00:00Z",
      "systems": [
        {"id": "11111111-1111-4111-8111-111111111111", "kind": "engine", "name": "Port — Volvo Penta 5.7", "sort": 10},
        {"id": "22222222-2222-4222-8222-222222222222", "kind": "genset", "name": "Onan Mariner 5.0", "sort": 30}
      ],
      "documents": [{
        "id": "33333333-3333-4333-8333-333333333333",
        "kind": "invoice", "manualKind": null,
        "filename": "Invoice 9282.pdf", "mime": "application/pdf",
        "sha256": "9f2c…", "importedAt": "2026-06-12T14:02:11Z",
        "status": "done", "docClass": "finalInvoice",
        "invoice": {"vendor": "Coastal Wave Marine", "invoiceNo": "9282", "invoiceDate": "2026-06-05",
                     "subtotal": 1352.41, "tax": 144.98, "total": 1497.39, "currency": "USD", "paymentStatus": "paid"},
        "extraction": null,
        "data": "JVBERi0xLjQK…"
      }],
      "workItems": [{
        "id": "44444444-4444-4444-8444-444444444444",
        "systemId": "11111111-1111-4111-8111-111111111111",
        "documentId": "33333333-3333-4333-8333-333333333333",
        "performedOn": "2026-06-05",
        "description": "Replace exhaust manifold drain fittings",
        "partNumber": "710-22-863786A1", "qty": 2, "unitCost": 118.50, "lineCost": 237.00,
        "taskCode": "exhaust_manifold_service",
        "state": "confirmed", "isMaintenance": true, "source": "extraction",
        "provenance": {"documentId": "33333333-…", "page": 1, "quote": "FITTING, DRAIN 710-22-863786A1"},
        "createdAt": "2026-06-12T14:05:40Z", "updatedAt": "2026-06-12T14:09:02Z"
      }],
      "hourEntries": [{"id": "55555555-…", "systemId": "22222222-…", "hours": 4.8, "recordedOn": "2026-09-30",
                       "source": "manual", "note": "genset hour meter", "confirmed": true}],
      "maintenanceItems": [{
        "id": "66666666-…", "systemId": "11111111-…",
        "title": "Engine oil & filter change", "detail": null, "taskCode": "oil_change",
        "partNumbers": ["863777T"], "intervalMonths": 12, "intervalHours": 100, "dueMonth": null,
        "warnDays": 30, "baselineDate": null, "baselineHours": null,
        "basis": "manual", "state": "confirmed", "enabled": true,
        "provenance": {"documentId": "77777777-…", "page": 42,
                        "quote": "Change engine oil and filter every 100 hours or annually, whichever occurs first."}
      }],
      "partsIndex": [],
      "matches": []
    }
  ]
}
```

## 8. Versioning rules

- Additive fields: bump nothing; importers ignore what they don't know.
- Semantic changes (field meaning, enum values, canonicalization): new integer `schemaVersion`; importer must know every version ≤ current to migrate-up; spec doc gets a changelog section at that time.
