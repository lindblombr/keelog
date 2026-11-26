// swift-tools-version: 6.0
// KeelogPersistence — SQLite wrapper, migrations, repos, document store,
// interchange (architecture §4). SQLite is the system libsqlite3 reached via
// the macOS SDK's `import SQLite3` clang module ("import SQLite3 pattern"
// per WI-001; SDK module autolinks libsqlite3 — verified on the Xcode 27
// beta toolchain), so no shim modulemap or systemLibrary target is needed.
import PackageDescription

let package = Package(
    name: "KeelogPersistence",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "KeelogPersistence", targets: ["KeelogPersistence"])
    ],
    dependencies: [
        .package(path: "../KeelogDomain"),
        // WI-004: ProviderSettingsService (deferred from WI-005) consumes the
        // SecretStore protocol for the endpoint-delete ⇒ SecretStore.delete
        // rule. Orchestrator decision, see docs/ENV-NOTES.md (2026-11-25).
        .package(path: "../KeelogKeychain")
    ],
    targets: [
        .target(name: "KeelogPersistence", dependencies: ["KeelogDomain", "KeelogKeychain"]),
        .testTarget(
            name: "KeelogPersistenceTests",
            dependencies: ["KeelogPersistence", "KeelogDomain", "KeelogKeychain"]
        ),
    ]
)
