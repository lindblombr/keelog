import Foundation
import Testing

/// docs/01 §3 glossary rule, automated (WI-008 card: "automated
/// banned-word scan test"). Every user-visible surface — App screens and
/// the Pipelines copy/log tables — is scanned for banned vocabulary inside
/// string literals. The advanced settings screen (where the user pastes
/// the access code) is the documented exemption.
@Suite("Glossary scan (design §3)")
struct GlossaryScanTests {
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KeelogPipelinesTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // KeelogPipelines
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
    }

    /// Never show, per the §3 table (plus the §3-adjacent internals words
    /// CONTEXT rule 7 names).
    private static let banned = [
        "llm", "model", "models", "prompt", "prompts", "token", "tokens",
        "temperature", "api key", "bearer", "endpoint", "ocr", "vision",
        "hallucination", "embedding", "embeddings", "vector", "chunk",
    ]

    @Test("No banned vocabulary in user-facing string literals")
    func bannedWordsAbsent() throws {
        let appDir = Self.repoRoot.appendingPathComponent("App", isDirectory: true)
        let pipelinesDir = Self.repoRoot
            .appendingPathComponent("Packages/KeelogPipelines/Sources/KeelogPipelines", isDirectory: true)
        var files: [URL] = []
        if let walker = FileManager.default.enumerator(at: appDir, includingPropertiesForKeys: nil) {
            for case let url as URL in walker where url.pathExtension == "swift" {
                // Exemption: the advanced settings screen (§3 "advanced
                // screen may say …").
                let name = url.deletingPathExtension().lastPathComponent
                if name.hasPrefix("SettingsView") || name.contains("Advanced") { continue }
                files.append(url)
            }
        }
        for name in ["InvoicePrompts", "InvoiceReconciliation", "DocReading", "InvoiceExtraction"] {
            files.append(pipelinesDir.appendingPathComponent("\(name).swift"))
        }
        #expect(files.count >= 8)

        let literal = try NSRegularExpression(
            pattern: "\"((?:[^\"\\\\\\n]|\\\\.)*)\"", options: [])
        var offenders: [String] = []
        for file in files {
            let stripped = try Self.stripComments(contentsOf: file)
            let text = stripped as NSString
            for match in literal.matches(in: stripped, range: NSRange(location: 0, length: text.length)) {
                let raw = text.substring(with: match.range(at: 1))
                // Literals below the length/space bar are identifiers,
                // format keys, MIME types and log categories — not copy.
                guard raw.count >= 20, raw.contains(" ") else { continue }
                let lower = raw.lowercased()
                for word in Self.banned
                where lower.range(of: "\\b\(word)\\b", options: .regularExpression) != nil {
                    offenders.append("\(file.lastPathComponent): [\(word)] \(raw.prefix(90))")
                }
            }
        }
        #expect(offenders.isEmpty, "glossary violations: \(offenders.joined(separator: " || "))")
    }

    /// Remove `/* */` blocks and `//` line comments (incl. `///` docs) so
    /// developer-facing prose can't trip the copy scan.
    static func stripComments(_ text: String) throws -> String {
        let block = try NSRegularExpression(
            pattern: "/\\*[\\s\\S]*?\\*/", options: [])
        var stripped = block.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length),
            withTemplate: "")
        let line = try NSRegularExpression(pattern: "//.*$", options: [.anchorsMatchLines])
        stripped = line.stringByReplacingMatches(
            in: stripped, range: NSRange(location: 0, length: (stripped as NSString).length),
            withTemplate: "")
        return stripped
    }

    static func stripComments(contentsOf url: URL) throws -> String {
        try stripComments(String(contentsOf: url, encoding: .utf8))
    }
}
