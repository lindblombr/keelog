import Foundation

/// Schema v7 — parts gain "what it fits" + the manual's group address
/// (owner request, 2026-11-28).
///
/// Two additive columns on `parts_index`, both storage-local (the JSON
/// interchange v1 does NOT carry them — v1 files stay byte-identical;
/// `PartRef.CodingKeys` excludes them exactly like v5's `category` and
/// v6's notes/offers columns):
///
/// * `parts_index.fitment` — what the part fits in the owner's own
///   words: the Learn-sheet variant label ("4.3 MPI") or the manual's
///   own name, joined with the boat's make/model when present. Written
///   only by the manual-learning pipeline from text the owner already
///   has; nothing is ever invented here.
/// * `parts_index.parts_group` — the exploded-view GROUP/SECTION title
///   the part was listed under in its manual ("Group 1 — Cylinder and
///   Crank Case Group"). The group headers themselves are never stored
///   as parts; the title rides along on each part instead.
public enum SchemaV7 {
    public static let statements: [String] = [
        #"ALTER TABLE parts_index ADD COLUMN fitment TEXT;"#,
        #"ALTER TABLE parts_index ADD COLUMN parts_group TEXT;"#,
    ]

    public static let migration = Migration(
        version: 7,
        name: "schema-v7",
        statements: statements
    )
}
