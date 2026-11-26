import Foundation
import KeelogDomain
import KeelogKeychain
import KeelogPersistence
import os
import UniformTypeIdentifiers

/// How the file arrived (FR-2): dragged onto the window vs File ▸ menu.
/// Only affects bookkeeping today — menu commands carry explicit kind
/// intent, drops default to invoice (manual-detection heuristic deferred,
/// WI-007 card).
public enum ImportSource: String, Sendable, Equatable {
    case drop
    case menu
}

/// Engine quick-add chips on the create-new-boat sheet (FR-1):
/// port / starboard engine, genset.
public enum EngineChip: String, Sendable, CaseIterable, Equatable {
    case port
    case starboard
    case genset

    public var systemKind: SystemNode.SystemKind {
        switch self {
        case .port, .starboard: .engine
        case .genset: .genset
        }
    }

    public var defaultName: String {
        switch self {
        case .port: "Port engine"
        case .starboard: "Starboard engine"
        case .genset: "Generator"
        }
    }
}

/// Create-new-boat data from the vessel prompt sheet.
public struct NewVesselSpec: Sendable, Equatable {
    public var name: String
    public var quickAdd: [EngineChip]

    public init(name: String, quickAdd: [EngineChip] = []) {
        self.name = name
        self.quickAdd = quickAdd
    }
}

/// What the caller decided about vessel assignment.
public enum VesselAssignment: Sendable, Equatable {
    /// Attach an existing vessel (validated against `vessels`).
    case existing(UUID)
    /// Create the vessel + quick-add systems, assign, and make it current.
    case newVessel(NewVesselSpec)
}

/// Per-import policy (card: `ingest(urls:via:policy:)`).
/// `vessel == nil` defers to the settings matrix: prompt when
/// `askEveryImport` is on (default) or no current vessel resolves.
public struct ImportPolicy: Sendable, Equatable {
    public var kind: VesselDocument.DocumentKind
    public var manualKind: VesselDocument.ManualKind?
    public var vessel: VesselAssignment?

    public init(
        kind: VesselDocument.DocumentKind,
        manualKind: VesselDocument.ManualKind? = nil,
        vessel: VesselAssignment? = nil
    ) {
        self.kind = kind
        self.manualKind = manualKind
        self.vessel = vessel
    }

    /// File ▸ Import Invoice… / a plain drop.
    public static func invoice(vessel: VesselAssignment? = nil) -> ImportPolicy {
        ImportPolicy(kind: .invoice, vessel: vessel)
    }

    /// File ▸ Import Manual… (kind routed to WI-012's `manualLearn` later).
    public static func manual(
        _ manualKind: VesselDocument.ManualKind? = nil,
        vessel: VesselAssignment? = nil
    ) -> ImportPolicy {
        ImportPolicy(kind: .manual, manualKind: manualKind, vessel: vessel)
    }
}

/// Per-file verdict. "Dropping a supported file always yields either an
/// import or a specific, friendly refusal; nothing silently vanishes"
/// (FR-2 AC) — one outcome per input URL, always.
public enum ImportOutcome: Sendable, Equatable {
    /// Stored + `documents` row written. `needsVessel: true` = the vessel
    /// policy matrix demands a prompt (row stays `pending`, vessel nil, no
    /// job enqueued); `jobId` set for invoices that went straight out.
    case imported(documentId: UUID, jobId: UUID?, needsVessel: Bool)
    /// Same SHA-256 already imported (FR-2). Carries everything the
    /// "Already imported (in *Vessel*, *date*)" message needs.
    case duplicateOf(documentId: UUID, filename: String, vesselName: String?, importedAt: Date)
    /// Not one of the FR-2 types (or not a regular file). `reason` is the
    /// offending extension or `"folder"`/`"missing"` — App copy formats it.
    case unsupported(reason: String)
    /// Store/DB failure after the checks passed. Message is plain-language
    /// and secret-free; nothing was half-committed.
    case failed(message: String)
}

/// Job payload JSON for `invoiceExtract` (WI-008 consumes `documentId`;
/// JobRepo's idempotency matcher reads the same key).
public struct InvoiceExtractPayload: Codable, Sendable, Equatable {
    public let documentId: String

    public init(documentId: UUID) {
        self.documentId = documentId.uuidString
    }

