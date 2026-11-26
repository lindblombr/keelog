// swift-tools-version: 6.0
// KeelogPipelines — orchestration: Intake, DocReading, extraction, learning,
// JobQueue (architecture §4/§11). Layering (CONTEXT rule 2): Pipelines →
// {AI, Persistence} → Domain; SQLite access happens only through repos.
import PackageDescription

let package = Package(
    name: "KeelogPipelines",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "KeelogPipelines", targets: ["KeelogPipelines"])
    ],
    dependencies: [
        .package(path: "../KeelogDomain"),
        .package(path: "../KeelogPersistence"),
        .package(path: "../KeelogAI"),
        .package(path: "../KeelogKeychain"),
    ],
    targets: [
        .target(
            name: "KeelogPipelines",
            dependencies: ["KeelogDomain", "KeelogPersistence", "KeelogAI", "KeelogKeychain"]
        ),
        .testTarget(
            name: "KeelogPipelinesTests",
            dependencies: [
                "KeelogPipelines", "KeelogDomain", "KeelogPersistence", "KeelogAI", "KeelogKeychain",
            ]
        ),
    ]
)
