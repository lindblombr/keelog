import Foundation
import os

/// WI-001 acceptance: prove the app runs inside the App Sandbox container and
/// that `Application Support` is writable at runtime.
///
/// - Debug menu item (Debug ▸ Sandbox Container Probe…) runs the probe and
///   shows the resolved path; remove-able later (WI-014 polish pass).
/// - Headless mode: launched with `KEELOG_SANDBOX_PROBE=1`, the probe runs
///   before AppKit starts and the process prints the result and exits —
///   this is what `make probe` / CI uses.
enum SandboxProbe {
    struct Result {
        let directory: URL
        let probeFile: URL
        let wroteAndReadBack: Bool
    }

    private static let logger = Logger(subsystem: "com.keelog.app", category: "intake")

    @discardableResult
    static func run() -> Result {
        let fileManager = FileManager.default
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
        let directory = base.appendingPathComponent("Keelog", isDirectory: true)
        let probeFile = directory.appendingPathComponent("sandbox-probe.txt")

        var wrote = false
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let payload = "keelog sandbox probe \(ISO8601DateFormatter().string(from: Date()))"
            try payload.write(to: probeFile, atomically: true, encoding: .utf8)
            wrote = (try? String(contentsOf: probeFile, encoding: .utf8)) == payload
        } catch {
            logger.error("sandbox probe failed: \(error.localizedDescription, privacy: .public)")
        }
        return Result(directory: directory, probeFile: probeFile, wroteAndReadBack: wrote)
    }

    /// Called from `KeelogApp.init()`. Exits the process in headless mode.
    static func runHeadlessProbeAndExitIfRequested() {
        guard ProcessInfo.processInfo.environment["KEELOG_SANDBOX_PROBE"] != nil else { return }
        let result = run()
        print("sandbox application-support: \(result.directory.path)")
        print("sandbox probe file: \(result.probeFile.path)")
        print("sandbox probe write+read: \(result.wroteAndReadBack ? "OK" : "FAILED")")
        fflush(stdout)
        Foundation.exit(result.wroteAndReadBack ? 0 : 1)
    }
}
