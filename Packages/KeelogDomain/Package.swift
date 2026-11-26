// swift-tools-version: 6.0
// KeelogDomain — PURE layer: imports only Foundation (CONTEXT rule 2).
// No third-party dependencies, ever (ADR-001).
import PackageDescription

let package = Package(
    name: "KeelogDomain",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "KeelogDomain", targets: ["KeelogDomain"])
    ],
    targets: [
        .target(name: "KeelogDomain"),
        .testTarget(name: "KeelogDomainTests", dependencies: ["KeelogDomain"]),
    ]
)
