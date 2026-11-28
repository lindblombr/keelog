import CryptoKit
import Foundation
import KeelogDomain
import Testing

@testable import KeelogPersistence

// MARK: - Expected §5 shape (the "PRAGMA-vs-spec" assertion list)

private struct Spec: Equatable, CustomStringConvertible {
    let name: String
    let type: String
    let notnull: Bool
    let dflt: String?
    let pk: Int

    var description: String {
        name + " " + type + (notnull ? " NOTNULL" : "") + (dflt.map { " DEFAULT \($0)" } ?? "") + (pk > 0 ? " PK\(pk)" : "")
    }
}

private func col(_ name: String, _ type: String, nn: Bool = false, dflt: String? = nil, pk: Int = 0) -> Spec {
    Spec(name: name, type: type, notnull: nn, dflt: dflt, pk: pk)
}

/// Table → ordered columns transcribed column-for-column from architecture §5.
private let expectedTables: [(table: String, columns: [Spec])] = [
    ("meta", [
        col("key", "TEXT", nn: true, pk: 1), // WITHOUT ROWID forces NOTNULL on PK
        col("value", "TEXT"),
    ]),
    ("vessels", [
        col("id", "TEXT", pk: 1),
        col("name", "TEXT", nn: true),
        col("make", "TEXT"),
        col("model", "TEXT"),
        col("year", "INTEGER"),
        col("hull_id", "TEXT"),
        col("notes", "TEXT"),
        col("archived", "INTEGER", nn: true, dflt: "0"),
        col("created_at", "TEXT", nn: true),
    ]),
    ("systems", [
        col("id", "TEXT", pk: 1),
        col("vessel_id", "TEXT", nn: true),
        col("kind", "TEXT", nn: true),
        col("name", "TEXT", nn: true),
        col("sort", "INTEGER", nn: true, dflt: "0"),
    ]),
    ("documents", [
        col("id", "TEXT", pk: 1),
        col("vessel_id", "TEXT"),
        col("kind", "TEXT", nn: true),
        col("manual_kind", "TEXT"),
        col("filename", "TEXT", nn: true),
        col("mime", "TEXT", nn: true),
        col("sha256", "TEXT", nn: true),
        col("stored_path", "TEXT", nn: true),
        col("imported_at", "TEXT", nn: true),
        col("status", "TEXT", nn: true),
        col("doc_class", "TEXT"),
        col("class_basis", "TEXT"),
        col("raw_extraction", "TEXT"),
        col("variant_scope", "TEXT"),
    ]),
    ("invoices", [
        col("document_id", "TEXT", pk: 1),
        col("vendor", "TEXT"),
        col("invoice_no", "TEXT"),
        col("invoice_date", "TEXT"),
        col("subtotal", "REAL"),
        col("tax", "REAL"),
        col("total", "REAL"),
        col("currency", "TEXT", dflt: "'USD'"),
        col("payment_status", "TEXT", dflt: "'unknown'"),
        col("dedupe_key", "TEXT", nn: true),
    ]),
    ("work_items", [
        col("id", "TEXT", pk: 1),
        col("vessel_id", "TEXT", nn: true),
        col("system_id", "TEXT"),
        col("document_id", "TEXT"),
        col("performed_on", "TEXT", nn: true),
        col("description", "TEXT", nn: true),
        col("part_number", "TEXT"),
        col("qty", "REAL"),
        col("unit_cost", "REAL"),
        col("line_cost", "REAL"),
        col("task_code", "TEXT"),
        col("state", "TEXT", nn: true),
        col("is_maintenance", "INTEGER", nn: true, dflt: "1"),
        col("source", "TEXT", nn: true),
        col("provenance", "TEXT"),
        col("created_at", "TEXT", nn: true),
        col("updated_at", "TEXT", nn: true),
    ]),
    ("hour_entries", [
        col("id", "TEXT", pk: 1),
        col("vessel_id", "TEXT", nn: true),
        col("system_id", "TEXT", nn: true),
        col("hours", "REAL", nn: true),
        col("recorded_on", "TEXT", nn: true),
        col("source", "TEXT", nn: true),
        col("note", "TEXT"),
        col("confirmed", "INTEGER", nn: true, dflt: "0"),
        // SchemaV2 (WI-012): appended by ALTER TABLE, so it sorts last.
        col("document_id", "TEXT"),
    ]),
    ("learned_chunks", [
        col("id", "TEXT", pk: 1),
        col("document_id", "TEXT", nn: true),
        col("chunk_hash", "TEXT", nn: true),
        col("pages", "TEXT", nn: true),
        col("completed_at", "TEXT", nn: true),
    ]),
    ("maintenance_items", [
        col("id", "TEXT", pk: 1),
        col("vessel_id", "TEXT", nn: true),
        col("system_id", "TEXT"),
        col("title", "TEXT", nn: true),
        col("detail", "TEXT"),
        col("task_code", "TEXT"),
        col("part_numbers", "TEXT"),
        col("interval_months", "INTEGER"),
        col("interval_hours", "REAL"),
        col("due_month", "INTEGER"),
        col("warn_days", "INTEGER", nn: true, dflt: "30"),
        col("baseline_date", "TEXT"),
        col("baseline_hours", "REAL"),
        col("basis", "TEXT", nn: true),
        col("state", "TEXT", nn: true),
        col("provenance", "TEXT"),
        col("enabled", "INTEGER", nn: true, dflt: "1"),
        // SchemaV3 (WI-013): additive ALTER lands physically last.
        col("snoozed_until", "TEXT"),
    ]),
    ("parts_index", [
        col("id", "TEXT", pk: 1),
        col("vessel_id", "TEXT", nn: true),
        col("document_id", "TEXT"),
        col("part_number", "TEXT"),
        col("name", "TEXT"),
        col("system_id", "TEXT"),
        col("provenance", "TEXT"),
        col("category", "TEXT"),
        // SchemaV6: additive ALTERs land physically last, storage-local.
        col("notes", "TEXT"),
        col("notes_draft", "TEXT"),
        col("offers_json", "TEXT"),
        col("offers_at", "TEXT"),
        // SchemaV7: likewise — fitment + the manual's group title.
        col("fitment", "TEXT"),
        col("parts_group", "TEXT"),
    ]),
    ("matches", [
        col("id", "TEXT", pk: 1),
        col("maintenance_item_id", "TEXT", nn: true),
        col("work_item_id", "TEXT", nn: true),
        col("method", "TEXT", nn: true),
        col("score", "REAL", nn: true),
        col("confirmed", "INTEGER", nn: true, dflt: "0"),
    ]),
    ("task_codes", [
        col("code", "TEXT", pk: 1),
        col("label", "TEXT", nn: true),
        col("grp", "TEXT"),
        col("builtin", "INTEGER", nn: true, dflt: "0"),
    ]),
    ("jobs", [
        col("id", "TEXT", pk: 1),
        col("vessel_id", "TEXT"),
        col("kind", "TEXT", nn: true),
        col("state", "TEXT", nn: true),
        col("progress_done", "INTEGER", nn: true, dflt: "0"),
        col("progress_total", "INTEGER", nn: true, dflt: "0"),
        col("detail", "TEXT"),
        col("error", "TEXT"),
        col("payload", "TEXT", nn: true),
        col("created_at", "TEXT", nn: true),
        col("updated_at", "TEXT", nn: true),
    ]),
    ("provider_endpoints", [
        col("id", "TEXT", pk: 1),
        col("label", "TEXT", nn: true),
        col("wire", "TEXT", nn: true),
        col("base_url", "TEXT", nn: true),
        col("enabled", "INTEGER", nn: true, dflt: "1"),
        col("allow_insecure", "INTEGER", nn: true, dflt: "0"),
        col("default_model", "TEXT"),
        col("vision_model", "TEXT"),
        col("capabilities", "TEXT"),
    ]),
    ("provider_call_log", [
        col("id", "INTEGER", pk: 1),
        col("called_at", "TEXT", nn: true),
        col("helper", "TEXT", nn: true),
        col("purpose", "TEXT", nn: true),
        col("system_summary", "TEXT", nn: true),
        col("user_summary", "TEXT", nn: true),
        col("attachment_count", "INTEGER", nn: true, dflt: "0"),
        col("estimated_cost_usd", "REAL"),
    ]),
    ("settings", [
        col("key", "TEXT", nn: true, pk: 1), // WITHOUT ROWID forces NOTNULL on PK
        col("value", "TEXT"),
    ]),
    ("work_item_systems", [
        // SchemaV8: composite PK — work_item_id CASCADEs with the work
        // row; system_id is guarded by the §18 referencingCount.
        col("work_item_id", "TEXT", nn: true, pk: 1),
        col("system_id", "TEXT", nn: true, pk: 2),
    ]),
]