    public func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

/// Caller errors (bad assignment input) — file-level problems come back as
/// ``ImportOutcome`` values instead, never thrown across `ingest`.
public enum IntakeError: Error, Equatable, Sendable {
    case unknownVessel(String)
    case unknownDocument(String)
}

/// The front door (architecture §4/§6, FR-1/FR-2):
/// type-check → SHA-256 dedupe → DocumentStore copy → `documents` row
/// `pending` → vessel policy matrix → route.
///
/// **Headless-callable** (architecture §16): the eval CLI (WI-015) and the
/// app UI drive the exact same ``ingest(urls:via:policy:)`` entry point.
/// Returns one ``ImportOutcome`` per URL, in order; it never throws for
/// file-level problems (bad type, duplicate, IO), only for invalid caller
/// input on ``assignVessel(_:to:)``.
public actor ImportPipeline {
    private let store: DocumentStore
    private let documents: DocumentRepo
    private let vessels: VesselRepo
    private let systems: SystemRepo
    private let settings: SettingsRepo
    private let queue: JobQueue
    private let nowProvider: @Sendable () -> Date
    private static let log = Logger(subsystem: "com.keelog.app", category: "intake")

    public init(
        store: DocumentStore,
        documents: DocumentRepo,
        vessels: VesselRepo,
        systems: SystemRepo,
        settings: SettingsRepo,
        queue: JobQueue,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.store = store
        self.documents = documents
        self.vessels = vessels
        self.systems = systems
        self.settings = settings
        self.queue = queue
        self.nowProvider = nowProvider
    }

    // MARK: - Ingest

    /// Headless intake entry (card-exact: `ingest(urls:, via:, policy:)`).
    /// Files are processed sequentially — the store and DB are actors
    /// anyway; the caller (UI) never waits on this hop (FR-11: import
    /// never blocks the UI).
    public func ingest(urls: [URL], via source: ImportSource, policy: ImportPolicy) async -> [ImportOutcome] {
        var outcomes: [ImportOutcome] = []
        outcomes.reserveCapacity(urls.count)
        for url in urls {
            outcomes.append(await ingestOne(url, via: source, policy: policy))
        }
        Self.log.info(
            "ingest \(urls.count, privacy: .public) file(s) via \(source.rawValue, privacy: .public) kind \(policy.kind.rawValue, privacy: .public)"
        )
        return outcomes
    }

    private func ingestOne(_ url: URL, via source: ImportSource, policy: ImportPolicy) async -> ImportOutcome {
        // Finder drags / powerbox grants (harmless false for plain paths).
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        // 1. Type gate (FR-2 UTType set), checked on the extension exactly
        //    like DocumentStore's MIME mapping — content sniffing is a
        //    DocReading (WI-008) concern, filenames stay metadata (L8).
        if let reason = rejectionReason(for: url) {
            return .unsupported(reason: reason)
        }

        // 2. Copy into the content-addressed store (SHA-256).
        let stored: StoredDoc
        do {
            stored = try await store.ingest(fileURL: url)
        } catch let failure as KeelogPersistence.KeelogError {
            if case let .unsupportedFormat(what) = failure { return .unsupported(reason: what) }
            return .failed(message: failure.description)
        } catch {
            Self.log.error(
                "store copy failed: \(Self.redact(JobQueue.describe(error)), privacy: .public)"
            )
            return .failed(message: KeelogPersistence.KeelogError.storage(detail: "could not store file").description)
        }

        do {
            // 3. Duplicate content? Refuse naming where it already lives
            //    (FR-2: "Already imported (in Vessel, date)").
            if let existing = try await documents.findBySha(stored.sha256) {
                await store.release(sha256: stored.sha256)
                return await duplicateOutcome(for: existing)
            }

            // 4. Vessel policy matrix (settings `askEveryImport` +
            //    `currentVesselId`) unless the caller decided explicitly.
            let vesselID = try await resolveVessel(policy.vessel)

            // 5. `documents` row `pending`.
            let document = VesselDocument(
                vesselId: vesselID,
                kind: policy.kind,
                manualKind: policy.kind == .manual ? policy.manualKind : nil,
                filename: url.lastPathComponent,
                mime: stored.mime,
                sha256: stored.sha256,
                storedPath: stored.storedPath,
                importedAt: nowProvider(),
                status: .pending
            )
            do {
                try await documents.insert(document)
            } catch let failure as KeelogPersistence.KeelogError {
                // Lost the unique-sha race with a concurrent import.
                if case .duplicate = failure {
                    await store.release(sha256: stored.sha256)
                    if let existing = try await documents.findBySha(stored.sha256) {
                        return await duplicateOutcome(for: existing)
                    }
                }
                throw failure
            }

            // 6. Route by kind. Invoices → `invoiceExtract` job (the
            //    §6 sequence's `Intake->>JQ` hop). Manuals stay `pending`
            //    until WI-012 wires `manualLearn`. Without a vessel the
            //    prompt comes first (Flow A step 2) — no job yet;
            //    `assignVessel` enqueues after the answer lands.
            var jobID: UUID?
            if policy.kind == .invoice, let vesselID {
                let job = try await queue.enqueue(
                    kind: .invoiceExtract,
                    payload: InvoiceExtractPayload(documentId: document.id).encoded(),
                    vesselId: vesselID,
                    documentId: document.id
                )
                jobID = job.id
                _ = try await documents.setStatus(id: document.id, status: .queued)
            }
            return .imported(
                documentId: document.id,
                jobId: jobID,
                needsVessel: vesselID == nil
            )
        } catch {
            // Balance the store retain on any failure after the copy.
            await store.release(sha256: stored.sha256)
            let text = JobQueue.describe(error)
            let shaPrefix = String(stored.sha256.prefix(12))
            let redacted = Self.redact(text)
            Self.log.error(
                "intake failed for stored sha \(shaPrefix, privacy: .public): \(redacted, privacy: .public)"
            )
            return .failed(message: text)
        }
    }

    private func duplicateOutcome(for existing: VesselDocument) async -> ImportOutcome {
        var vesselName: String?
        if let vesselID = existing.vesselId {
            vesselName = try? await vessels.fetch(id: vesselID)?.name
        }
        return .duplicateOf(
            documentId: existing.id,
            filename: existing.filename,
            vesselName: vesselName,
            importedAt: existing.importedAt
        )
    }

    // MARK: - Vessel prompt follow-up

    /// The vessel-prompt sheet's action (FR-1): attach existing or create
    /// new (name + engine quick-add chips), then route any still-pending
    /// invoice documents to `invoiceExtract`. The assigned vessel becomes
    /// `currentVesselId` (last-used semantics). Returns the vessel id.
    ///
    /// FR-1 AC guard: the final `documents.vessel_id` is exactly the
    /// resolved vessel — asserted by tests.
    @discardableResult
    public func assignVessel(_ assignment: VesselAssignment, to documentIDs: [UUID]) async throws -> UUID {
        // An explicit assignment always resolves (nil is prompt-only).
        guard let vesselID = try await resolveVessel(assignment) else {
            throw IntakeError.unknownVessel("(unresolved assignment)")
        }
        for documentID in documentIDs {
            guard let document = try await documents.fetch(id: documentID) else {
                throw IntakeError.unknownDocument(documentID.uuidString)
            }
            _ = try await documents.setVessel(id: documentID, vesselID: vesselID)
            if document.kind == .invoice, document.status == .pending {
                let job = try await queue.enqueue(
                    kind: .invoiceExtract,
                    payload: InvoiceExtractPayload(documentId: documentID).encoded(),
                    vesselId: vesselID,
                    documentId: documentID
                )
                _ = try await documents.setStatus(id: documentID, status: .queued)
                _ = job
            }
        }
        return vesselID
    }

    // MARK: - Policy matrix

    /// nil = prompt needed. Matrix (SettingsRepo is the truth):
    /// - explicit caller assignment → that vessel (validated)
    /// - `askEveryImport` true (default) → prompt even with a current boat
    /// - no current vessel (unset or pointing at a deleted boat) → prompt
    /// - otherwise → current vessel, no prompt.
    private func resolveVessel(_ explicit: VesselAssignment?) async throws -> UUID? {
        switch explicit {
        case .some(.existing(let id)):
            guard try await vessels.fetch(id: id) != nil else {
                throw IntakeError.unknownVessel(id.uuidString)
            }
            try await settings.setCurrentVesselId(id)
            return id
        case .some(.newVessel(let spec)):
            return try await createVessel(spec)
        case nil:
            if try await settings.askEveryImport() { return nil }
            guard let current = try await settings.currentVesselId() else { return nil }
            // A stale id pointing at a deleted vessel must not strand rows.
            return try await vessels.fetch(id: current) != nil ? current : nil
        }
    }

    private func createVessel(_ spec: NewVesselSpec) async throws -> UUID {
        let trimmedName = spec.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw IntakeError.unknownVessel("(empty name)") }
        let vessel = Vessel(name: trimmedName)
        try await vessels.insert(vessel)
        var sort = 0
        var seen = Set<EngineChip>()
        for chip in spec.quickAdd where seen.insert(chip).inserted {
            try await systems.insert(
                SystemNode(vesselId: vessel.id, kind: chip.systemKind, name: chip.defaultName, sort: sort)
            )
            sort += 1
        }
        try await settings.setCurrentVesselId(vessel.id)
        Self.log.info("vessel created id \(vessel.id.uuidString, privacy: .public) with \(sort, privacy: .public) quick-add system(s)")
        return vessel.id
    }

    /// nil = accepted; otherwise the FR-2 rejection reason token.
    private func rejectionReason(for url: URL) -> String? {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return "missing"
        }
        if isDirectory.boolValue { return "folder" }

        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return "missing" }
        guard let type = UTType(filenameExtension: ext),
              DocumentStore.supportedTypes.contains(type)
        else { return ext }
        return nil
    }

    static func redact(_ message: String) -> String {
        SecretRedaction.shared.redact(message)
    }
}
