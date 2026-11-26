import Foundation

/// Fixture layout (docs/04 §5, WI-008 contract notes). Adding a fixture =
/// drop `<name>.pdf|png` into `Eval/Fixtures/invoices/`, a replay recording
/// into `stub_recordings/`, and a gold annotation into `gold/` — zero code
/// changes (WI-015 acceptance).
public enum EvalLayout {
    /// Repo root resolved from this file's compile-time path first (the
    /// package builds in place, so `.build` lives next to `Sources/`), with
    /// a cwd walk-up as fallback for relocated builds.
    public static func repoRoot(startingAt start: URL = URL(fileURLWithPath: #filePath)) -> URL {
        let fromSource = start
            .deletingLastPathComponent() // KeelogEvalKit
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // KeelogEvalKit (package)
            .deletingLastPathComponent() // Packages
        if FileManager.default.fileExists(
            atPath: fromSource.appendingPathComponent("Eval/Fixtures", isDirectory: true).path
        ) {
            return fromSource
        }
        var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        for _ in 0..<6 {
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("Eval/Fixtures", isDirectory: true).path
            ) {
                return dir
            }
            dir.deleteLastPathComponent()
        }
        return fromSource
    }

    public static func invoicesDir(root: URL? = nil) -> URL {
        let root = root ?? repoRoot()
        return root.appendingPathComponent("Eval/Fixtures/invoices", isDirectory: true)
    }

    public static func manualsDir(root: URL? = nil) -> URL {
        let root = root ?? repoRoot()
        return root.appendingPathComponent("Eval/Fixtures/manuals", isDirectory: true)
    }

    /// One invoice fixture = gold annotation + document + (replay mode) a
    /// StubProvider recording. Gold files are the discovery unit.
    public static func goldDir(invoices: URL) -> URL {
        invoices.appendingPathComponent("gold", isDirectory: true)
    }

    public static func recordingsDir(invoices: URL) -> URL {
        invoices.appendingPathComponent("stub_recordings", isDirectory: true)
    }

    public static func recording(for document: String, in invoices: URL) -> URL {
        recordingsDir(invoices: invoices)
            .appendingPathComponent((document as NSString).deletingPathExtension)
            .appendingPathExtension("stub.json")
    }
}

/// A discovered invoice fixture (docs/04 §5.1 gold set entry).
public struct InvoiceFixture: Sendable, Equatable {
    public var gold: InvoiceGold
    public var documentURL: URL
    public var recordingURL: URL

    public init(gold: InvoiceGold, documentURL: URL, recordingURL: URL) {
        self.gold = gold
        self.documentURL = documentURL
        self.recordingURL = recordingURL
    }

    public var name: String { gold.fixture }
}

public enum EvalFixtureError: Error, CustomStringConvertible, Equatable {
    case noGoldFiles(dir: String)
    case missingDocument(fixture: String, path: String)
    case missingRecording(fixture: String, path: String)
    case unreadable(path: String, reason: String)

    public var description: String {
        switch self {
        case .noGoldFiles(let dir): return "no gold/*.gold.json annotations found under \(dir)"
        case .missingDocument(let f, let p): return "fixture \(f): document not found at \(p)"
        case .missingRecording(let f, let p): return "fixture \(f): replay recording not found at \(p)"
        case .unreadable(let p, let r): return "cannot read \(p): \(r)"
        }
    }
}

public enum FixtureLoader {
    /// Load every `gold/*.gold.json` in `dir`, pairing each with its
    /// document and recording. Sorted by fixture name (stable reports).
    /// Throws only when the directory itself is unusable; a fixture whose
    /// document/recording is missing is a configuration error and throws
    /// (silently skipping a fixture would fake a green gate).
    public static func loadInvoiceFixtures(
        from invoices: URL,
        requireRecording: Bool,
        filter: String? = nil
    ) throws -> [InvoiceFixture] {
        let gold = EvalLayout.goldDir(invoices: invoices)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: gold.path) else {
            throw EvalFixtureError.noGoldFiles(dir: gold.path)
        }
        let names = entries.filter { $0.hasSuffix(".gold.json") }.sorted()
        guard !names.isEmpty else { throw EvalFixtureError.noGoldFiles(dir: gold.path) }
        var result: [InvoiceFixture] = []
        for entry in names {
            let url = gold.appendingPathComponent(entry)
            let annotation: InvoiceGold
            do {
                annotation = try InvoiceGold.load(from: url)
            } catch {
                throw EvalFixtureError.unreadable(path: url.path, reason: "\(error)")
            }
            if let filter, !annotation.fixture.contains(filter) { continue }
            let doc = invoices.appendingPathComponent(annotation.document)
            guard fm.fileExists(atPath: doc.path) else {
                throw EvalFixtureError.missingDocument(fixture: annotation.fixture, path: doc.path)
            }
            let rec = EvalLayout.recording(for: annotation.document, in: invoices)
            if requireRecording, !fm.fileExists(atPath: rec.path) {
                throw EvalFixtureError.missingRecording(fixture: annotation.fixture, path: rec.path)
            }
            result.append(InvoiceFixture(gold: annotation, documentURL: doc, recordingURL: rec))
        }
        return result
    }
}
