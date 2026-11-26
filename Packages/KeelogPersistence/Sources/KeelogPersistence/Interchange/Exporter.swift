import Foundation
import KeelogDomain

/// Exporter — reads live data through the repositories (never raw SQL),
/// builds docs/05-spec DTOs, and writes canonical bytes (§1): UTF-8,
/// 2-space indent, LF, trailing newline, spec key order, id-sorted arrays
/// (`systems` by `sort`, `hourEntries` by `recordedOn` then id), 2-decimal
/// costs and 1-decimal hours without trailing zeros.
///
/// Determinism: `now` is injected, so two exports of an unchanged database
/// produce byte-identical output (the card's sha256-equality rule).
///
/// Secret exclusion is structural: provider/endpoint config and settings
/// tables are simply never read here (§1 "Secrets are never part of this
/// format"); key material lives in the Keychain and is unreachable anyway.
public struct Exporter: Sendable {
    public enum Scope: Sendable, Equatable {
        case allVessels
        case vessel(UUID)
    }

    /// docs/05 §5: warn (do not fail) when embedded bytes exceed 200 MB.
    public static let embeddingWarningBytes = 200 * 1024 * 1024

    public let db: SQLDB
    public let store: DocumentStore

    public init(db: SQLDB, store: DocumentStore) {
        self.db = db
        self.store = store
    }

    public struct Result: Sendable {
        /// Canonical bytes, ready to write to the user's chosen URL.
        public var data: Data
        /// Total base64-decoded document bytes embedded in this export.
        public var embeddedDocumentBytes: Int
        /// True when `embeddedDocumentBytes` exceeds ``embeddingWarningBytes``.
        public var exceedsEmbeddingWarning: Bool
        /// Plain-language warning for the UI (nil = nothing to warn about).
        public var warning: String?
        /// Documents with no vessel assigned (the §3 vessel-nesting cannot
        /// carry them); reported so the user knows they were left behind.
        public var unassignedDocumentsSkipped: Int
        /// Documents whose stored `raw_extraction` is not a JSON object
        /// (e.g. raw failed-model text, docs/02 §12c) — exported as
        /// `extraction: null`; the row data itself is not lost, only its
        /// representation in the file.
        public var extractionsExportedAsNull: Int
        /// Embedded-mode documents whose stored file was missing on disk —
        /// exported with `data: null` (docs/05 §6 metadata-only degradation).
        public var missingDocumentFiles: Int
    }

    /// Suggested save-panel name (docs/05 §5):
    /// `keelog-export-<vessel|-all>-<YYYY-MM-DD>.json`.
    public static func suggestedFileName(scope: Scope, vesselName: String?, now: Date = Date()) -> String {
        let tag: String
        switch scope {
        case .allVessels:
            tag = "all"
        case .vessel:
            let name = (vesselName ?? "vessel").trimmingCharacters(in: .whitespaces)
            tag = name.isEmpty ? "vessel" : name.replacingOccurrences(of: " ", with: "-")
        }
        return "keelog-export-" + tag + "-" + KeelogDate.formatDay(now) + ".json"
    }

    public func export(
        scope: Scope = .allVessels,
        embedDocuments: Bool = true,
        now: @escaping @Sendable () -> Date = Date.init
    ) async throws -> Result {
        let vessels: [Vessel]
        switch scope {
        case .allVessels:
            vessels = try await VesselRepo(db: db).list(includeArchived: true)
        case let .vessel(id):
            guard let one = try await VesselRepo(db: db).fetch(id: id) else {
                throw KeelogError.storage(detail: "export: no vessel with id \(id.uuidString.lowercased())")
            }
            vessels = [one]
        }

        var result = Result(
            data: Data(),
            embeddedDocumentBytes: 0,
            exceedsEmbeddingWarning: false,
            warning: nil,
            unassignedDocumentsSkipped: 0,
            extractionsExportedAsNull: 0,
            missingDocumentFiles: 0
        )
        if case .allVessels = scope {
            result.unassignedDocumentsSkipped = try await DocumentRepo(db: db).listUnassigned().count
        }

        var vesselNodes: [CanonicalNode] = []
        for vessel in vessels.sorted(by: { interchangeID($0.id) < interchangeID($1.id) }) {
            vesselNodes.append(try await vesselNode(vessel, embedDocuments: embedDocuments, result: &result))
        }

        var root = CanonicalObjectBuilder()
        root.putString("format", InterchangeFormat.formatID)
        root.putInt("schemaVersion", InterchangeFormat.schemaVersion)
        root.putString("minAppVersion", InterchangeFormat.minAppVersion)
        root.putString("exportedAt", KeelogDate.formatDateTime(now()))
        root.put("includes", .array([.string("vessels")]))
        root.putArray("vessels", vesselNodes)

        result.data = CanonicalJSON.data(root.node)
        if result.embeddedDocumentBytes > Self.embeddingWarningBytes {
            result.exceedsEmbeddingWarning = true
            let megabytes = Double(result.embeddedDocumentBytes) / (1024 * 1024)
            result.warning = "Embedded documents total "
                + String(format: "%.1f", megabytes)
                + " MB — above the 200 MB limit recommended for one file. The export still contains everything."
        }
        return result
    }

