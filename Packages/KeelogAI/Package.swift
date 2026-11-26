// swift-tools-version: 6.0
// KeelogAI — ProviderClient transports + structured output (architecture §10,
// §12). WI-006 lands OpenAI/Anthropic adapters, StubProvider, schemas.
// Layering (CONTEXT rule 2): AI → Domain only; URLSession/Foundation/Security,
// no third-party packages (ADR-001). KeelogKeychain is a path dependency
// solely for SecretRedaction (WI-006 orchestrator ruling): wire clients take
// secrets via initializer and register them for redaction — they never reach
// into the Keychain themselves.
import PackageDescription

let package = Package(
    name: "KeelogAI",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "KeelogAI", targets: ["KeelogAI"])
    ],
    dependencies: [
        .package(path: "../KeelogDomain"),
        .package(path: "../KeelogKeychain")
    ],
    targets: [
        .target(name: "KeelogAI", dependencies: ["KeelogDomain", "KeelogKeychain"]),
        .testTarget(name: "KeelogAITests", dependencies: ["KeelogAI", "KeelogDomain", "KeelogKeychain"]),
    ]
)
