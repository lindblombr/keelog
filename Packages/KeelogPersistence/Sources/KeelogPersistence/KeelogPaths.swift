import Foundation

/// Standard on-disk layout (ADR-006: App Sandbox container,
/// `Application Support/Keelog/` holds DB + doc store + logs).
///
/// The root is injectable so tests/Eval can point the whole stack at a
/// temp directory (architecture §16); production resolves the sandbox
/// container path, verified at runtime on this host as
/// `~/Library/Containers/com.keelog.app/Data/Library/Application Support/Keelog`
/// (docs/ENV-NOTES.md — `applicationSupportDirectory` inside the sandbox
/// already lands there, so no path special-casing is needed).
public struct KeelogPaths: Sendable {
    /// Data root, e.g. `…/Application Support/Keelog`.
    public let root: URL

    public init(root: URL) { self.root = root }

    /// `keelog.db` (WI-003's SQLDB file). WAL sidecars (`-wal`, `-shm`)
    /// appear next to it while open.
    public var databaseURL: URL {
        root.appendingPathComponent("keelog.db", isDirectory: false)
    }

    /// Root handed to ``DocumentStore`` (which creates `documents/` below
    /// it).
    public var documentsRoot: URL { root }

    /// `logs/` directory (os.log is primary; this is for exported bundles).
    public var logsDirectoryURL: URL {
        root.appendingPathComponent("logs", isDirectory: true)
    }

    /// Resolve + optionally create the production root:
    /// `Application Support/Keelog`.
    public static func defaultRoot(fileManager: FileManager = .default, create: Bool = true) throws -> URL {
        let base = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: create
        )
        let keelog = base.appendingPathComponent("Keelog", isDirectory: true)
        if create {
            try fileManager.createDirectory(at: keelog, withIntermediateDirectories: true)
        }
        return keelog
    }

    /// Production paths in one shot.
    public static func standard(fileManager: FileManager = .default) throws -> KeelogPaths {
        KeelogPaths(root: try defaultRoot(fileManager: fileManager))
    }
}
