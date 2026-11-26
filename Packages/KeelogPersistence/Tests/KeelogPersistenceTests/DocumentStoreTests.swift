import Foundation
import CryptoKit
import Testing

@testable import KeelogPersistence
import KeelogDomain

/// Fake PDF-ish bytes — the store content-addresses, it does not parse.
private func sampleBytes(_ marker: String) -> Data {
    Data(("%PDF-1.4 fake invoice — " + marker).utf8)
}

@Suite("DocumentStore (temp dir)")
struct DocumentStoreTests {
    private func makeOriginal(_ dir: URL, name: String, _ data: Data) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    @Test("import stores <sha256>.<ext> under documents/, bytes match, original untouched")
    func importBasics() async throws {
        let dir = try makeTempDir(tag: "store")
        let store = DocumentStore(root: dir)
        let bytes = sampleBytes("marsh-marine")
        let original = try makeOriginal(dir, name: "invoice.pdf", bytes)

        let stored = try await store.ingest(fileURL: original)
        let expected = SHA256.hash(data: bytes)
        #expect(stored.sha256 == expected.map { String(format: "%02x", $0) }.joined())
        #expect(stored.storedPath == "documents/" + stored.sha256 + ".pdf")
        #expect(stored.mime == "application/pdf")
        #expect(stored.originalFilename == "invoice.pdf")
        #expect(stored.byteCount == bytes.count)

        // Stored copy is byte-identical and lives inside documents/.
        let storedBytes = try Data(contentsOf: store.url(for: stored.storedPath))
        #expect(storedBytes == bytes)
        #expect(stored.url == dir.appendingPathComponent("documents").appendingPathComponent(stored.sha256 + ".pdf"))

        // The original is still there, unchanged (never mutated).
        #expect(try Data(contentsOf: original) == bytes)
    }

    @Test("acceptance: import survives the original being moved away")
    func survivesOriginalMoved() async throws {
        let dir = try makeTempDir(tag: "store-move")
        let store = DocumentStore(root: dir)
        let bytes = sampleBytes("moved")
        let original = try makeOriginal(dir, name: "receipt.png", bytes)
        let stored = try await store.ingest(fileURL: original)

        let elsewhere = dir.appendingPathComponent("elsewhere.png")
        try FileManager.default.moveItem(at: original, to: elsewhere)
        try FileManager.default.removeItem(at: elsewhere)

        #expect(try Data(contentsOf: store.url(for: stored.storedPath)) == bytes)
        #expect(await store.exists(sha256: stored.sha256))
    }

    @Test("duplicate import: same content ⇒ same sha + path; refcount gates delete")
    func duplicateImportAndRefcount() async throws {
        let dir = try makeTempDir(tag: "store-dupe")
        let store = DocumentStore(root: dir)
        let bytes = sampleBytes("same bytes")
        let a = try makeOriginal(dir, name: "a.pdf", bytes)
        let b = try makeOriginal(dir, name: "copy-under-different-name.pdf", bytes)

        let first = try await store.ingest(fileURL: a)
        let second = try await store.ingest(fileURL: b)
        #expect(first.sha256 == second.sha256, "dedupe by content")
        #expect(first.storedPath == second.storedPath)
        #expect(second.originalFilename == "copy-under-different-name.pdf", "metadata is per-import")
        #expect(await store.referenceCount(sha256: first.sha256) == 2)

        // Still referenced → delete refused, file intact (card's refcount rule).
        #expect(try await store.delete(sha256: first.sha256) == false)
        #expect(await store.exists(sha256: first.sha256))
        _ = await store.release(sha256: first.sha256)
        #expect(try await store.delete(sha256: first.sha256) == false)
        _ = await store.release(sha256: first.sha256)
        #expect(try await store.delete(sha256: first.sha256) == true)
        #expect(!(await store.exists(sha256: first.sha256)))
        // A second delete is a harmless false; the durable half of the rule
        // (documents.stored_path) is checked via DocumentRepo next test.
        #expect(try await store.delete(sha256: first.sha256) == false)
    }

    @Test("retain/release pin against deletion")
    func retainRelease() async throws {
        let dir = try makeTempDir(tag: "store-retain")
        let store = DocumentStore(root: dir)
        let bytes = sampleBytes("pinned")
        let file = try makeOriginal(dir, name: "pinned.pdf", bytes)
        let stored = try await store.ingest(fileURL: file)
        _ = await store.release(sha256: stored.sha256) // import count back to 0
        #expect(await store.retain(sha256: stored.sha256) == 1)
        #expect(try await store.delete(sha256: stored.sha256) == false)
        #expect(await store.release(sha256: stored.sha256) == 0)
        #expect(try await store.delete(sha256: stored.sha256) == true)
    }