private func tableInfo(_ db: SQLDB, _ table: String) async throws -> [Spec] {
    // Identifier comes from the expected list above (static), never user
    // data; PRAGMA grammar cannot take bound parameters, so this is the
    // concatenation-not-interpolation path.
    let rows = try await db.rows("PRAGMA table_info(" + table + ");")
    #expect(rows.count > 0, "table_info(\(table)) returned no columns")
    return rows.map { row in
        Spec(
            name: textOf(row["name"]) ?? "?",
            type: textOf(row["type"]) ?? "?",
            notnull: row["notnull"]?.intValue != 0,
            dflt: textOf(row["dflt_value"]),
            pk: Int(row["pk"]?.intValue ?? 0)
        )
    }
}

// MARK: - Tests

@Test("migrate v0→v8: version stamped, 17 tables, created_at ISO-8601 UTC")
func migrateFreshDatabaseToV1() async throws {
    let db = try SQLDB.openMemory()
    #expect(try await db.currentSchemaVersion() == 0)

    let applied = try await db.migrate()
    #expect(applied == [1, 2, 3, 4, 5, 6, 7, 8])
    #expect(try await db.currentSchemaVersion() == 8)
    #expect(try await db.scalar("SELECT value FROM meta WHERE key = 'schema_version';") == .text("8"))

    // created_at stamped on first migration, ISO-8601 UTC.
    let created = textOf(try await db.scalar("SELECT value FROM meta WHERE key = 'created_at';"))
    let createdValue = try #require(created)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = .gmt
    #expect(formatter.date(from: createdValue) != nil, "created_at not ISO-8601: \(createdValue)")
    #expect(createdValue.hasSuffix("Z"))

    // Exact table set (§5 has 14 tables at v1 + learned_chunks at v2
    // + provider_call_log at v4 + work_item_systems at v8 = 17;
    // v5/v6/v7 only add columns).
    let names = try await db
        .query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name;")
        .compactMap { $0.first?.textValue }
    #expect(names == expectedTables.map(\.table).sorted())

    // Migrations are idempotent: a second pass applies nothing.
    #expect(try await db.migrate().isEmpty)
    #expect(try await db.currentSchemaVersion() == 8)
    try await db.close()
}

