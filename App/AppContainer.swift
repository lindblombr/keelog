import Foundation
import KeelogAI
import KeelogDomain
import KeelogKeychain
import KeelogPersistence
import KeelogPipelines

/// Thin composition root stub (architecture §13). WI-003+ replace the stub
/// members with Database, repos, DocumentStore, KeychainStore,
/// ProviderRegistry, JobQueue and Interchange, injected via `.environment`.
struct AppContainer: Sendable {
    static let shared = AppContainer()

    /// Placeholder wiring proof — one symbol touched per package so the
    /// app target genuinely links all five.
    let layerNames: [String] = [
        KeelogDomainInfo.layerName,
        KeelogPersistenceInfo.layerName,
        KeelogAIInfo.layerName,
        KeelogKeychainInfo.layerName,
        KeelogPipelinesInfo.layerName,
    ]

    /// System libsqlite3 version reachable through KeelogPersistence (ADR-002).
    let sqliteVersion: String = KeelogPersistenceInfo.sqliteVersion()

    private init() {}
}