    @Test("unsupported types are refused with KeelogError.unsupportedFormat")
    func unsupportedFormats() async throws {
        let dir = try makeTempDir(tag: "store-bad")
        let store = DocumentStore(root: dir)
        let gif = try makeOriginal(dir, name: "animation.gif", Data("GIF89a".utf8))
        await #expect(throws: KeelogError.unsupportedFormat("gif")) {
            _ = try await store.ingest(fileURL: gif)
        }
        let noExt = try makeOriginal(dir, name: "README", Data("x".utf8))
        await #expect(throws: KeelogError.unsupportedFormat("README")) {
            _ = try await store.ingest(fileURL: noExt)
        }
        // FR-2 supported set all resolve to their MIME types.
        #expect(DocumentStore.mime(forFileExtension: "pdf") == "application/pdf")
        #expect(DocumentStore.mime(forFileExtension: "jpeg") == "image/jpeg")
        #expect(DocumentStore.mime(forFileExtension: "JPG") == "image/jpeg")
        #expect(DocumentStore.mime(forFileExtension: "png") == "image/png")
        #expect(DocumentStore.mime(forFileExtension: "tiff") == "image/tiff")
        #expect(DocumentStore.mime(forFileExtension: "heic") == "image/heic")
        #expect(DocumentStore.supportedTypes.count == 5)
    }

    @Test("unicode filenames import cleanly (content address, not name)")
    func unicodeFilenames() async throws {
        let dir = try makeTempDir(tag: "store-unicode")
        let store = DocumentStore(root: dir)
        let bytes = sampleBytes("unicode")
        let name = "Rechnung — naïve café ✓ 海的老婆.tiff"
        let file = try makeOriginal(dir, name: name, bytes)
        let stored = try await store.ingest(fileURL: file)
        #expect(stored.originalFilename == name)
        #expect(stored.storedPath.hasSuffix(".tiff"))
        #expect(stored.mime == "image/tiff")
        #expect(try Data(contentsOf: store.url(for: stored.storedPath)) == bytes)
    }

    @Test("totalSize sums the store; fileURL(forSHA256:) agrees with url(for storedPath:)")
    func totalSizeAndLookup() async throws {
        let dir = try makeTempDir(tag: "store-size")
        let store = DocumentStore(root: dir)
        #expect(await store.totalSize() == 0) // missing dir is 0, not a crash
        let a = try makeOriginal(dir, name: "a.pdf", sampleBytes("a"))
        let b = try makeOriginal(dir, name: "b.heic", sampleBytes("bb"))
        let storedA = try await store.ingest(fileURL: a)
        let storedB = try await store.ingest(fileURL: b)
        #expect(await store.totalSize() == storedA.byteCount + storedB.byteCount)
        let resolved = try await #require(store.fileURL(forSHA256: storedB.sha256))
        #expect(resolved == store.url(for: storedB.storedPath))
    }

    @Test("StoredDoc plugs straight into the documents row (store ⇄ repo handoff)")
    func storedPathIntoRepository() async throws {
        let dir = try makeTempDir(tag: "store-repo")
        let store = DocumentStore(root: dir)
        let db = try await migratedMemoryDB()
        let bytes = sampleBytes("integrated")
        let file = try makeOriginal(dir, name: "integrated.png", bytes)
        let stored = try await store.ingest(fileURL: file)

        let repo = DocumentRepo(db: db)
        let doc = VesselDocument(
            kind: .invoice, filename: stored.originalFilename, mime: stored.mime,
            sha256: stored.sha256, storedPath: stored.storedPath
        )
        try await repo.insert(doc)
        let row = try await #require(repo.fetch(id: doc.id))
        #expect(row.sha256 == stored.sha256)
        #expect(try await repo.isReferenced(sha256: row.sha256))

        // Stored file resolves from the row's stored_path alone.
        #expect(try Data(contentsOf: store.url(for: row.storedPath)) == bytes)
    }
}

@Suite("KeelogPaths")
struct KeelogPathsTests {
    @Test("injectable root yields stable db/documents/logs layout")
    func injectedRoot() throws {
        let root = try makeTempDir(tag: "paths")
        let paths = KeelogPaths(root: root)
        #expect(paths.databaseURL == root.appendingPathComponent("keelog.db"))
        #expect(paths.documentsRoot == root)
        #expect(paths.logsDirectoryURL.lastPathComponent == "logs")

        // The whole stack must work off an injected root (tests/Eval, §16).
        let store = DocumentStore(root: paths.documentsRoot)
        #expect(store.documentsDirectory == root.appendingPathComponent("documents"))
    }

    @Test("defaultRoot resolves Application Support/Keelog without creating it")
    func defaultRootResolves() throws {
        let url = try KeelogPaths.defaultRoot(create: false)
        #expect(url.lastPathComponent == "Keelog")
        #expect(url.path.hasSuffix("Application Support/Keelog"))
    }
}
