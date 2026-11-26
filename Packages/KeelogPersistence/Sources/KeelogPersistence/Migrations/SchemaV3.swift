import Foundation

/// Schema v3 — WI-013 wave (status engine).
///
/// One additive step: `maintenance_items.snoozed_until` — the "Snooze 30d"
/// warn adjustment (design FR-7 card: "Snooze 30d (sets warn adjust w/
/// note)"). No existing column can express "hide the due state until
/// date X" without lying about the schedule itself, so the snooze gets its
/// own nullable column.
///
/// Storage-local precedent (`quoteVerified`, `classBasis`): the JSON
/// interchange §4.d does NOT carry it — snoozes are device state, not
/// vessel facts — so exports, goldens and the round-trip byte-stability
/// guarantee are untouched.
public enum SchemaV3 {
    public static let statements: [String] = [
        #"""
        ALTER TABLE maintenance_items ADD COLUMN snoozed_until TEXT;
        """#,
    ]

    public static let migration = Migration(
        version: 3,
        name: "schema-v3",
        statements: statements
    )
}