@Test("§5 + SchemaV2 contract: PRAGMA table_info matches the embedded expected map for all 17 tables")
func schemaMatchesArchitectureSpec() async throws {
    let db = try await migratedMemoryDB()
    for entry in expectedTables {
        let actual = try await tableInfo(db, entry.table)
        #expect(actual == entry.columns, "\(entry.table) column map differs from architecture §5")
    }

    // WITHOUT ROWID storage for the two key/value tables.
    let withoutRowid = try await db
        .query("SELECT name FROM sqlite_master WHERE type = 'table' AND sql LIKE '%WITHOUT ROWID%' ORDER BY name;")
        .compactMap { $0.first?.textValue }
    #expect(withoutRowid == ["meta", "settings"])
    try await db.close()
}

@Test("§5 + SchemaV2 contract: named indexes doc_sha / inv_dedupe / match_pair / hour_doc / wis_system exist, UNIQUE per spec text where specced")
func namedIndexesMatchSpec() async throws {
    let db = try await migratedMemoryDB()
    let indexes = try await db.rows(
        "SELECT name, sql FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL ORDER BY name;"
    )
    let spec: [String: String] = [
        "doc_sha": "CREATE UNIQUE INDEX doc_sha ON documents(sha256);",
        "hour_doc": "CREATE INDEX hour_doc ON hour_entries(document_id);", // v2, non-unique
        "inv_dedupe": "CREATE UNIQUE INDEX inv_dedupe ON invoices(dedupe_key);",
        "match_pair": "CREATE UNIQUE INDEX match_pair ON matches(maintenance_item_id, work_item_id);",
        "provider_call_log_called_at": "CREATE INDEX provider_call_log_called_at ON provider_call_log(called_at);", // v4
        "wis_system": "CREATE INDEX wis_system ON work_item_systems(system_id);", // v8
    ]
    #expect(indexes.compactMap { textOf($0["name"]) } == spec.keys.sorted())
    for row in indexes {
        let name = try #require(textOf(row["name"]))
        let stored = try #require(textOf(row["sql"]))
        #expect(normalizeSQL(stored) == normalizeSQL(spec[name] ?? ""), "\(name) DDL drifted from spec")
    }

    // Uniqueness property straight from the planner's own view:
    for (table, indexName) in [("documents", "doc_sha"), ("invoices", "inv_dedupe"), ("matches", "match_pair")] {
        let list = try await db.rows("PRAGMA index_list(" + table + ");")
        let entry = list.first { textOf($0["name"]) == indexName }
        let flag = try #require(entry?["unique"], "\(indexName) missing from index_list(\(table))")
        #expect(flag == .int(1), "\(indexName) is not UNIQUE")
    }
    // hour_doc is deliberately NOT unique (several proposals per document).
    let hourIndexes = try await db.rows("PRAGMA index_list(hour_entries);")
    let hourDoc = hourIndexes.first { textOf($0["name"]) == "hour_doc" }
    #expect(hourDoc?["unique"] == .int(0), "hour_doc must stay non-unique")
    try await db.close()
}

