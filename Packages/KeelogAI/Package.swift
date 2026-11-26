// swift-tools-version: 6.0
// KeelogAI — ProviderClient transports + structured output (architecture §10,
// §12). WI-006 lands OpenAI/Anthropic adapters, StubProvider, schemas.
// Layering (CONTEXT rule 2): AI → Domain only; URLSession/Foundation/Security,
// no third-party packages (ADR-001).
import PackageDescription

let package = Package(
    name: "KeelogAI",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "KeelogAI", targets: ["KeelogAI"])
    ],
    dependencies: [
        .package(path: "../KeelogDomain")
    ],
    targets: [
        .target(name: "KeelogAI", dependencies: ["KeelogDomain"]),
        .testTarget(name: "KeelogAITests", dependencies: ["KeelogAI", "KeelogDomain"]),
    ]
)
