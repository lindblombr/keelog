// swift-tools-version: 6.0
// KeelogKeychain — Security-framework Keychain wrapper, protocol-backed for
// mocks (architecture §10). Secrets only; endpoint config stays in SQLite.
// No third-party dependencies (ADR-001).
import PackageDescription

let package = Package(
    name: "KeelogKeychain",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "KeelogKeychain", targets: ["KeelogKeychain"])
    ],
    targets: [
        .target(name: "KeelogKeychain"),
        .testTarget(name: "KeelogKeychainTests", dependencies: ["KeelogKeychain"]),
    ]
)