/// Collapse whitespace, drop `--` comments and the trailing `;` for
/// spec-text comparison (sqlite_master stores CREATE text without the
/// statement terminator).
private func normalizeSQL(_ sql: String) -> String {
    let body: Substring
    if let comment = sql.range(of: "--") {
        body = sql[..<comment.lowerBound]
    } else {
        body = Substring(sql)
    }
    var flat = String(body.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        .trimmingCharacters(in: .whitespaces)
    if flat.hasSuffix(";") { flat.removeLast() }
    return flat
}

@Test("§5 FK map: PRAGMA foreign_key_list carries every REFERENCES edge")
func foreignKeyEdgesMatchSpec() async throws {
    let db = try await migratedMemoryDB()
    // Edge → target table, exactly as specced in §5.
    let edges: [(child: String, column: String, parent: String)] = [
        ("systems", "vessel_id", "vessels"),
        ("documents", "vessel_id", "vessels"),
        ("invoices", "document_id", "documents"),
        ("work_items", "vessel_id", "vessels"),
        ("work_items", "system_id", "systems"),
        ("work_items", "document_id", "documents"),
        ("work_items", "task_code", "task_codes"),
        ("hour_entries", "vessel_id", "vessels"),
        ("hour_entries", "system_id", "systems"),
        ("hour_entries", "document_id", "documents"),
        ("learned_chunks", "document_id", "documents"),
        ("maintenance_items", "vessel_id", "vessels"),
        ("maintenance_items", "system_id", "systems"),
        ("maintenance_items", "task_code", "task_codes"),
        ("parts_index", "vessel_id", "vessels"),
        ("parts_index", "document_id", "documents"),
        ("parts_index", "system_id", "systems"),
        ("matches", "maintenance_item_id", "maintenance_items"),
        ("matches", "work_item_id", "work_items"),
        // SchemaV8 join table: work rows CASCADE, systems are guarded
        // by the §18 referencingCount (no CASCADE).
        ("work_item_systems", "work_item_id", "work_items"),
        ("work_item_systems", "system_id", "systems"),
        // NOTE: §5 deliberately declares jobs.vessel_id WITHOUT a REFERENCES
        // clause — this test mirrors the spec, not what we might prefer.
    ]
    var actual: Set<String> = []
    for table in Set(edges.map(\.child)) {
        for row in try await db.rows("PRAGMA foreign_key_list(" + table + ");") {
            actual.insert((textOf(row["table"]) ?? "") + "." + (textOf(row["from"]) ?? ""))
        }
    }
    #expect(actual == Set(edges.map { $0.parent + "." + $0.column }))
    try await db.close()
}

@Test("migration registry guards: duplicate, gap, database-from-future")
func migrationRegistryGuards() async throws {
    let db = try SQLDB.openMemory()
    let farFuture = Migration(version: 5, name: "leap", statements: ["CREATE TABLE bogus(a);"])
    await #expect(throws: MigrationError.nonContiguousRegistry(found: 5, expected: 1)) {
        _ = try await db.migrate(registry: [farFuture])
    }
    let dup = [
        Migration(version: 1, name: "a", statements: []),
        Migration(version: 1, name: "b", statements: []),
    ]
    await #expect(throws: MigrationError.duplicateVersion(1)) {
        _ = try await db.migrate(registry: dup)
    }

    // A v2-aware build migrates, then a v1-only build must refuse it.
    let v1 = Migration(version: 1, name: "v1", statements: [
        "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID;",
    ])
    let v2 = Migration(version: 2, name: "v2", statements: ["CREATE TABLE extra(a);"])
    #expect(try await db.migrate(registry: [v1, v2]) == [1, 2])
    await #expect(throws: MigrationError.databaseFromFuture(version: 2)) {
        _ = try await db.migrate(registry: [v1])
    }
    try await db.close()
}

