import Foundation
import Testing

/// WI-013 quality bar: "LLM does ZERO arithmetic here" is provable by
/// inspection, and this test is that inspection automated. Three claims:
///  1. KeelogDomain (which contains Scheduler + Matcher) imports NOTHING
///     but Foundation — no KeelogAI, no KeelogPipelines, nowhere.
///  2. The engine files (Scheduler/Matcher/SchedulerTypes/Interval/
///     HoursResolver) mention no AI/provider surface at all, comments
///     included.
///  3. The engines expose no decode path model output could reach.
@Suite("LLM-zero-arithmetic audit (WI-013 grep)", .serialized)
struct NoAIImportAuditTests {
    private var repoRoot: URL {
        var url = URL(fileURLWithPath: #filePath)   // …/Packages/KeelogDomain/Tests/KeelogDomainTests/…
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url
    }

    private func domainSources() throws -> [URL] {
        let dir = repoRoot
            .appendingPathComponent("Packages/KeelogDomain/Sources/KeelogDomain", isDirectory: true)
        let walked = try FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )?.compactMap { $0 as? URL } ?? []
        let top = try FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil
        )
        return Set(walked + top).filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
    }

    @Test("1. KeelogDomain imports only Foundation")
    func domainImportsOnlyFoundation() throws {
        let files = try domainSources()
        #expect(files.count >= 12)
        var auditLines: [String] = []
        for url in files {
            let imports = try String(contentsOf: url, encoding: .utf8)
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("import ") }
            for line in imports {
                #expect(line == "import Foundation",
                        "\(url.lastPathComponent): forbidden import '\(line)'")
            }
            auditLines.append("\(url.lastPathComponent): "
                              + (imports.isEmpty ? "no imports" : imports.joined(separator: ", ")))
        }
        print("GREP-AUDIT KeelogDomain imports:\n  " + auditLines.joined(separator: "\n  "))
    }

    @Test("2. engine files are AI/provider-free text")
    func engineFilesMentionNoAI() throws {
        let root = repoRoot
            .appendingPathComponent("Packages/KeelogDomain/Sources/KeelogDomain", isDirectory: true)
        let banned = [
            "keelogai", "providerclient", "openai", "anthropic", "prompt",
            "temperature", "embedding", "urlsession", "nsurl", "http",
            "llm", "hallucinat",
        ]
        for name in ["Scheduler.swift", "Matcher.swift", "SchedulerTypes.swift",
                     "Interval.swift", "HoursResolver.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(name),
                                  encoding: .utf8).lowercased()
            for token in banned {
                #expect(!text.contains(token), "\(name) mentions '\(token)'")
            }
        }
    }

    @Test("3. no model-output decode entry point in the engines")
    func noDecodePathInEngines() throws {
        let root = repoRoot
            .appendingPathComponent("Packages/KeelogDomain/Sources/KeelogDomain", isDirectory: true)
        for name in ["Scheduler.swift", "Matcher.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(name),
                                  encoding: .utf8)
            #expect(!text.contains("JSONDecoder"))
            #expect(!text.contains("Decodable"))
        }
    }
}
