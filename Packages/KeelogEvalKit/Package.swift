// swift-tools-version: 6.0
// KeelogEvalKit — WI-015 eval harness as a STANDALONE SwiftPM package so it
// runs (`swift run … keelog-eval`) and tests (`swift test`) without the Xcode
// workspace, without xcodegen, and without importing the App target (which
// is not a package). Composition mirrors the WI-008 pipeline tests: SQLDB
// :memory: + real repos + StubProvider replay + JobQueue + ImportPipeline
// (architecture §16 headless seams). Zero third-party deps, ever (ADR-001).
import PackageDescription

let package = Package(
    name: "KeelogEvalKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "KeelogEvalKit", targets: ["KeelogEvalKit"]),
        .executable(name: "keelog-eval", targets: ["keelog-eval"]),
        .executable(name: "keelog-manual-recordings", targets: ["keelog-manual-recordings"]),
    ],
    dependencies: [
        .package(path: "../KeelogDomain"),
        .package(path: "../KeelogPersistence"),
        .package(path: "../KeelogAI"),
        .package(path: "../KeelogKeychain"),
        .package(path: "../KeelogPipelines"),
    ],
    targets: [
        .target(
            name: "KeelogEvalKit",
            dependencies: [
                "KeelogDomain", "KeelogPersistence", "KeelogAI",
                "KeelogKeychain", "KeelogPipelines",
            ]
        ),
        .executableTarget(
            name: "keelog-eval",
            dependencies: ["KeelogEvalKit"]
        ),
        .executableTarget(
            name: "keelog-manual-recordings",
            dependencies: ["KeelogEvalKit", "KeelogPipelines"]
        ),
        .testTarget(
            name: "KeelogEvalKitTests",
            dependencies: ["KeelogEvalKit"]
        ),
    ]
)