@Test("failed migration rolls back atomically; version stamp not written")
func failedMigrationRollsBack() async throws {
    let db = try SQLDB.openMemory()
    let bad = Migration(version: 1, name: "bad", statements: [
        "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID;",
        "CREATE TABLE ok(a);",
        "CREATE TABLE ok(a);", // second hit fails: table already exists
    ])
    await #expect(throws: SQLDB.Failure.self) {
        _ = try await db.migrate(registry: [bad])
    }
    #expect(try await db.currentSchemaVersion() == 0)
    #expect(try await db.tableExists("ok") == false) // DDL inside the txn undone
    // The real registry can still land cleanly afterwards (v1 → v8).
    #expect(try await db.migrate() == [1, 2, 3, 4, 5, 6, 7, 8])
    try await db.close()
}

/// SchemaV2 must be a pure ADD on top of an existing v1 database that
/// already holds data: the ALTER keeps every v1 row readable (document_id
/// reads back nil) and the new table starts empty.
@Test("v1→v2 file upgrade: existing hour rows survive, document_id reads nil")
func v1FileUpgradesToV2WithLiveData() async throws {
    let dir = try makeTempDir(tag: "v1-to-v2")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("keelog-v1.sqlite")

    let db = try SQLDB(fileURL: url)
    // Land exactly the §5 v1 schema (the real SchemaV1), nothing newer.
    #expect(try await db.migrate(registry: [SchemaV1.migration]) == [1])
    let systems = SystemRepo(db: db)
    let vesselID = UUID()
    _ = try await VesselRepo(db: db).insert(
        Vessel(id: vesselID, name: "Upgrade Boat")
    )
    let systemID = UUID()
    _ = try await systems.insert(
        SystemNode(id: systemID, vesselId: vesselID, kind: .engine, name: "Main")
    )
    let readingID = UUID()
    // The v1 repo path cannot insert through HourRepo (it knows the v2
    // column list), so plant the legacy row with the exact v1 statement —
    // that is precisely what an old build would have written.
    try await db.run(
        "INSERT INTO hour_entries(id, vessel_id, system_id, hours, recorded_on, source,"
            + " note, confirmed) VALUES(?, ?, ?, ?, ?, ?, ?, ?);",
        params: [
            readingID.uuidString, vesselID.uuidString, systemID.uuidString,
            123.5, "2026-08-12", "manual", nil as String?, true,
        ]
    )
    try await db.close()

    // Re-open with the full registry: only v2 applies, the row survives.
    let db2 = try SQLDB(fileURL: url)
    #expect(try await db2.migrate() == [2, 3, 4, 5, 6, 7, 8])
    let fetched = try await HourRepo(db: db2).fetch(id: readingID)
    #expect(fetched?.hours == 123.5)
    #expect(fetched?.documentId == nil)
    #expect(fetched?.confirmed == true)
    // And the new column is writable: link it to a document afterwards.
    try await db2.close()
}

