import Foundation
import Testing

@testable import KeelogPersistence

/// Hard lint (WI-003 card): SQL must never be built by string interpolation.
/// Values go through `sqlite3_bind_*` via `SQLParameter`; SQL text is static.
///
/// The heuristic: a Swift string literal that *begins* with a SQL statement
/// keyword and also contains `\(…)` interpolation anywhere inside the same
/// literal. Identifier-position concatenation of compiler-derived values
/// (savepoint names from an `Int` depth counter, `PRAGMA table_info(<name>)`
/// in tests with names from static lists) is permitted — those spots use
/// `+` concatenation, which this scan (like the original grep the card
/// prescribes) deliberately targets only at `\( … )`.
///
/// This file is skipped: its own NSRegularExpression pattern contains SQL
/// keywords next to escaped interpolation markers and would self-flag.
@Test("no interpolated SQL anywhere in package sources (grep-style audit)")
func noInterpolatedSQLInPackageSources() throws {
    let here = URL(fileURLWithPath: #filePath)
    // .../Packages/KeelogPersistence/Tests/KeelogPersistenceTests/<this file>
    let packageRoot = here
        .deletingLastPathComponent()   // KeelogPersistenceTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // KeelogPersistence
    #expect(packageRoot.lastPathComponent == "KeelogPersistence")

    let pattern = #""[ \t\n\r]*(?:SELECT|INSERT[ \t\n\r]+INTO|UPDATE|DELETE[ \t\n\r]+FROM|CREATE[ \t\n\r]+(?:UNIQUE[ \t\n\r]+)?(?:TABLE|INDEX|VIEW|TRIGGER)|DROP[ \t\n\r]+(?:TABLE|INDEX|VIEW)|ALTER[ \t\n\r]+TABLE|PRAGMA|VALUES|SAVEPOINT|BEGIN|COMMIT|ROLLBACK|RELEASE)\b[^"]*\\\("#
    let regex = try NSRegularExpression(pattern: pattern, options: [])

    var offenders: [String] = []
    var scanned = 0
    let fm = FileManager.default
    for dirName in ["Sources", "Tests"] {
        let dir = packageRoot.appendingPathComponent(dirName, isDirectory: true)
        guard let walker = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            Issue.record("cannot walk \(dir.path)")
            continue
        }
        for case let url as URL in walker {
            guard url.pathExtension == "swift", url.path != here.path else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            scanned += 1
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let line = text[..<String.Index(utf16Offset: match.range.location, in: text)]
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .count
                offenders.append(url.path + ":" + String(line))
            }
        }
    }
    // Sanity that the scanner is actually looking at something.
    #expect(scanned >= 8, "audit only saw \(scanned) files — walk is broken")
    #expect(offenders.isEmpty, "SQL built with string interpolation (bind instead): \(offenders.joined(separator: " | "))")
}
