import Foundation

/// Test-lane convenience: load `.sql` fixture files into a database.
///
/// WI-003 exposes it `public` (not `@testable`-only) on purpose: the app
/// target and later test lanes (repos, interchange round-trips, Eval) seed
/// scratch databases the same way. Fixtures run through `exec` as a script —
/// fixture files are trusted repo content, never user input, so the
/// no-interpolation rule (enforced over Swift sources by the audit test)
/// doesn't apply to the SQL text itself; parameters in fixtures are still
/// expected to be plain literals chosen by the test author.
extension SQLDB {
    /// Execute a multi-statement SQL script held in memory.
    public func loadFixtureSQL(_ sql: String) throws {
        try exec(sql)
    }

    /// Read `url` as UTF-8 and execute it as a fixture script.
    public func loadFixtureFile(at url: URL) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        try loadFixtureSQL(text)
    }
}
