import Foundation

/// Schema v5 — the Parts List (owner request, 2026-11-27).
///
/// Two additive columns, both storage-local (the JSON interchange v1 does
/// NOT carry them — v1 files byte-stay byte-identical; `category` and
/// `variant_scope` join the interchange at v2):
///
/// * `parts_index.category` — a plain-language shelf label the manual
///   reader assigns ("Engine", "Hull", "Electronics", "Batteries", …) so
///   the Parts list can be browsed by kind even when a part maps to no
///   system node. Free text, trimmed; the UI groups case-insensitively.
/// * `documents.variant_scope` — when a manual covers several products
///   (a Mercruiser book spanning 4.3 MPI, 5.7, 350 Mag…), the owner's
///   chosen variant is remembered here so re-learns stay scoped and
///   honest, and the Parts list can say which variant the part came
///   from. Null = the manual covered one thing, or the owner said
///   "keep everything".
public enum SchemaV5 {
    public static let statements: [String] = [
        #"ALTER TABLE parts_index ADD COLUMN category TEXT;"#,
        #"ALTER TABLE documents ADD COLUMN variant_scope TEXT;"#,
    ]

    public static let migration = Migration(
        version: 5,
        name: "schema-v5",
        statements: statements
    )
}
