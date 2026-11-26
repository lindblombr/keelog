import Foundation
import CryptoKit
import KeelogKeychain
import UniformTypeIdentifiers
import os

/// A file as stored by ``DocumentStore``.
public struct StoredDoc: Sendable, Equatable {
    /// Lowercase hex SHA-256 of the file bytes (content address).
    public var sha256: String
    /// Path relative to the store root, e.g. `documents/<sha>.pdf` — this is
    /// what `documents.stored_path` holds (§5).
    public var storedPath: String
    /// Absolute URL of the stored copy.
    public var url: URL
    /// MIME type derived from the extension via UTType (FR-2 list).
    public var mime: String
    /// Original filename — metadata for the documents row only, never used
    /// for storage or classification (design L8).
    public var originalFilename: String
    public var byteCount: Int

    public init(
        sha256: String,
        storedPath: String,
        url: URL,
        mime: String,
        originalFilename: String,
        byteCount: Int
    ) {
        self.sha256 = sha256
        self.storedPath = storedPath
        self.url = url
        self.mime = mime
        self.originalFilename = originalFilename
        self.byteCount = byteCount
    }
}

/// Content-addressed document file store (architecture §4/§13, ADR-006):
/// `<root>/documents/<sha256>.<ext>`. Imports **copy**; the original file is
/// never moved, modified, or deleted (WI-004 acceptance). Duplicate content
/// collapses onto the same stored path by hash — a re-import never reads or
/// rewrites the existing copy.
///
/// Reference counting: the store tracks retains from its own `import` calls
/// plus explicit ``retain(sha:)``/``release(sha:)`` (JobQueue re-runs,
/// interchange restore). ``delete(sha:)`` only removes the file at count 0.
/// The *durable* half of the rule lives in the database — pair this actor
/// with `DocumentRepo.isReferenced(sha256:)` (unique `doc_sha` index) in
/// pipelines before deleting anything (the in-memory count starts fresh
/// after relaunch by design; the DB is the truth).
public actor DocumentStore {
    public nonisolated let root: URL
    private let fileManager: FileManager
    private var refCounts: [String: Int] = [:]

    private static let log = Logger(subsystem: "com.keelog.app", category: "persist")

    /// `root` is the Keelog data directory (``KeelogPaths``/`root:`); the
    /// `documents/` subdirectory is created on demand. Injectable root per
    /// architecture §16 ("DocumentStore rooted at any URL").
    public init(root: URL, fileManager: FileManager = .default) {
        self.root = root
        self.fileManager = fileManager
    }

    public nonisolated var documentsDirectory: URL {
        // No `isDirectory:` flag — a clean path keeps URL equality sane in
        // both directions (root ⇄ stored_path).
        root.appendingPathComponent("documents")
    }

    /// FR-2: pdf, jpeg, png, tiff, heic.
    public static let supportedTypes: [UTType] = [.pdf, .jpeg, .png, .tiff, .heic]

    /// MIME for a supported extension, nil when unsupported.
    public static func mime(forFileExtension ext: String) -> String? {
        guard let type = UTType(filenameExtension: ext.lowercased()),
              supportedTypes.contains(type)
        else { return nil }
        return type.preferredMIMEType
    }

    // MARK: - Import

    /// Copy `fileURL` into the store under its SHA-256. Never mutates the
    /// original. Duplicate content returns the same `sha256`/`storedPath`
    /// and bumps the reference count.
    public func ingest(fileURL: URL) throws -> StoredDoc {
        let ext = fileURL.pathExtension.lowercased()
        guard let mime = Self.mime(forFileExtension: ext) else {
            // Filenames are user data; log through the redactor (rule 5).
            Self.log.warning(
                "rejected unsupported file type for \(Self.redact(fileURL.lastPathComponent), privacy: .public)"
            )
            throw KeelogError.unsupportedFormat(ext.isEmpty ? fileURL.lastPathComponent : ext)
        }

        let (digest, byteCount) = try Self.sha256(of: fileURL)
        let fileName = digest + "." + ext
        let dest = documentsDirectory.appendingPathComponent(fileName)

        if !fileManager.fileExists(atPath: dest.path) {
            try fileManager.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
            // Copy → atomic rename: readers never observe a half-written file.
            let temp = documentsDirectory.appendingPathComponent(".import-\(UUID().uuidString)")
            do {
                try fileManager.copyItem(at: fileURL, to: temp)
                if fileManager.fileExists(atPath: dest.path) {
                    // Lost a same-content race with another importer.
                    try? fileManager.removeItem(at: temp)
                } else {
                    try fileManager.moveItem(at: temp, to: dest)
                }
            } catch {
                try? fileManager.removeItem(at: temp)
                throw error
            }
        }

        refCounts[digest, default: 0] += 1
        return StoredDoc(
            sha256: digest,
            storedPath: Self.storedPath(sha256: digest, filename: fileURL.lastPathComponent, mimeHint: nil),
            url: dest,
            mime: mime,
            originalFilename: fileURL.lastPathComponent,
            byteCount: byteCount
        )
    }

    /// Ingest raw bytes (JSON-interchange embedded `data`, docs/05 §4.a).
    /// Same content-addressed rules as ``ingest(fileURL:)``; the extension
    /// comes from `filename` or `mimeHint` (either may supply it), falling
    /// back to `bin` when neither maps to an FR-2 type — the bytes are still
    /// stored under their true sha256, only the suffix is a guess.
    public func ingest(data: Data, filename: String, mimeHint: String?) throws -> StoredDoc {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let path = Self.storedPath(sha256: digest, filename: filename, mimeHint: mimeHint)
        let dest = url(for: path)
        if !fileManager.fileExists(atPath: dest.path) {
            try fileManager.createDirectory(at: documentsDirectory, withIntermediateDirectories: true)
            let temp = documentsDirectory.appendingPathComponent(".import-" + UUID().uuidString)
            do {
                try data.write(to: temp, options: .atomic)
                if fileManager.fileExists(atPath: dest.path) {
                    try? fileManager.removeItem(at: temp)
                } else {
                    try fileManager.moveItem(at: temp, to: dest)
                }
            } catch {
                try? fileManager.removeItem(at: temp)
                throw error
            }
        }
        refCounts[digest, default: 0] += 1
        let resolvedMime = UTType(filenameExtension: dest.pathExtension)?.preferredMIMEType
            ?? mimeHint ?? "application/octet-stream"
        return StoredDoc(
            sha256: digest,
            storedPath: path,
            url: dest,
            mime: resolvedMime,
            originalFilename: filename,
            byteCount: data.count
        )
    }

    /// The canonical `documents/<sha>.<ext>` relative path for content under
    /// `sha256`. Single source of truth so the interchange Importer can
    /// derive `stored_path` *before* the file write (DB rows commit first;
    /// docs/05 §6 "documents with matching sha256 keep storage files").
    public static func storedPath(sha256: String, filename: String?, mimeHint: String?) -> String {
        "documents/" + sha256 + "." + fileExtension(filename: filename, mimeHint: mimeHint)
    }

    /// Extension for a stored copy: filename extension wins, mime is the
    /// fallback, `bin` when neither maps to a supported FR-2 type.
    private static func fileExtension(filename: String?, mimeHint: String?) -> String {
        if let filename {
            let ext = (filename as NSString).pathExtension.lowercased()
            if !ext.isEmpty, mime(forFileExtension: ext) != nil { return ext }
        }
        if let mimeHint, let type = UTType(mimeType: mimeHint), supportedTypes.contains(type),
           let ext = type.preferredFilenameExtension {
            return ext
        }
        return "bin"
    }

    /// Card-exact spelling (`import(fileURL:)`); delegates to ``ingest(fileURL:)``
    /// because `import` needs backticks at most call sites.
    @discardableResult
    public func `import`(fileURL: URL) throws -> StoredDoc {
        try ingest(fileURL: fileURL)
    }

    // MARK: - Lookup

    /// Resolve a stored row's `stored_path` against the root. Multi-part
    /// paths go through `URL(fileURLWithPath:)` — `appendingPathComponent`
    /// would percent-encode the embedded slash.
    public nonisolated func url(for storedPath: String) -> URL {
        URL(fileURLWithPath: root.path + "/" + storedPath)
    }

    /// Resolve by content address (scans the extension suffix). Constructed
    /// through `url(for:)` so both accessors yield identical URLs.
    public func fileURL(forSHA256 sha256: String) -> URL? {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: documentsDirectory,
            includingPropertiesForKeys: nil
        ) else { return nil }
        guard let name = entries.first(where: {
            $0.lastPathComponent == sha256 || $0.lastPathComponent.hasPrefix(sha256 + ".")
        })?.lastPathComponent else { return nil }
        return url(for: "documents/" + name)
    }

    public func exists(sha256: String) -> Bool {
        fileURL(forSHA256: sha256) != nil
    }

    // MARK: - Reference counting & deletion

    public func referenceCount(sha256: String) -> Int {
        refCounts[sha256] ?? 0
    }

    /// Pin a stored file (a job is about to read it, an export is in
    /// flight…). Returns the new count.
    @discardableResult
    public func retain(sha256: String) -> Int {
        refCounts[sha256, default: 0] += 1
        return refCounts[sha256]!
    }

    /// Unpin after ``retain(sha256:)`` / ``import(fileURL:)``. Clamped at 0.
    @discardableResult
    public func release(sha256: String) -> Int {
        let next = max(0, (refCounts[sha256] ?? 0) - 1)
        refCounts[sha256] = next
        return next
    }

    /// Delete the stored file **only** when this store holds no references
    /// (WI-004 card: "delete(sha) if unreferenced"). Callers must also check
    /// `DocumentRepo.isReferenced(sha256:)` for the durable half. Returns
    /// false when references remain or no file exists.
    @discardableResult
    public func delete(sha256: String) throws -> Bool {
        guard referenceCount(sha256: sha256) == 0 else {
            Self.log.info("delete refused, \(self.referenceCount(sha256: sha256)) references remain")
            return false
        }
        guard let url = fileURL(forSHA256: sha256) else { return false }
        try fileManager.removeItem(at: url)
        return true
    }

    // MARK: - Stats

    /// Total bytes held under `documents/`.
    public func totalSize() -> Int {
        guard let enumerator = fileManager.enumerator(
            at: documentsDirectory,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in true }
        ) else { return 0 }
        var total = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            total += values?.fileSize ?? 0
        }
        return total
    }

    // MARK: - Hashing

    /// SHA-256 of a file's bytes → lowercase hex + byte count.
    /// (One-shot: this SDK's CryptoKit exposes no incremental API —
    /// `SHA256.Hasher`/`IncrementalHash` are gone on macOS 27 — so invoice
    /// and manual PDFs are hashed from a single read. Their sizes make this
    /// a non-issue; revisit if huge manuals show up.)
    static func sha256(of fileURL: URL) throws -> (hex: String, bytes: Int) {
        let data = try Data(contentsOf: fileURL)
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (hex, data.count)
    }

    static func redact(_ message: String) -> String {
        SecretRedaction.shared.redact(message)
    }
}
