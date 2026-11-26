# WI-010 — JSON export/import (Interchange v1)

**Milestone:** M2 · **Depends on:** WI-004 · **Lane:** A

## Goal
Implement docs/05-json-interchange-v1.md exactly: DTO layer, canonical encoder, exporter,
importer with merge/replace, result reports. Spec compliance is contractual for the eval lane
and dogfood data migration from the Python prototype (external adapter, out of scope here —
DTOs must make that adapter trivial).

## Deliverables (`KeelogPersistence/Interchange`)
- DTOs (Codable, camelCase per spec §4 field order via explicit `CodingKeys` + custom
  `encode(to:)` preserving order where byte-stability demands — document chosen mechanism
  (ordered-key encoder wrapper) in the report).
- `Exporter`: scope all-vessels | one vessel; `embedDocuments` toggle (+>200 MB warning flag
  returned up to UI); reads via repos only; canonicalization per spec §1 (key order, LF,
  trailing newline, number rounding: costs 2dp, hours 1dp, no trailing zeros; date formats).
- `Importer`: envelope checks (format id, schemaVersion ≤ current), validation pass
  (referential integrity, enum values, maintenance-trigger invariant spec §4.d) →
  **report-first flow**: dry-run returns per-entity counts (insert/skip/reject + reasons);
  modes merge (uuid-exists wins for all but documents-by-sha) | replace (wipe listed vessels
  cascade; sha-match keeps stored files); non-embedded documents → `dataOmitted` state.
- UI: File ▸ Export All Vessels… / Export Vessel… (save panel, suggested name per spec §5);
  File ▸ Import JSON… → mode picker with dry-run report before commit; commit in one
  transaction; failure = zero partial state.
- Golden fixtures: `Eval/Fixtures/interchange/v1-full.json` (hand-built covering every entity +
  optional-field permutations), `v1-minimal.json`, `unknown-enum.json` (expect refusal report),
  `newer-version.json` (expect refuse), `forward-compat-unknown-fields.json` (expect ignore).
- Tests: **round-trip byte-stability** (import→export bytes == input canonical bytes on
  `v1-full`), export→wipe→import→export idempotence on live-shaped DB, merge vs replace
  semantics matrix, dangling-ref rejection, embedded-vs-omitted docs, 500-doc export perf
  (streaming writer if needed; report actual ms).

## Acceptance criteria
- [ ] Round-trip byte-stability test green
- [ ] Refusal reports cite offending ids/fields in plain language
- [ ] Transaction safety test: kill mid-import (simulated error injection) ⇒ DB unchanged

## Verification
Test tails + sha256 of two successive exports (must match).
