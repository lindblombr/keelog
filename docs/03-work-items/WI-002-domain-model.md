# WI-002 — Domain models, lifecycle, taxonomy seed

**Milestone:** M0 · **Depends on:** WI-001 · **Lane:** serial-first

## Goal
Define the complete pure-Swift domain layer (architecture §4/§5) that every other lane codes against.

## Deliverables (`Packages/KeelogDomain`)
- Value types mirroring DDL §5 1:1: `Vessel`, `SystemNode` (kind enum per JSON spec §3),
  `VesselDocument`, `InvoiceHeader`, `WorkItem`, `HourEntry`, `MaintenanceItem`, `PartRef`,
  `WorkMatch`, `TaskCode`, `JobRecord`, `ProviderEndpoint`, `Provenance`, `Settings` keys.
  All `Sendable`, `Identifiable`, UUID ids, `Date` for timestamps (persist layer formats ISO-8601).
- Enums with exact raw values matching DDL/JSON spec (`state`, `docClass`, `basis`, `method`,
  `paymentStatus`, `jobState`, …). Rawrepresentable String enums; unknown-string decoding throws
  (importer reports per spec §1).
- `Lifecycle.swift`: allowed transitions `draft→needsReview→confirmed|rejected`, any→`excludedBookkeeping|pendingEstimate` per WorkItem only; helper `canTransition`.
- `TaskTaxonomy.swift`: starter taxonomy seeded from the keelog prototype — codes incl.
  `oil_change, fuel_filter, impeller, anode_service, exhaust_manifold_service, cooling_pump,
  bilge_pump, battery_service, through_hull, gearcase_service, ujoint_service, alignment,
  bottom_maintenance, electrical_service, steering_service, safety_equipment, winterization,
  diagnostic, other` with labels+groups; `isUserExtendable` flag; API to propose new codes.
- `HoursResolver.swift`: `hours(at:systemId:entries:) -> Double?` latest confirmed ≤ date.
- `Dedupe.swift`: `normalizedInvoiceKey(vendor:invoiceNo:date:total:) -> String`
  (lowercase, strip whitespace/punctuation in vendor, `#` prefix strip, total `%.2f`), SHA-256
  helper taking `Data` — **no CryptoKit import**: hashing lives in Persistence; here define the
  key composition only, pure strings.
- `Interval.swift` + `SchedulerTypes.swift`: trigger structs (`hours/months/calendarMonth`),
  `ScheduleStatus` enum (`upcoming/due/overdue/needsInput/disabled`) — algorithm itself is WI-013; types are here.

## Acceptance criteria
- [ ] Every type compiles under Swift 6 strict concurrency; package imports only Foundation
- [ ] CodingKeys match JSON spec casing (camelCase, spec §4 field names) so persistence/interchange share them
- [ ] Unit tests: lifecycle transitions matrix, dedupe-key normalization cases (incl. "Coastal Wave Marine" vs "coastal wave marine llc" variant behavior = NOT equal by design; `#9282` == `9282`; total formats `$1,497.39` and `1497.39` equal), HoursResolver boundary cases (same-date entry wins, unconfirmed ignored, gaps → nil)

## Verification
`swift test --package-path Packages/KeelogDomain` output tail.