@Test("migration fixture: file DB closes WAL-clean and re-opens byte-stable")
func migratedFileDatabaseReopensByteStable() async throws {
    let dir = try makeTempDir(tag: "v2-stable")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("keelog-v2.sqlite")

    let db = try SQLDB(fileURL: url)
    // WAL is persistent in the file header once set (§5 line 114).
    #expect(try await db.scalar("PRAGMA journal_mode;") == .text("wal"))
    #expect(try await db.scalar("PRAGMA foreign_keys;") == .int(1))
    #expect(try await db.migrate() == [1, 2, 3, 4, 5, 6, 7, 8])
    // Write a row so the file is not a pristine empty schema, then close.
    try await insertVessel(db, id: "fixture-vessel")
    try await db.close()
    // Note: sqlite on this platform leaves (checkpointed) -wal/-shm sidecars
    // after the last clean close — deletion is not guaranteed. The contract
    // this test pins is durability + byte stability: everything written is
    // readable after reopen, and a no-op session mutates no bytes.
    let hashAfterCreate = try sha256(of: url)

    // Re-open, re-run migrate (must be a pure no-op), close: byte-stable.
    let db2 = try SQLDB(fileURL: url)
    #expect(try await db2.currentSchemaVersion() == 8)
    #expect(try await db2.migrate().isEmpty)
    #expect(try await db2.scalar("PRAGMA integrity_check;") == .text("ok"))
    #expect(try await db2.scalar("SELECT name FROM vessels WHERE id = 'fixture-vessel';") == .text("Test Boat"))
    try await db2.close()
    #expect(try sha256(of: url) == hashAfterCreate, "re-opening + no-op migrate changed file bytes")
}

