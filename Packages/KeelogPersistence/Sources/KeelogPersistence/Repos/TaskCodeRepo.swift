import Foundation
import KeelogDomain

/// `task_codes` table (architecture §5). PK is the code string itself
/// (`TaskCode.id == code`).
public struct TaskCodeRepo: Sendable {
    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    private static let columns = "code, label, grp, builtin"

    /// Idempotently seed the builtin taxonomy
    /// (`KeelogDomain.TaskTaxonomy.starterTaskCodes()`), one transaction,
    /// bound parameters, `ON CONFLICT(code) DO NOTHING` — re-running never
    /// duplicates and never clobbers user edits to existing rows (WI-004
    /// card). Returns the number of rows actually inserted this call.
    ///
    /// **Note on "on first migration":** migration statements run through
    /// `exec` without bind parameters, and interpolating taxonomy data into
    /// DDL text would violate the WI-003 no-interpolated-SQL audit. The seed
    /// therefore lives here as a bind-parameterized repository call the
    /// composition root runs once at startup (after `migrate()`); it is
    /// idempotent, so "first" is not a requirement.
    @discardableResult
    public func seedBuiltinTaxonomy() async throws -> Int {
        let codes = TaskTaxonomy.starterTaskCodes()
        return try await db.transaction { db in
            var inserted = 0
            for code in codes {
                inserted += try await db.runReturningChanges(
                    "INSERT INTO task_codes(code, label, grp, builtin) VALUES(?, ?, ?, ?)"
                        + " ON CONFLICT(code) DO NOTHING;",
                    params: [code.code, code.label, code.group, code.builtin]
                )
            }
            return inserted
        }
    }

    @discardableResult
    public func upsert(_ taskCode: TaskCode) async throws -> TaskCode {
        try await db.run(
            "INSERT INTO task_codes(code, label, grp, builtin) VALUES(?, ?, ?, ?)"
                + " ON CONFLICT(code) DO UPDATE SET label = excluded.label,"
                + " grp = excluded.grp, builtin = excluded.builtin;",
            params: [taskCode.code, taskCode.label, taskCode.group, taskCode.builtin]
        )
        return taskCode
    }

    public func fetch(code: String) async throws -> TaskCode? {
        let row = try await db.rows(
            "SELECT " + Self.columns + " FROM task_codes WHERE code = ?;",
            params: [code]
        ).first
        return try row.map(Self.taskCode)
    }

    /// Seed order first (builtin insertion order via rowid), then user codes
    /// alphabetically — matches the prototype's UX grouping.
    public func list(group: String? = nil) async throws -> [TaskCode] {
        var sql = "SELECT " + Self.columns + " FROM task_codes"
        var params: [any SQLParameter] = []
        if let group {
            sql += " WHERE grp = ?"
            params.append(group)
        }
        sql += " ORDER BY builtin DESC, rowid ASC, code ASC;"
        let rows = try await db.rows(sql, params: params)
        return try rows.map(Self.taskCode)
    }

    @discardableResult
    public func delete(code: String) async throws -> Bool {
        return try await db.runReturningChanges("DELETE FROM task_codes WHERE code = ?;", params: [code]) > 0
   }

    static func taskCode(_ row: SQLDB.Row) throws -> TaskCode {
        let rowID = row.rowID(column: "code")
        return TaskCode(
            code: try row.requireText("code", rowID: rowID),
            label: try row.requireText("label", rowID: rowID),
            group: try row.optionalText("grp", rowID: rowID),
            builtin: try row.requireBool("builtin", rowID: rowID)
        )
    }
}
