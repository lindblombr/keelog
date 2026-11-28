import Foundation

/// Schema v6 — parts with plain-language notes + curated web offers
/// (owner request, 2026-11-27).
///
/// Four additive columns on `parts_index`, all storage-local (the JSON
/// interchange v1 does NOT carry them — v1 files stay byte-identical;
/// `PartRef.CodingKeys` excludes them exactly like v5's `category`):
///
/// * `parts_index.notes` — the description the OWNER accepted (adopted
///   text; nothing writes here except the owner's Accept tap).
/// * `parts_index.notes_draft` — a suggested description the web reader
///   drafted (the `partEnrich` job's ONLY write target); it stays a
///   suggestion until the owner accepts or discards it.
/// * `parts_index.offers_json` — a JSON array of curated retail offers
///   `[{retailer,title,price?,availability?,url?}]` found on the web;
///   always rendered with the "Keelog can't verify" stamp.
/// * `parts_index.offers_at` — ISO-8601 UTC instant the offers were last
///   refreshed (§5 datetime convention), so the stamp can say WHEN.
public enum SchemaV6 {
    public static let statements: [String] = [
        #"ALTER TABLE parts_index ADD COLUMN notes TEXT;"#,
        #"ALTER TABLE parts_index ADD COLUMN notes_draft TEXT;"#,
        #"ALTER TABLE parts_index ADD COLUMN offers_json TEXT;"#,
        #"ALTER TABLE parts_index ADD COLUMN offers_at TEXT;"#,
    ]

    public static let migration = Migration(
        version: 6,
        name: "schema-v6",
        statements: statements
    )
}