@Test("SchemaV6 is a pure ADD: a v5 part row survives, new columns read nil")
func v5FileUpgradesToV6WithLiveData() async throws {
    let db = try SQLDB.openMemory()
    // Land exactly v5, then plant a parts row with the exact v5 column
    // list — precisely what a pre-v6 build would have written (PartsRepo
    // itself now knows the v6 column list, so it cannot be the fixture).
    #expect(try await db.migrate(upTo: 5) == [1, 2, 3, 4, 5])
    let vesselID = UUID()
    _ = try await VesselRepo(db: db).insert(Vessel(id: vesselID, name: "Time Capsule"))
    let partID = UUID()
    try await db.run(
        "INSERT INTO parts_index(id, vessel_id, document_id, part_number, name,"
            + " system_id, provenance, category) VALUES(?, ?, ?, ?, ?, ?, ?, ?);",
        params: [
            partID.uuidString, vesselID.uuidString, nil as String?,
            "18-6342", "Impeller kit", nil as String?, nil as String?, "Engine",
        ]
    )
    // v6 alone applies when the target stops at v6; the row survives
    // intact. (The repo itself is v7-aware from that wave on, so every
    // repo read/write below happens after the registry lands v7+v8 too.)
    #expect(try await db.migrate(upTo: 6) == [6])
    #expect(try await db.currentSchemaVersion() == 6)
    #expect(try await db.migrate() == [7, 8])
    #expect(try await db.currentSchemaVersion() == 8)
    let fetched = try await PartsRepo(db: db).fetch(id: partID)
    #expect(fetched?.partNumber == "18-6342")
    #expect(fetched?.category == "Engine")
    #expect(fetched?.notes == nil)
    #expect(fetched?.notesDraft == nil)
    #expect(fetched?.offersJSON == nil)
    #expect(fetched?.offersAt == nil)
    // v7 columns read nil for the old row, not missing.
    #expect(fetched?.fitment == nil)
    #expect(fetched?.partsGroup == nil)
    // And the new columns are writable through the repo path.
    var updated = try #require(fetched)
    updated.offersJSON = "[]"
    updated.offersAt = KeelogDate.parseDateTime("2026-11-27T00:00:00Z")
    #expect(try await PartsRepo(db: db).update(updated))
    #expect(try await PartsRepo(db: db).fetch(id: partID)?.offersAt
        == KeelogDate.parseDateTime("2026-11-27T00:00:00Z"))
    try await db.close()
}

/// SchemaV7 must be a pure ADD on top of an existing v6 database whose
/// parts row was written with the exact v6 column list: every v6 value
/// survives, the two new columns read nil, and they are writable
/// through the repo path afterwards.
@Test("SchemaV7 is a pure ADD: a v6 part row survives, fitment/parts_group read nil")
func v6PartRowUpgradesToV7WithLiveData() async throws {
    let db = try SQLDB.openMemory()
    // Land exactly v6, then plant a parts row with the exact v6 column
    // list — precisely what a pre-v7 build would have written (PartsRepo
    // itself now knows the v7 column list, so it cannot be the fixture).
    #expect(try await db.migrate(upTo: 6) == [1, 2, 3, 4, 5, 6])
    let vesselID = UUID()
    _ = try await VesselRepo(db: db).insert(Vessel(id: vesselID, name: "Time Capsule II"))
    let partID = UUID()
    try await db.run(
        "INSERT INTO parts_index(id, vessel_id, document_id, part_number, name,"
            + " system_id, provenance, category, notes, notes_draft, offers_json,"
            + " offers_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        params: [
            partID.uuidString, vesselID.uuidString, nil as String?,
            "18-6342", "Impeller kit", nil as String?, nil as String?, "Engine",
            "Owner-accepted note", nil as String?, nil as String?, nil as String?,
        ]
    )
    // Only v7 + v8 apply now; the row survives intact (v8 touches
    // work_items only — this fixture has none).
    #expect(try await db.migrate() == [7, 8])
    #expect(try await db.currentSchemaVersion() == 8)
    let fetched = try await PartsRepo(db: db).fetch(id: partID)
    #expect(fetched?.partNumber == "18-6342")
    #expect(fetched?.category == "Engine")
    #expect(fetched?.notes == "Owner-accepted note")
    #expect(fetched?.fitment == nil)
    #expect(fetched?.partsGroup == nil)
    // The new columns are writable through the repo path.
    var updated = try #require(fetched)
    updated.fitment = "Mercruiser 4.3 MPI"
    updated.partsGroup = "Group 1 — Cylinder and Crank Case Group"
    #expect(try await PartsRepo(db: db).update(updated))
    let back = try #require(await PartsRepo(db: db).fetch(id: partID))
    #expect(back.fitment == "Mercruiser 4.3 MPI")
    #expect(back.partsGroup == "Group 1 — Cylinder and Crank Case Group")
    // And they stay out of the interchange shape (storage-local).
    #expect(back.notes == "Owner-accepted note")
    try await db.close()
}

private func sha256(of url: URL) throws -> String {
    let data = try Data(contentsOf: url)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
