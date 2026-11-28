import Foundation

/// One schema step. `statements` run in order inside a single transaction;
/// the registry stamps `meta.schema_version` after each successful step.
public struct Migration: Sendable {
    public let version: Int
    public let name: String
    public let statements: [String]

    public init(version: Int, name: String, statements: [String]) {
        precondition(version >= 1, "schema versions start at 1")
        self.version = version
        self.name = name
        self.statements = statements
    }
}

/// Ordered migration registry.
///
/// **How future lanes extend the schema (WI-004+):** add
/// `Migrations/SchemaV2.swift` exposing a `Migration`, then append it to
/// `all`. Versions must stay contiguous starting at 1 — `migrate` refuses
/// gaps rather than skipping DDL.
public enum Migrations {
    public static let all: [Migration] = [
        SchemaV1.migration,
        SchemaV2.migration,
        SchemaV3.migration,
        SchemaV4.migration,
        SchemaV5.migration,
        SchemaV6.migration,
        SchemaV7.migration,
        SchemaV8.migration,
    ]
}

public enum MigrationError: Error, Equatable, Sendable, CustomStringConvertible {
    /// `meta.schema_version` is ahead of anything the registry can explain.
    case databaseFromFuture(version: Int)
    /// Registry jumps versions (e.g. current=1, next=3).
    case nonContiguousRegistry(found: Int, expected: Int)
    /// Two registry entries claim the same version.
    case duplicateVersion(Int)

    public var description: String {
        switch self {
        case let .databaseFromFuture(v): "database schema version \(v) is newer than this build's registry"
        case let .nonContiguousRegistry(f, e): "migration registry jumps to version \(f), expected \(e)"
        case let .duplicateVersion(v): "migration registry contains version \(v) twice"
        }
    }
}

extension SQLDB {
    /// Current `meta.schema_version`; 0 for a database with no `meta` table
    /// (brand-new file).
    public func currentSchemaVersion() throws -> Int {
        guard try tableExists("meta") else { return 0 }
        let value = try scalar("SELECT value FROM meta WHERE key = 'schema_version';")
        guard case let .text(text)? = value else { return 0 }
        return Int(text) ?? 0
    }

    /// Apply every pending migration, each in its own transaction, and stamp
    /// `meta.schema_version`. Returns the versions applied this call (empty =
    /// already current, so repeat calls are safe/idempotent).
    ///
    /// On the first migration of a fresh database `meta.created_at` is also
    /// stamped with the current UTC instant (ISO-8601, §5 convention).
    @discardableResult
    public func migrate(
        registry: [Migration] = Migrations.all,
        upTo target: Int? = nil
    ) throws -> [Int] {
        let ordered = registry.sorted { $0.version < $1.version }
        var seen = Set<Int>()
        for m in ordered {
            guard seen.insert(m.version).inserted else {
                throw MigrationError.duplicateVersion(m.version)
            }
        }
        var current = try currentSchemaVersion()
        if let highest = ordered.last?.version, current > highest {
            throw MigrationError.databaseFromFuture(version: current)
        }
        let ceiling = target ?? Int.max
        var applied: [Int] = []
        for m in ordered where m.version > current && m.version <= ceiling {
            guard m.version == current + 1 else {
                throw MigrationError.nonContiguousRegistry(found: m.version, expected: current + 1)
            }
            // One transaction per migration: a failed statement leaves the
            // version stamp behind, so a retry re-runs the whole step.
            try beginLevel()
            do {
                for statement in m.statements {
                    try exec(statement)
                }
                try stamp(key: "schema_version", value: String(m.version))
                try stampIfAbsent(key: "created_at", value: Self.utcNowISO8601())
                try commitLevel()
            } catch {
                unwindLevel()
                throw error
            }
            applied.append(m.version)
            current = m.version
        }
        return applied
    }

    private func stamp(key: String, value: String) throws {
        try run(
            "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
            params: [key, value]
        )
    }

    private func stampIfAbsent(key: String, value: String) throws {
        try run(
            "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO NOTHING;",
            params: [key, value]
        )
    }

    /// ISO-8601 UTC (e.g. `2026-11-25T14:03:11Z`) — §5 `created_at` format.
    static func utcNowISO8601(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .gmt
        return formatter.string(from: date)
    }
}
