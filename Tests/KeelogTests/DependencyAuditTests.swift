import Foundation
import Testing

@testable import KeelogDomain

/// WI-001 deliverable: the dependency-manifest audit from architecture §2
/// ("CI-enforced by a dependency-manifest audit test"). Runs
/// `Scripts/audit-deps.sh` against the repo root and fails on any remote
/// dependency URL, plus a belt-and-braces in-process scan.
@Suite("Dependency audit (ADR-001)")
struct DependencyAuditTests {
    /// Repo root derived from this source file's compile-time path
    /// (<root>/Tests/KeelogTests/<this file>).
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // KeelogTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
    }

    @Test("audit-deps.sh exits 0 on the committed manifests")
    func auditScriptPasses() throws {
        let script = Self.repoRoot.appendingPathComponent("Scripts/audit-deps.sh")
        try #require(
            FileManager.default.isExecutableFile(atPath: script.path),
            "Scripts/audit-deps.sh must exist and be executable"
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, Self.repoRoot.path]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()

        let stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(
            process.terminationStatus == 0,
            "audit-deps.sh failed (\(process.terminationStatus)):\n\(stdout)\(stderr)"
        )
    }

    @Test("no Package.swift / project.yml references a remote URL")
    func directManifestScan() throws {
        let manifests = try Self.manifests()
        #expect(manifests.count >= 6, "expected 5 package manifests + project.yml, found \(manifests.count)")
        let remote = try NSRegularExpression(pattern: #"https?://|url:|git@"#)
        for url in manifests {
            let text = try String(contentsOf: url, encoding: .utf8)
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#") || trimmed.hasPrefix("//") { continue }
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                #expect(
                    remote.firstMatch(in: String(line), range: range) == nil,
                    "remote dependency reference in \(url.lastPathComponent): \(trimmed)"
                )
            }
        }
    }

    private static func manifests() throws -> [URL] {
        let root = repoRoot
        var results: [URL] = [root.appendingPathComponent("project.yml")]
        let packagesDir = root.appendingPathComponent("Packages")
        for pkg in try FileManager.default.contentsOfDirectory(at: packagesDir, includingPropertiesForKeys: nil) {
            let manifest = pkg.appendingPathComponent("Package.swift")
            if FileManager.default.fileExists(atPath: manifest.path) { results.append(manifest) }
        }
        return results.filter { FileManager.default.fileExists(atPath: $0.path) }
    }
}

/// Scaffold link proof: the app-level test target genuinely compiles against
/// the packages (layering entry point for later cards).
@Test("app test target links packages")
func packageLinkage() {
    #expect(KeelogDomainInfo.layerName == "KeelogDomain")
}