    // MARK: - Per-vessel assembly (repos only)

    private func vesselNode(
        _ vessel: Vessel,
        embedDocuments: Bool,
        result: inout Result
    ) async throws -> CanonicalNode {
        let vesselID = vessel.id

        // §1 sort: arrays by id, except systems by sort (id tiebreak).
        let systems = try await SystemRepo(db: db)
            .list(vesselID: vesselID)
            .sorted { (a, b) in
                a.sort != b.sort ? a.sort < b.sort : interchangeID(a.id) < interchangeID(b.id)
            }

        let documents = try await DocumentRepo(db: db)
            .list(vesselID: vesselID)
            .sorted { interchangeID($0.id) < interchangeID($1.id) }
        var documentDTOs: [DocumentDTO] = []
        documentDTOs.reserveCapacity(documents.count)
        for document in documents {
            documentDTOs.append(try await documentDTO(
                document, embedDocuments: embedDocuments, result: &result
            ))
        }

        let workItems = try await WorkItemRepo(db: db)
            .list(WorkItemQuery(vesselId: vesselID, includeNonMaintenance: true))
            .sorted { interchangeID($0.id) < interchangeID($1.id) }

        // §1 sort: hourEntries by recordedOn, then id.
        var hourEntries: [HourEntry] = []
        for system in systems {
            hourEntries.append(contentsOf: try await HourRepo(db: db)
                .timeline(vesselID: vesselID, systemID: system.id))
        }
        hourEntries.sort {
            let a = KeelogDate.formatDay($0.recordedOn)
            let b = KeelogDate.formatDay($1.recordedOn)
            return a != b ? a < b : interchangeID($0.id) < interchangeID($1.id)
        }

        let maintenanceItems = try await MaintenanceRepo(db: db)
            .list(vesselID: vesselID, state: nil, enabledOnly: false)
            .sorted { interchangeID($0.id) < interchangeID($1.id) }

        let parts = try await PartsRepo(db: db)
            .list(vesselID: vesselID)
            .sorted { interchangeID($0.id) < interchangeID($1.id) }

        // Matches have no vessel column (§5); they surface through the
        // vessel's maintenance items (pair partners normally live together).
        var seenMatches = Set<UUID>()
        var matches: [WorkMatch] = []
        for item in maintenanceItems {
            for match in try await MatchRepo(db: db).list(maintenanceItemID: item.id)
            where seenMatches.insert(match.id).inserted {
                matches.append(match)
            }
        }
        matches.sort { interchangeID($0.id) < interchangeID($1.id) }

        return VesselDTO.from(
            vessel,
            systems: systems,
            documents: documentDTOs,
            workItems: workItems,
            hourEntries: hourEntries,
            maintenanceItems: maintenanceItems,
            parts: parts,
            matches: matches
        ).canonicalNode()
    }

    private func documentDTO(
        _ document: VesselDocument,
        embedDocuments: Bool,
        result: inout Result
    ) async throws -> DocumentDTO {
        let invoice = try await InvoiceRepo(db: db).fetch(documentId: document.id)

        var extraction: JSONValue?
        if let text = document.rawExtraction {
            switch JSONValue.parse(text) {
            case let .object(entries)?: extraction = .object(entries)
            default:
                // Non-JSON or non-object blob (raw failed-model text, §12c):
                // the spec shape is object|null — export null and count it.
                if !text.isEmpty { result.extractionsExportedAsNull += 1 }
                extraction = nil
            }
        }

        var embedded: Data?
        if embedDocuments {
            if let url = try await store.fileURL(forSHA256: document.sha256),
               FileManager.default.fileExists(atPath: url.path) {
                do {
                    let bytes = try Data(contentsOf: url)
                    embedded = bytes
                    result.embeddedDocumentBytes += bytes.count
                } catch {
                    result.missingDocumentFiles += 1
                }
            } else {
                result.missingDocumentFiles += 1
            }
        }

        return DocumentDTO.from(
            document,
            invoice: invoice,
            extraction: extraction,
            data: embedded,
            dataOmittedFlag: !embedDocuments
        )
    }
}
