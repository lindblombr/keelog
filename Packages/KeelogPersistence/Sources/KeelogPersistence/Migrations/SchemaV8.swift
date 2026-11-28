import Foundation

/// Schema v8 — one line of work can cover SEVERAL systems (owner
/// request, 2026-11-28: an invoice that clubs both engines into one
/// item should tag both engines, not an "all engines" make-believe
/// system).
///
/// One additive table; `work_items.system_id` REMAINS exactly as it was
/// (nullable FK, semantics: the PRIMARY / display system — the first
/// associated one). The JSON interchange v1 does NOT carry the extra
/// associations: `additionalSystemIds` is storage-local on `WorkItem`,
/// excluded from `CodingKeys`/`==`/`hash` exactly like `PartRef.category`
/// (v5) and the parts notes/offers/fitment columns (v6/v7), and joins
/// the v2 interchange with those other storage-local fields. v1 files
/// stay byte-identical — `systemId` keeps its v1 meaning.
///
/// * `work_item_systems(work_item_id, system_id)` — the FULL
///   association set of a row, primary included (the backfill below
///   plants one row per existing non-null `work_items.system_id`, so
///   "which systems does this line touch?" is one join-table question).
///   `ON DELETE CASCADE` keeps the join clean when a work row is
///   deleted; deleting a still-referenced SYSTEM is refused by the §18
///   guard (`SystemRepo.referencingCount` now counts join rows).
/// * The backfill uses `INSERT OR IGNORE` — re-running the step (the
///   migrate loop retries a failed whole-step) can never collide with
///   the composite PK.
public enum SchemaV8 {
    public static let statements: [String] = [
        #"""
        CREATE TABLE work_item_systems(
          work_item_id TEXT NOT NULL REFERENCES work_items(id) ON DELETE CASCADE,
          system_id TEXT NOT NULL REFERENCES systems(id),
          PRIMARY KEY(work_item_id, system_id)
        );
        """#,
        #"CREATE INDEX wis_system ON work_item_systems(system_id);"#,
        #"""
        INSERT OR IGNORE INTO work_item_systems(work_item_id, system_id)
        SELECT id, system_id FROM work_items WHERE system_id IS NOT NULL;
        """#,
    ]

    public static let migration = Migration(
        version: 8,
        name: "schema-v8",
        statements: statements
    )
}
