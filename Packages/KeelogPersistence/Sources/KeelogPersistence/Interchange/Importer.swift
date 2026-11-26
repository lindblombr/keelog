import Foundation
import CryptoKit
import KeelogDomain

// MARK: - Public report types

/// Import strategy (docs/05 §6).
public enum ImportMode: String, Sendable, CaseIterable {
    /// Same uuid ⇒ existing wins & the item is reported as skipped, except
    /// `documents` which additionally dedupe on `sha256`; new ids insert.
    case merge
    /// Wipe every vessel whose id appears in the file (cascading their
    /// rows), then insert; documents whose sha256 matches keep stored files.
    case replace
}

/// Entity families the report counts (docs/05 §6 "per entity").
public enum ImportEntity: String, CaseIterable, Sendable, Comparable {
    case vessels
    case systems
    case documents
    case invoices
    case workItems
    case hourEntries
    case maintenanceItems
    case partsIndex
    case matches

    public static func < (lhs: ImportEntity, rhs: ImportEntity) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }

    var targetLabel: String {
        switch self {
        case .vessels: "vessel"
        case .systems: "system"
        case .documents: "document"
        case .invoices: "invoice"
        case .workItems: "work item"
        case .hourEntries: "hour entry"
        case .maintenanceItems: "maintenance item"
        case .partsIndex: "part index entry"
        case .matches: "match"
        }
    }

    /// Plain plural for owner-facing copy (WI-014 import sheet). "boat"
    /// leads because that's the word the owner uses.
    public var userPlural: String {
        switch self {
        case .vessels: "boats"
        case .systems: "systems"
        case .documents: "documents"
        case .invoices: "invoices"
        case .workItems: "work items"
        case .hourEntries: "hour entries"
        case .maintenanceItems: "maintenance items"
        case .partsIndex: "parts entries"
        case .matches: "matches"
        }
    }
}

/// One plain-language problem line, always carrying the offending id and —
/// when a field is at fault — the JSON field name (card AC 2).
public struct ImportIssue: Sendable, Equatable, Hashable, CustomStringConvertible {
    public var entity: ImportEntity
    public var id: String
    public var field: String?
    public var reason: String

    public init(entity: ImportEntity, id: String, field: String? = nil, reason: String) {
        self.entity = entity
        self.id = id
        self.field = field
        self.reason = reason
    }

    public var description: String {
        entity.rawValue + " " + id + ": " + reason
    }
}

/// Dry-run and commit results: per-entity insert/skip/reject counts plus
/// plain-language skip notes and reject issues (docs/05 §6 result report).
public struct ImportReport: Sendable, CustomStringConvertible {
    public var inserted: [ImportEntity: Int] = [:]
    public var skipped: [ImportEntity: Int] = [:]
    public var rejected: [ImportEntity: Int] = [:]
    /// Rejected items with reasons. Non-empty ⇒ `commit` refuses.
    public var issues: [ImportIssue] = []
    /// Skips and conflicts, listed with reasons ("conflicts listed" §6).
    public var notes: [ImportIssue] = []
    /// Vessel ids whose library rows `replace` wipes/recreates.
    public var replacedVessels: [String] = []
    /// Post-commit document-store write failures (DB rows are already in;
    /// those documents surface metadata-only).
    public var fileErrors: [String] = []

    public var canCommit: Bool { issues.isEmpty }

    public var summary: String {
        var parts: [String] = []
        for entity in ImportEntity.allCases {
            let i = inserted[entity] ?? 0
            let s = skipped[entity] ?? 0
            let r = rejected[entity] ?? 0
            if i + s + r > 0 {
                parts.append("\(entity.rawValue): \(i) to insert, \(s) skipped, \(r) rejected")
            }
        }
        return parts.isEmpty ? "nothing to import" : parts.joined(separator: "; ")
    }

    public var description: String {
        var out = summary
        for note in notes { out += "\n  skipped — " + note.description }
        for issue in issues { out += "\n  rejected — " + issue.description }
        for fileError in fileErrors { out += "\n  file error — " + fileError }
        return out
    }
}

/// Whole-file refusal: wrong format id, newer schemaVersion, unreadable
/// JSON, or a commit attempt over a plan with rejects. Never a partial
/// write — refusal means nothing changed.
public struct ImportRefusal: Error, Sendable, CustomStringConvertible {
    public let message: String
    /// Per-item detail when the refusal comes from validation (nil for
    /// envelope-level refusals).
    public let report: ImportReport?

    init(message: String, report: ImportReport? = nil) {
        self.message = message
        self.report = report
    }

    public var description: String { message }
}

/// A planned import. Produced by ``Importer/plan(data:mode:)`` (the
/// report-first dry run), handed to ``Importer/commit(_:)`` unchanged.
public struct ImportPlan: Sendable {
    public let mode: ImportMode
    /// Dry-run counts + reasons. Nothing has been written yet.
    public let report: ImportReport
    let prepared: PreparedImport

    public var canCommit: Bool { report.canCommit }
}

// MARK: - Prepared model (internal)

enum ImportDecision: Sendable, Equatable {
    case insert
    case skip(String)
    case reject(String)
}

func isReject(_ decision: ImportDecision) -> Bool {
    if case .reject = decision { return true }
    return false
}

struct PreparedRecord<T: Sendable>: Sendable {
    var id: UUID
    /// Vessel whose rows own this record (wipe scope in `replace`).
    var ownerVessel: UUID?
    var value: T
    var refs: [(label: String, entity: ImportEntity, id: UUID)] = []
    var decision: ImportDecision = .insert
}

struct PreparedDocument: Sendable {
    var id: UUID
    var ownerVessel: UUID?
    var document: VesselDocument
    var invoice: InvoiceHeader?
    var fileBytes: Data?
    var refs: [(label: String, entity: ImportEntity, id: UUID)] = []
    var decision: ImportDecision = .insert
}

struct PreparedImport: Sendable {
    var replacedVesselIDs: [UUID] = []
    var taskCodes: [String] = []
    var vessels: [PreparedRecord<Vessel>] = []
    var systems: [PreparedRecord<SystemNode>] = []
    var documents: [PreparedDocument] = []
    var workItems: [PreparedRecord<WorkItem>] = []
    var hourEntries: [PreparedRecord<HourEntry>] = []
    var maintenanceItems: [PreparedRecord<MaintenanceItem>] = []
    var partsIndex: [PreparedRecord<PartRef>] = []
    var matches: [PreparedRecord<WorkMatch>] = []
}

/// Test seam (internal): injected mid-commit failure so the transaction
/// rollback is exercised (card AC 3). Never settable outside the package.
struct ImportDebugFault: Error, Equatable {
    let afterWrites: Int
}

// MARK: - Importer

/// Importer — docs/05 §6 semantics behind a **report-first** API:
///
/// 1. `plan(data:mode:)` parses + validates without writing anything and
///    returns per-entity insert/skip/reject counts with reasons (dry run).
/// 2. `commit(_:)` performs the plan inside one transaction: all-or-nothing
///    (any thrown error — including the internal fault-injection seam —
///    rolls back every row). Stored document files are written only after
///    the DB commit succeeded, so a rolled-back import never leaves files.
///
/// Refusal rules (§1/§2): foreign `format` id, `schemaVersion > 1`, or
/// unreadable JSON refuse the whole file up front; unknown enum values,
/// dangling references, sha mismatches and §4.d invariant breaks reject the
/// offending item with a plain-language report and block commit until fixed.
public struct Importer: Sendable {
    public let db: SQLDB
    public let store: DocumentStore

    /// Test seam: after this many entity writes the commit throws and the
    /// whole transaction rolls back. Package-internal on purpose.
    var debugFailAfterEntityWrites: Int?

    public init(db: SQLDB, store: DocumentStore) {
        self.db = db
        self.store = store
    }

    public static var currentSchemaVersion: Int { InterchangeFormat.schemaVersion }

    private static let duplicateReason = "appears more than once in this file; only one copy can be imported"

    // MARK: Plan (dry run)

    public func plan(data: Data, mode: ImportMode = .merge) async throws -> ImportPlan {
        let envelope: InterchangeEnvelopeDTO
        do {
            envelope = try JSONDecoder().decode(InterchangeEnvelopeDTO.self, from: data)
        } catch {
            throw ImportRefusal(message: "This file is not readable as a Keelog export: " + Self.decodeHint(error))
        }

        // Envelope refusals (§1: reject foreign files early).
        guard let format = envelope.format else {
            throw ImportRefusal(message: "The file has no \"format\" field, so it is not a Keelog export.")
        }
        guard format == InterchangeFormat.formatID else {
            throw ImportRefusal(message: "This file's format is \"\(format)\"; only \"\(InterchangeFormat.formatID)\" files can be imported.")
        }
        guard let version = envelope.schemaVersion else {
            throw ImportRefusal(message: "The file has no \"schemaVersion\" field, so its version cannot be checked.")
        }
        guard version >= 1 else {
            throw ImportRefusal(message: "The file declares schemaVersion \(version), which is not a usable format version.")
        }
        guard version <= Self.currentSchemaVersion else {
            throw ImportRefusal(message: "This export was written by a newer version of Keelog (format version \(version); this build understands version \(Self.currentSchemaVersion)). Update Keelog before importing it.")
        }
        guard let exportedAt = envelope.exportedAt, KeelogDate.parseDateTime(exportedAt) != nil else {
            throw ImportRefusal(message: "The file has no readable \"exportedAt\" timestamp (expected a UTC date like 2026-11-23T18:04:22Z).")
        }

        var prepared = PreparedImport()
        var report = ImportReport()
        phaseA(envelope, prepared: &prepared, report: &report)
        try await phaseB(mode: mode, prepared: &prepared, report: &report)
        return ImportPlan(mode: mode, report: report, prepared: prepared)
    }

    // MARK: Commit

    public func commit(_ plan: ImportPlan) async throws -> ImportReport {
        guard plan.canCommit else {
            let count = plan.report.issues.count
            throw ImportRefusal(
                message: "Import refused: \(count) item\(count == 1 ? "" : "s") in the file cannot be imported, so nothing was changed. See the report for the offending ids.",
                report: plan.report
            )
        }
        let executor = ImportCommitExecutor(
            db: db, store: store, faultAfterWrites: debugFailAfterEntityWrites
        )
        return try await executor.run(plan.prepared, baseReport: plan.report)
    }

    // MARK: - Phase A: structural validation (pure — no DB, no writes)

    private func phaseA(
        _ envelope: InterchangeEnvelopeDTO,
        prepared p: inout PreparedImport,
        report: inout ImportReport
    ) {
        var seen: [ImportEntity: Set<UUID>] = [:]

        func claim(_ entity: ImportEntity, _ id: UUID, idText: String) -> Bool {
            if seen[entity, default: []].insert(id).inserted { return true }
            Self.countReject(&report, entity, [ImportIssue(entity: entity, id: idText, reason: Self.duplicateReason)])
            return false
        }

        for vesselDTO in envelope.vessels ?? [] {
            var issues: [ImportIssue] = []
            guard let vessel = Self.buildVessel(vesselDTO, issues: &issues) else {
                Self.countReject(&report, .vessels, issues)
                continue
            }
            guard claim(.vessels, vessel.id, idText: interchangeID(vessel.id)) else { continue }
            p.vessels.append(PreparedRecord(id: vessel.id, ownerVessel: vessel.id, value: vessel))
            let owner = vessel.id

            // ---- systems ----
            for dto in vesselDTO.systems ?? [] {
                issues = []
                guard let node = Self.buildSystem(dto, vessel: owner, issues: &issues) else {
                    Self.countReject(&report, .systems, issues)
                    continue
                }
                guard claim(.systems, node.id, idText: interchangeID(node.id)) else { continue }
                p.systems.append(PreparedRecord(id: node.id, ownerVessel: owner, value: node))
            }

            // ---- documents (+ nested invoice / extraction / data) ----
            for dto in vesselDTO.documents ?? [] {
                issues = []
                guard var record = Self.buildDocument(dto, vessel: owner, issues: &issues) else {
                    Self.countReject(&report, .documents, issues)
                    continue
                }
                guard claim(.documents, record.id, idText: interchangeID(record.id)) else { continue }
                record.refs = dto.provenanceDocumentRefs().map { ("provenance.documentId", ImportEntity.documents, $0) }
                p.documents.append(record)
            }

            // ---- workItems ----
            for dto in vesselDTO.workItems ?? [] {
                issues = []
                guard let item = Self.buildWorkItem(dto, vessel: owner, issues: &issues) else {
                    Self.countReject(&report, .workItems, issues)
                    continue
                }
                guard claim(.workItems, item.id, idText: interchangeID(item.id)) else { continue }
                var refs: [(String, ImportEntity, UUID)] = []
                if let systemID = item.systemId { refs.append(("systemId", .systems, systemID)) }
                if let documentID = item.documentId { refs.append(("documentId", .documents, documentID)) }
                if let provenanceID = item.provenance?.documentId { refs.append(("provenance.documentId", .documents, provenanceID)) }
                p.workItems.append(PreparedRecord(id: item.id, ownerVessel: owner, value: item, refs: refs))
            }

            // ---- hourEntries ----
            for dto in vesselDTO.hourEntries ?? [] {
                issues = []
                guard let built = Self.buildHourEntry(dto, vessel: owner, issues: &issues) else {
                    Self.countReject(&report, .hourEntries, issues)
                    continue
                }
                var entry = built
                // §4.c addendum: resolve sourceDocumentId leniently (null +
                // soft note when unusable, never a rejection). Existence is
                // checked after the reference sweep below.
                if let text = dto.sourceDocumentId {
                    if let docUUID = Self.parseUUID(text) {
                        entry.documentId = docUUID
                    } else {
                        entry.documentId = nil
                        report.notes.append(ImportIssue(
                            entity: .hourEntries, id: interchangeID(entry.id),
                            field: "sourceDocumentId",
                            reason: "sourceDocumentId “\(text)” is not a valid reference — "
                                + "the reading was kept without the document link"
                        ))
                    }
                }
                guard claim(.hourEntries, entry.id, idText: interchangeID(entry.id)) else { continue }
                p.hourEntries.append(PreparedRecord(
                    id: entry.id, ownerVessel: owner, value: entry,
                    refs: [("systemId", .systems, entry.systemId)]
                ))
            }

            // ---- maintenanceItems ----
            for dto in vesselDTO.maintenanceItems ?? [] {
                issues = []
                guard let item = Self.buildMaintenanceItem(dto, vessel: owner, issues: &issues) else {
                    Self.countReject(&report, .maintenanceItems, issues)
                    continue
                }
                guard claim(.maintenanceItems, item.id, idText: interchangeID(item.id)) else { continue }
                var refs: [(String, ImportEntity, UUID)] = []
                if let systemID = item.systemId { refs.append(("systemId", .systems, systemID)) }
                if let provenanceID = item.provenance?.documentId { refs.append(("provenance.documentId", .documents, provenanceID)) }
                p.maintenanceItems.append(PreparedRecord(id: item.id, ownerVessel: owner, value: item, refs: refs))
            }

            // ---- partsIndex ----
            for dto in vesselDTO.partsIndex ?? [] {
                issues = []
                guard let part = Self.buildPart(dto, vessel: owner, issues: &issues) else {
                    Self.countReject(&report, .partsIndex, issues)
                    continue
                }
                guard claim(.partsIndex, part.id, idText: interchangeID(part.id)) else { continue }
                var refs: [(String, ImportEntity, UUID)] = []
                if let documentID = part.documentId { refs.append(("documentId", .documents, documentID)) }
                if let systemID = part.systemId { refs.append(("systemId", .systems, systemID)) }
                if let provenanceID = part.provenance?.documentId { refs.append(("provenance.documentId", .documents, provenanceID)) }
                p.partsIndex.append(PreparedRecord(id: part.id, ownerVessel: owner, value: part, refs: refs))
            }

            // ---- matches ----
            for dto in vesselDTO.matches ?? [] {
                issues = []
                guard let match = Self.buildMatch(dto, issues: &issues) else {
                    Self.countReject(&report, .matches, issues)
                    continue
                }
                guard claim(.matches, match.id, idText: interchangeID(match.id)) else { continue }
                p.matches.append(PreparedRecord(
                    id: match.id, ownerVessel: owner, value: match,
                    refs: [
                        ("maintenanceItemId", .maintenanceItems, match.maintenanceItemId),
                        ("workItemId", .workItems, match.workItemId),
                    ]
                ))
            }
        }

        // Unknown task codes import as custom codes (§6: "never dropped").
        var codes = Set<String>()
        for item in p.workItems { if let code = item.value.taskCode { codes.insert(code) } }
        for item in p.maintenanceItems { if let code = item.value.taskCode { codes.insert(code) } }
        p.taskCodes = codes.sorted()
    }

    private static func countReject(_ report: inout ImportReport, _ entity: ImportEntity, _ issues: [ImportIssue]) {
        if issues.isEmpty {
            report.issues.append(ImportIssue(entity: entity, id: "<unknown>", reason: "this record cannot be imported"))
        } else {
            report.issues.append(contentsOf: issues)
        }
        report.rejected[entity, default: 0] += 1
    }

    // MARK: - Phase B: merge/replace decisions + referential integrity

    private func phaseB(
        mode: ImportMode,
        prepared p: inout PreparedImport,
        report: inout ImportReport
    ) async throws {
        let vessels = VesselRepo(db: db)
        let systems = SystemRepo(db: db)
        let documents = DocumentRepo(db: db)
        let invoices = InvoiceRepo(db: db)
        let workItemsRepo = WorkItemRepo(db: db)
        let hours = HourRepo(db: db)
        let maintenance = MaintenanceRepo(db: db)
        let parts = PartsRepo(db: db)
        let matches = MatchRepo(db: db)

        var vesselCache: [UUID: Vessel?] = [:]
        var systemCache: [UUID: SystemNode?] = [:]
        var documentCache: [UUID: VesselDocument?] = [:]
        var shaCache: [String: VesselDocument] = [:]
        var workItemCache: [UUID: WorkItem?] = [:]
        var hourCache: [UUID: HourEntry?] = [:]
        var maintenanceCache: [UUID: MaintenanceItem?] = [:]
        var partCache: [UUID: PartRef?] = [:]
        var matchCache: [UUID: WorkMatch?] = [:]

        func existingVessel(_ id: UUID) async throws -> Vessel? {
            // `subscript … ?? nil` distinguishes "cached miss" (key present,
            // nil value) from "not looked up yet" — the double optional in
            // the cache is deliberate.
            if let hit = vesselCache[id] ?? nil { return hit }
            if vesselCache.keys.contains(id) { return nil }
            let row = try await vessels.fetch(id: id)
            vesselCache[id] = row
            return row
        }

        func wiped(_ vesselID: UUID?) -> Bool {
            mode == .replace && (vesselID.map { p.replacedVesselIDs.contains($0) } ?? false)
        }

        // `replace` wipes exactly the file's vessels that already exist.
        if mode == .replace {
            for record in p.vessels where try await existingVessel(record.id) != nil {
                p.replacedVesselIDs.append(record.id)
            }
            report.replacedVessels = p.replacedVesselIDs.map(interchangeID)
        }

        func skip(_ entity: ImportEntity, _ id: UUID, _ reason: String) -> ImportDecision {
            report.notes.append(ImportIssue(entity: entity, id: interchangeID(id), reason: reason))
            return .skip(reason)
        }

        // ---- vessels ----
        if mode == .merge {
            for index in p.vessels.indices where try await existingVessel(p.vessels[index].id) != nil {
                p.vessels[index].decision = skip(.vessels, p.vessels[index].id,
                    "a vessel with this id is already in the library — the existing copy wins")
            }
        }

        // ---- systems ----
        for index in p.systems.indices {
            let id = p.systems[index].id
            if systemCache[id] == nil { systemCache[id] = try await systems.fetch(id: id) }
            if let row = systemCache[id] ?? nil, !wiped(row.vesselId) {
                p.systems[index].decision = skip(.systems, id,
                    "a system with this id is already in the library — the existing copy wins")
            }
        }

        // ---- documents (uuid wins; content dedupes on sha256) ----
        for index in p.documents.indices {
            let record = p.documents[index]
            if documentCache[record.id] == nil {
                documentCache[record.id] = try await documents.fetch(id: record.id)
            }
            if let row = documentCache[record.id] ?? nil, !wiped(row.vesselId) {
                p.documents[index].decision = skip(.documents, record.id, row.vesselId == record.ownerVessel
                    ? "this document is already in the library — the existing copy wins"
                    : "a document with this id is already in the library under a different vessel — the existing copy wins")
                continue
            }
            if shaCache[record.document.sha256] == nil {
                shaCache[record.document.sha256] = try await documents.findBySha(record.document.sha256)
            }
            if let same = shaCache[record.document.sha256], same.id != record.id, !wiped(same.vesselId) {
                let reason = "the same file content is already in the library as document " + interchangeID(same.id)
                switch mode {
                case .merge:
                    p.documents[index].decision = skip(.documents, record.id, reason + " — skipped as a duplicate")
                case .replace:
                    let full = reason + ", which this import does not wipe — refusing to store two copies"
                    p.documents[index].decision = .reject(full)
                    report.issues.append(ImportIssue(entity: .documents, id: interchangeID(record.id), field: "sha256", reason: full))
                }
            }
        }

        // ---- invoice dedupe (unique vendor|number|date|total, design L3) ----
        for index in p.documents.indices where p.documents[index].decision == .insert {
            guard let header = p.documents[index].invoice else { continue }
            guard let conflict = try await invoices.matchesDedupe(header.dedupeKey),
                  conflict.documentId != header.documentId else { continue }
            if documentCache[conflict.documentId] == nil {
                documentCache[conflict.documentId] = try await documents.fetch(id: conflict.documentId)
            }
            let survivor = documentCache[conflict.documentId] ?? nil
            guard survivor.map({ !wiped($0.vesselId) }) ?? true else { continue }
            let reason = "its invoice duplicates the invoice already stored for document "
                + interchangeID(conflict.documentId) + " (same vendor, number, date and total)"
            p.documents[index].decision = .reject(reason)
            report.issues.append(ImportIssue(entity: .documents, id: interchangeID(p.documents[index].id), field: "invoice", reason: reason))
            report.issues.append(ImportIssue(entity: .invoices, id: interchangeID(p.documents[index].id), field: "invoice", reason: "duplicate of the invoice stored for document " + interchangeID(conflict.documentId)))
        }

        // ---- uuid-wins entities ----
        for index in p.workItems.indices {
            let id = p.workItems[index].id
            if workItemCache[id] == nil { workItemCache[id] = try await workItemsRepo.fetch(id: id) }
            if let row = workItemCache[id] ?? nil, !wiped(row.vesselId) {
                p.workItems[index].decision = skip(.workItems, id,
                    "this work item is already in the library — the existing copy wins")
            }
        }
        for index in p.hourEntries.indices {
            let id = p.hourEntries[index].id
            if hourCache[id] == nil { hourCache[id] = try await hours.fetch(id: id) }
            if let row = hourCache[id] ?? nil, !wiped(row.vesselId) {
                p.hourEntries[index].decision = skip(.hourEntries, id,
                    "this hour entry is already in the library — the existing copy wins")
            }
        }
        for index in p.maintenanceItems.indices {
            let id = p.maintenanceItems[index].id
            if maintenanceCache[id] == nil { maintenanceCache[id] = try await maintenance.fetch(id: id) }
            if let row = maintenanceCache[id] ?? nil, !wiped(row.vesselId) {
                p.maintenanceItems[index].decision = skip(.maintenanceItems, id,
                    "this maintenance item is already in the library — the existing copy wins")
            }
        }
        for index in p.partsIndex.indices {
            let id = p.partsIndex[index].id
            if partCache[id] == nil { partCache[id] = try await parts.fetch(id: id) }
            if let row = partCache[id] ?? nil, !wiped(row.vesselId) {
                p.partsIndex[index].decision = skip(.partsIndex, id,
                    "this part index entry is already in the library — the existing copy wins")
            }
        }
        for index in p.matches.indices {
            let id = p.matches[index].id
            if matchCache[id] == nil { matchCache[id] = try await matches.fetch(id: id) }
            if let row = matchCache[id] ?? nil {
                let mi = row.maintenanceItemId
                let wi = row.workItemId
                if maintenanceCache[mi] == nil { maintenanceCache[mi] = try await maintenance.fetch(id: mi) }
                if workItemCache[wi] == nil { workItemCache[wi] = try await workItemsRepo.fetch(id: wi) }
                if !(wiped((maintenanceCache[mi] ?? nil)?.vesselId) || wiped((workItemCache[wi] ?? nil)?.vesselId)) {
                    p.matches[index].decision = skip(.matches, id,
                        "this match is already in the library — the existing copy wins")
                    continue
                }
            }
            // Unique pair index: a fresh id for an existing pairing must not
            // silently overwrite the existing row (merge = existing wins).
            let mi = p.matches[index].value.maintenanceItemId
            let wi = p.matches[index].value.workItemId
            if let pair = try await matches.fetch(maintenanceItemID: mi, workItemID: wi), pair.id != id {
                if maintenanceCache[mi] == nil { maintenanceCache[mi] = try await maintenance.fetch(id: mi) }
                if workItemCache[wi] == nil { workItemCache[wi] = try await workItemsRepo.fetch(id: wi) }
                if !(wiped((maintenanceCache[mi] ?? nil)?.vesselId) || wiped((workItemCache[wi] ?? nil)?.vesselId)) {
                    p.matches[index].decision = skip(.matches, id,
                        "the pairing of maintenance item " + interchangeID(mi) + " and work item " + interchangeID(wi)
                            + " already exists as match " + interchangeID(pair.id) + " — the existing copy wins")
                }
            }
        }

        // ---- referential integrity with rejection cascade (§2) ----
        // Snapshot of file-side decisions per round; refs resolve against
        // file ids (not rejected) ∪ surviving library rows. A ref to a
        // rejected item rejects its referrer too, until the set is stable.
        func fileDecisions() -> [ImportEntity: [UUID: ImportDecision]] {
            var index: [ImportEntity: [UUID: ImportDecision]] = [:]
            for record in p.vessels { index[.vessels, default: [:]][record.id] = record.decision }
            for record in p.systems { index[.systems, default: [:]][record.id] = record.decision }
            for record in p.documents { index[.documents, default: [:]][record.id] = record.decision }
            for record in p.workItems { index[.workItems, default: [:]][record.id] = record.decision }
            for record in p.maintenanceItems { index[.maintenanceItems, default: [:]][record.id] = record.decision }
            for record in p.partsIndex { index[.partsIndex, default: [:]][record.id] = record.decision }
            for record in p.matches { index[.matches, default: [:]][record.id] = record.decision }
            return index
        }

        func survives(_ entity: ImportEntity, _ id: UUID) async throws -> Bool {
            // Note the `?? nil`: each cache is [UUID: T?] where a stored nil
            // is a *cached miss*; unconditional `if let` would unwrap the
            // outer layer and mistakenly treat misses as hits.
            switch entity {
            case .systems:
                if systemCache[id] == nil { systemCache[id] = try await systems.fetch(id: id) }
                let row = systemCache[id] ?? nil
                return row != nil && !wiped(row?.vesselId)
            case .documents:
                if documentCache[id] == nil { documentCache[id] = try await documents.fetch(id: id) }
                let row = documentCache[id] ?? nil
                return row != nil && !wiped(row?.vesselId)
            case .workItems:
                if workItemCache[id] == nil { workItemCache[id] = try await workItemsRepo.fetch(id: id) }
                let row = workItemCache[id] ?? nil
                return row != nil && !wiped(row?.vesselId)
            case .maintenanceItems:
                if maintenanceCache[id] == nil { maintenanceCache[id] = try await maintenance.fetch(id: id) }
                let row = maintenanceCache[id] ?? nil
                return row != nil && !wiped(row?.vesselId)
            default:
                // Nothing references these types.
                return true
            }
        }

        var sweepRound = 0
        sweep: while sweepRound < 20 {
            sweepRound += 1
            let decisions = fileDecisions()
            var rejections: [(entity: ImportEntity, id: UUID, issue: ImportIssue)] = []

            func check<T>(_ entity: ImportEntity, _ records: [PreparedRecord<T>]) async throws {
                for record in records where !isReject(record.decision) {
                    for ref in record.refs {
                        let ok: Bool
                        if let fileDecision = decisions[ref.entity]?[ref.id] {
                            ok = !isReject(fileDecision)
                        } else {
                            ok = try await survives(ref.entity, ref.id)
                        }
                        if !ok {
                            rejections.append((entity, record.id, ImportIssue(
                                entity: entity,
                                id: interchangeID(record.id),
                                field: ref.label,
                                reason: ref.label + " \"" + interchangeID(ref.id) + "\" does not refer to any "
                                    + ref.entity.targetLabel + " in this file or in the library"
                            )))
                            break
                        }
                    }
                }
            }

            try await check(.systems, p.systems)
            try await check(.documents, p.documents.map { doc in
                PreparedRecord(id: doc.id, ownerVessel: doc.ownerVessel, value: doc.document, refs: doc.refs, decision: doc.decision)
            })
            try await check(.workItems, p.workItems)
            try await check(.hourEntries, p.hourEntries)
            try await check(.maintenanceItems, p.maintenanceItems)
            try await check(.partsIndex, p.partsIndex)
            try await check(.matches, p.matches)

            if rejections.isEmpty { break sweep }
            for rejection in rejections {
                let reason = rejection.issue.reason
                switch rejection.entity {
                case .systems: if let i = p.systems.firstIndex(where: { $0.id == rejection.id }) { p.systems[i].decision = .reject(reason) }
                case .documents: if let i = p.documents.firstIndex(where: { $0.id == rejection.id }) { p.documents[i].decision = .reject(reason) }
                case .workItems: if let i = p.workItems.firstIndex(where: { $0.id == rejection.id }) { p.workItems[i].decision = .reject(reason) }
                case .hourEntries: if let i = p.hourEntries.firstIndex(where: { $0.id == rejection.id }) { p.hourEntries[i].decision = .reject(reason) }
                case .maintenanceItems: if let i = p.maintenanceItems.firstIndex(where: { $0.id == rejection.id }) { p.maintenanceItems[i].decision = .reject(reason) }
                case .partsIndex: if let i = p.partsIndex.firstIndex(where: { $0.id == rejection.id }) { p.partsIndex[i].decision = .reject(reason) }
                case .matches: if let i = p.matches.firstIndex(where: { $0.id == rejection.id }) { p.matches[i].decision = .reject(reason) }
                case .vessels, .invoices: break
                }
                report.issues.append(rejection.issue)
            }
        }

        // ---- sourceDocumentId resolution (§4.c addendum; soft, never a
        // rejection): a link that cannot be honored degrades to null with
        // a visible report note, exactly like the non-embedded-document
        // degradation path — the reading itself is kept.
        let stableDecisions = fileDecisions()
        for index in p.hourEntries.indices where p.hourEntries[index].decision == .insert {
            guard let linkID = p.hourEntries[index].value.documentId else { continue }
            let honored: Bool
            if let fileDecision = stableDecisions[.documents]?[linkID] {
                honored = !isReject(fileDecision)
            } else {
                honored = (try? await survives(.documents, linkID)) ?? false
            }
            if !honored {
                p.hourEntries[index].value.documentId = nil
                report.notes.append(ImportIssue(
                    entity: .hourEntries, id: interchangeID(p.hourEntries[index].id),
                    field: "sourceDocumentId",
                    reason: "sourceDocumentId \"" + interchangeID(linkID)
                        + "\" does not refer to a document in this file or in the "
                        + "library — the reading was kept without the document link"
                ))
            }
        }

        // ---- projected counts for the dry-run report ----
        func tally<T>(_ entity: ImportEntity, _ records: [PreparedRecord<T>]) {
            for record in records {
                switch record.decision {
                case .insert: report.inserted[entity, default: 0] += 1
                case .skip: report.skipped[entity, default: 0] += 1
                case .reject: report.rejected[entity, default: 0] += 1
                }
            }
        }
        tally(.vessels, p.vessels)
        tally(.systems, p.systems)
        tally(.workItems, p.workItems)
        tally(.hourEntries, p.hourEntries)
        tally(.maintenanceItems, p.maintenanceItems)
        tally(.partsIndex, p.partsIndex)
        tally(.matches, p.matches)
        for record in p.documents {
            switch record.decision {
            case .insert:
                report.inserted[.documents, default: 0] += 1
                if record.invoice != nil { report.inserted[.invoices, default: 0] += 1 }
            case .skip(let reason):
                report.skipped[.documents, default: 0] += 1
                if record.invoice != nil {
                    report.skipped[.invoices, default: 0] += 1
                    report.notes.append(ImportIssue(entity: .invoices, id: interchangeID(record.id),
                                                    reason: "skipped along with its document — " + reason))
                }
            case .reject:
                report.rejected[.documents, default: 0] += 1
                if record.invoice != nil { report.rejected[.invoices, default: 0] += 1 }
            }
        }
    }

    // MARK: - Envelope decode hints

    private static func decodeHint(_ error: Error) -> String {
        switch error {
        case let DecodingError.dataCorrupted(context):
            return "the contents are not valid JSON (" + context.debugDescription + ")"
        case let DecodingError.typeMismatch(_, context):
            return "the value for \"" + context.codingPath.map(\.stringValue).joined(separator: ".") + "\" has the wrong type"
        case let DecodingError.keyNotFound(key, _):
            return "a required field \"" + key.stringValue + "\" is missing"
        default:
            return "the contents are not valid JSON"
        }
    }

    // MARK: - Builders (phase A, per entity)

    private static func missingID(_ entity: ImportEntity, into issues: inout [ImportIssue]) {
        issues.append(ImportIssue(entity: entity, id: "<no id>", field: "id",
            reason: "every " + entity.targetLabel + " needs an id (a UUID like 33333333-3333-4333-8333-333333333333)"))
    }

    private static func badID(_ entity: ImportEntity, _ text: String, into issues: inout [ImportIssue]) {
        issues.append(ImportIssue(entity: entity, id: text, field: "id",
            reason: "id \"" + text + "\" is not a valid id (expected a UUID like 33333333-3333-4333-8333-333333333333)"))
    }

    static func parseUUID(_ text: String?) -> UUID? {
        guard let text, !text.isEmpty else { return nil }
        return UUID(uuidString: text)
    }

    /// Enum field validation with a plain-language allowed list (§1:
    /// unknown enum values refuse *that item*, per-item report). Appends its
    /// own issue for a missing-required or unknown value; callers just check
    /// for nil.
    static func enumValue<E: RawRepresentable & CaseIterable>(
        _ raw: String?,
        field: String,
        entity: ImportEntity,
        id idText: String,
        required: Bool,
        issues: inout [ImportIssue]
    ) -> E? where E.RawValue == String {
        guard let raw else {
            if required {
                issues.append(ImportIssue(entity: entity, id: idText, field: field, reason: field + " is required"))
            }
            return nil
        }
        guard let value = E(rawValue: raw) else {
            let allowed = E.allCases.map(\.rawValue).joined(separator: ", ")
            issues.append(ImportIssue(entity: entity, id: idText, field: field,
                reason: field + " \"" + raw + "\" is not a value Keelog knows (allowed: " + allowed + ")"))
            return nil
        }
        return value
    }

    static func referenceUUID(
        _ text: String?,
        field: String,
        entity: ImportEntity,
        id idText: String,
        issues: inout [ImportIssue]
    ) -> UUID? {
        guard let text else { return nil }
        guard let uuid = parseUUID(text) else {
            issues.append(ImportIssue(entity: entity, id: idText, field: field,
                reason: field + " \"" + text + "\" is not a valid id (expected a UUID)"))
            return nil
        }
        return uuid
    }

    static func dateValue(
        _ text: String?,
        field: String,
        day: Bool,
        required: Bool,
        entity: ImportEntity,
        id idText: String,
        issues: inout [ImportIssue]
    ) -> Date? {
        let shape = day ? "2026-06-05" : "2026-06-12T14:02:11Z"
        guard let text else {
            if required {
                issues.append(ImportIssue(entity: entity, id: idText, field: field,
                    reason: field + " is required (a UTC date like " + shape + ")"))
            }
            return nil
        }
        let parsed = day ? KeelogDate.parseDay(text) : KeelogDate.parseDateTime(text)
        if parsed == nil {
            issues.append(ImportIssue(entity: entity, id: idText, field: field,
                reason: field + " \"" + text + "\" is not a UTC ISO-8601 date (expected like " + shape + ")"))
        }
        return parsed
    }

    static func buildVessel(_ d: VesselDTO, issues: inout [ImportIssue]) -> Vessel? {
        let idText = d.id ?? "<no id>"
        guard let id = parseUUID(d.id) else {
            if d.id == nil { missingID(.vessels, into: &issues) } else { badID(.vessels, d.id!, into: &issues) }
            return nil
        }
        guard let name = d.name, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            issues.append(ImportIssue(entity: .vessels, id: idText, field: "name", reason: "a vessel needs a name"))
            return nil
        }
        let createdAt = dateValue(d.createdAt, field: "createdAt", day: false, required: true, entity: .vessels, id: idText, issues: &issues)
        guard let createdAt else { return nil }
        return Vessel(
            id: id, name: name, make: d.make, model: d.model, year: d.year,
            hullId: d.hullId, notes: d.notes, archived: d.archived ?? false,
            createdAt: createdAt
        )
    }

    static func buildSystem(_ d: SystemDTO, vessel: UUID, issues: inout [ImportIssue]) -> SystemNode? {
        let idText = d.id ?? "<no id>"
        guard let id = parseUUID(d.id) else {
            if d.id == nil { missingID(.systems, into: &issues) } else { badID(.systems, d.id!, into: &issues) }
            return nil
        }
        let kind: SystemNode.SystemKind? = enumValue(d.kind, field: "kind", entity: .systems, id: idText, required: true, issues: &issues)
        guard let kind else { return nil }
        guard let name = d.name, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            issues.append(ImportIssue(entity: .systems, id: idText, field: "name", reason: "a system needs a name"))
            return nil
        }
        return SystemNode(id: id, vesselId: vessel, kind: kind, name: name, sort: d.sort ?? 0)
    }

    static func buildDocument(_ d: DocumentDTO, vessel: UUID, issues: inout [ImportIssue]) -> PreparedDocument? {
        let idText = d.id ?? "<no id>"
        guard let id = parseUUID(d.id) else {
            if d.id == nil { missingID(.documents, into: &issues) } else { badID(.documents, d.id!, into: &issues) }
            return nil
        }
        var ok = true
        let kind: VesselDocument.DocumentKind? = enumValue(d.kind, field: "kind", entity: .documents, id: idText, required: true, issues: &issues)
        if kind == nil { ok = false }
        let manualKind: VesselDocument.ManualKind? = enumValue(d.manualKind, field: "manualKind", entity: .documents, id: idText, required: false, issues: &issues)
        if d.manualKind != nil, manualKind == nil { ok = false }
        if d.filename?.isEmpty != false {
            issues.append(ImportIssue(entity: .documents, id: idText, field: "filename", reason: "filename is required"))
        }
        if d.mime?.isEmpty != false {
            issues.append(ImportIssue(entity: .documents, id: idText, field: "mime", reason: "mime is required"))
        }
        let shaValid = d.sha256.map { sha in
            // 64 lowercase hex chars — explicitly, because Character
            // .isLowercase is FALSE for digits.
            sha.count == 64 && sha.allSatisfy { c in
                c.isASCII && c.isHexDigit && !c.isUppercase
            }
        } ?? false
        if !shaValid {
            issues.append(ImportIssue(entity: .documents, id: idText, field: "sha256",
                reason: "sha256 must be 64 lowercase hexadecimal characters (the content hash Keelog stores)"))
        }
        let importedAt = dateValue(d.importedAt, field: "importedAt", day: false, required: true, entity: .documents, id: idText, issues: &issues)
        if importedAt == nil { ok = false }
        let status: VesselDocument.DocumentStatus? = enumValue(d.status, field: "status", entity: .documents, id: idText, required: true, issues: &issues)
        if status == nil { ok = false }
        let docClass: VesselDocument.DocumentClass? = enumValue(d.docClass, field: "docClass", entity: .documents, id: idText, required: false, issues: &issues)
        if d.docClass != nil, docClass == nil { ok = false }

        // extraction must be object-or-null (§4.a).
        var extraction: JSONValue?
        if let raw = d.extraction, raw != .null {
            if case .object = raw {
                extraction = raw
            } else {
                issues.append(ImportIssue(entity: .documents, id: idText, field: "extraction",
                    reason: "extraction must be a JSON object or null"))
                ok = false
            }
        }

        // data (when present) must be valid base64 and hash to sha256.
        var bytes: Data?
        if let dataText = d.data {
            if let decoded = Data(base64Encoded: dataText) {
                let actual = SHA256.hash(data: decoded).map { String(format: "%02x", $0) }.joined()
                if actual == d.sha256 {
                    bytes = decoded
                } else {
                    issues.append(ImportIssue(entity: .documents, id: idText, field: "sha256",
                        reason: "the embedded bytes hash to " + actual + ", but the file claims sha256 " + (d.sha256 ?? "<missing>")))
                    ok = false
                }
            } else {
                issues.append(ImportIssue(entity: .documents, id: idText, field: "data",
                    reason: "data is not valid base64, so the file bytes cannot be recovered"))
                ok = false
            }
        }

        // invoice object (optional).
        var invoice: InvoiceHeader?
        if let invoiceDTO = d.invoice {
            guard let header = buildInvoice(invoiceDTO, documentID: id, idText: idText, issues: &issues) else {
                return nil
            }
            invoice = header
        }

        guard ok, shaValid, let sha = d.sha256, let kind,
              let importedAt, let status,
              let filename = d.filename, !filename.isEmpty,
              let mime = d.mime, !mime.isEmpty else { return nil }

        let document = VesselDocument(
            id: id,
            vesselId: vessel,
            kind: kind,
            manualKind: manualKind,
            filename: filename,
            mime: mime,
            sha256: sha,
            storedPath: DocumentStore.storedPath(sha256: sha, filename: filename, mimeHint: mime),
            importedAt: importedAt,
            status: status,
            docClass: docClass,
            classBasis: nil, // not part of the v1 wire shape (docs/05 §4.a)
            rawExtraction: extraction?.storedText()
        )
        return PreparedDocument(id: id, ownerVessel: vessel, document: document, invoice: invoice, fileBytes: bytes)
    }

    private static func buildInvoice(_ d: InvoiceDTO, documentID: UUID, idText: String, issues: inout [ImportIssue]) -> InvoiceHeader? {
        var invoiceDate: Date?
        if let text = d.invoiceDate {
            guard let parsed = KeelogDate.parseDay(text) else {
                issues.append(ImportIssue(entity: .documents, id: idText, field: "invoice.invoiceDate",
                    reason: "invoice.invoiceDate \"" + text + "\" is not a UTC date (expected like 2026-06-05)"))
                return nil
            }
            invoiceDate = parsed
        }
        let payment: InvoiceHeader.PaymentStatus? = enumValue(d.paymentStatus, field: "invoice.paymentStatus", entity: .documents, id: idText, required: false, issues: &issues)
        if d.paymentStatus != nil, payment == nil { return nil }
        let vendor = (d.vendor?.isEmpty ?? false) ? nil : d.vendor
        let invoiceNo = (d.invoiceNo?.isEmpty ?? false) ? nil : d.invoiceNo
        let totalText = d.total.map { String(format: "%.2f", $0) } ?? ""
        let key: String
        if let vendor, let invoiceNo, let invoiceDate {
            key = [
                Dedupe.normalizedVendor(vendor),
                Dedupe.normalizedInvoiceNo(invoiceNo),
                Dedupe.normalizedDate(invoiceDate),
                totalText,
            ].joined(separator: "|")
        } else {
            // Too little identity to dedupe on — a per-document key keeps
            // the unique index meaningful without inventing collisions.
            key = "doc:" + interchangeID(documentID)
        }
        return InvoiceHeader(
            documentId: documentID,
            vendor: vendor,
            invoiceNo: invoiceNo,
            invoiceDate: invoiceDate,
            subtotal: d.subtotal,
            tax: d.tax,
            total: d.total,
            currency: (d.currency?.isEmpty ?? true) ? "USD" : d.currency!,
            paymentStatus: payment ?? .unknown,
            dedupeKey: key
        )
    }

    private static func buildProvenance(_ d: ProvenanceDTO?, entity: ImportEntity, idText: String, issues: inout [ImportIssue]) -> Provenance? {
        guard let d else { return nil }
        var failed = false
        var documentId: UUID?
        if d.documentId != nil {
            documentId = referenceUUID(d.documentId, field: "provenance.documentId", entity: entity, id: idText, issues: &issues)
            if documentId == nil { failed = true }
        }
        guard !failed else { return nil }
        return Provenance(documentId: documentId, page: d.page, quote: d.quote, url: d.url, sourceName: d.sourceName)
    }

    static func buildWorkItem(_ d: WorkItemDTO, vessel: UUID, issues: inout [ImportIssue]) -> WorkItem? {
        let idText = d.id ?? "<no id>"
        guard let id = parseUUID(d.id) else {
            if d.id == nil { missingID(.workItems, into: &issues) } else { badID(.workItems, d.id!, into: &issues) }
            return nil
        }
        var ok = true
        var systemId: UUID?
        if d.systemId != nil {
            systemId = referenceUUID(d.systemId, field: "systemId", entity: .workItems, id: idText, issues: &issues)
            if systemId == nil { ok = false }
        }
        var documentId: UUID?
        if d.documentId != nil {
            documentId = referenceUUID(d.documentId, field: "documentId", entity: .workItems, id: idText, issues: &issues)
            if documentId == nil { ok = false }
        }
        let performedOn = dateValue(d.performedOn, field: "performedOn", day: true, required: true, entity: .workItems, id: idText, issues: &issues)
        if performedOn == nil { ok = false }
        if d.description?.isEmpty != false {
            issues.append(ImportIssue(entity: .workItems, id: idText, field: "description", reason: "description is required"))
        }
        let state: WorkItem.State? = enumValue(d.state, field: "state", entity: .workItems, id: idText, required: true, issues: &issues)
        if state == nil { ok = false }
        let source: WorkItem.Source? = enumValue(d.source, field: "source", entity: .workItems, id: idText, required: true, issues: &issues)
        if source == nil { ok = false }
        var provenance: Provenance?
        if d.provenance != nil {
            provenance = buildProvenance(d.provenance, entity: .workItems, idText: idText, issues: &issues)
            if provenance == nil { ok = false }
        }
        let createdAt = dateValue(d.createdAt, field: "createdAt", day: false, required: true, entity: .workItems, id: idText, issues: &issues)
        if createdAt == nil { ok = false }
        let updatedAt = dateValue(d.updatedAt, field: "updatedAt", day: false, required: true, entity: .workItems, id: idText, issues: &issues)
        if updatedAt == nil { ok = false }
        guard ok, let performedOn, let state, let source, let createdAt, let updatedAt,
              let description = d.description, !description.isEmpty else { return nil }
        return WorkItem(
            id: id, vesselId: vessel, systemId: systemId, documentId: documentId,
            performedOn: performedOn, description: description, partNumber: d.partNumber,
            qty: d.qty, unitCost: d.unitCost, lineCost: d.lineCost, taskCode: d.taskCode,
            state: state, isMaintenance: d.isMaintenance ?? true, source: source,
            provenance: provenance, createdAt: createdAt, updatedAt: updatedAt
        )
    }

    static func buildHourEntry(_ d: HourEntryDTO, vessel: UUID, issues: inout [ImportIssue]) -> HourEntry? {
        let idText = d.id ?? "<no id>"
        guard let id = parseUUID(d.id) else {
            if d.id == nil { missingID(.hourEntries, into: &issues) } else { badID(.hourEntries, d.id!, into: &issues) }
            return nil
        }
        var ok = true
        let systemId = referenceUUID(d.systemId, field: "systemId", entity: .hourEntries, id: idText, issues: &issues)
        if systemId == nil {
            if d.systemId == nil {
                issues.append(ImportIssue(entity: .hourEntries, id: idText, field: "systemId", reason: "systemId is required — an hour reading must name a system"))
            }
            ok = false
        }
        if d.hours == nil {
            issues.append(ImportIssue(entity: .hourEntries, id: idText, field: "hours", reason: "hours is required"))
            ok = false
        }
        let recordedOn = dateValue(d.recordedOn, field: "recordedOn", day: true, required: true, entity: .hourEntries, id: idText, issues: &issues)
        if recordedOn == nil { ok = false }
        let source: HourEntry.Source? = enumValue(d.source, field: "source", entity: .hourEntries, id: idText, required: true, issues: &issues)
        if source == nil { ok = false }
        guard ok, let systemId, let hours = d.hours, let recordedOn, let source else { return nil }
        return HourEntry(
            id: id, vesselId: vessel, systemId: systemId, hours: hours,
            recordedOn: recordedOn, source: source, note: d.note, confirmed: d.confirmed ?? false
        )
    }

    static func buildMaintenanceItem(_ d: MaintenanceItemDTO, vessel: UUID, issues: inout [ImportIssue]) -> MaintenanceItem? {
        let idText = d.id ?? "<no id>"
        guard let id = parseUUID(d.id) else {
            if d.id == nil { missingID(.maintenanceItems, into: &issues) } else { badID(.maintenanceItems, d.id!, into: &issues) }
            return nil
        }
        var ok = true
        var systemId: UUID?
        if d.systemId != nil {
            systemId = referenceUUID(d.systemId, field: "systemId", entity: .maintenanceItems, id: idText, issues: &issues)
            if systemId == nil { ok = false }
        }
        if d.title?.trimmingCharacters(in: .whitespaces).isEmpty != false {
            issues.append(ImportIssue(entity: .maintenanceItems, id: idText, field: "title", reason: "a maintenance item needs a title"))
        }
        if let dueMonth = d.dueMonth, !(1...12).contains(dueMonth) {
            issues.append(ImportIssue(entity: .maintenanceItems, id: idText, field: "dueMonth",
                reason: "dueMonth \(dueMonth) is outside the calendar months 1 through 12"))
            ok = false
        }
        let basis: MaintenanceItem.Basis? = enumValue(d.basis, field: "basis", entity: .maintenanceItems, id: idText, required: true, issues: &issues)
        if basis == nil { ok = false }
        let state: MaintenanceItem.State? = enumValue(d.state, field: "state", entity: .maintenanceItems, id: idText, required: true, issues: &issues)
        if state == nil { ok = false }
        var provenance: Provenance?
        if d.provenance != nil {
            provenance = buildProvenance(d.provenance, entity: .maintenanceItems, idText: idText, issues: &issues)
            if provenance == nil { ok = false }
        }
        var baselineDate: Date?
        if let text = d.baselineDate {
            baselineDate = KeelogDate.parseDay(text)
            if baselineDate == nil {
                issues.append(ImportIssue(entity: .maintenanceItems, id: idText, field: "baselineDate",
                    reason: "baselineDate \"" + text + "\" is not a UTC date (expected like 2026-01-04)"))
                ok = false
            }
        }
        // §4.d invariant: a trigger, or it waits in needsReview — never an
        // active item that can never come due.
        let hasTrigger = d.intervalMonths != nil || d.intervalHours != nil || d.dueMonth != nil
        if !hasTrigger, state != .needsReview {
            issues.append(ImportIssue(entity: .maintenanceItems, id: idText, field: "intervalMonths",
                reason: "has no due trigger — it needs intervalMonths, intervalHours or dueMonth, or its state must be \"needsReview\" for the review queue"))
            ok = false
        }
        guard ok, let title = d.title, !title.trimmingCharacters(in: .whitespaces).isEmpty,
              let basis, let state else { return nil }
        return MaintenanceItem(
            id: id, vesselId: vessel, systemId: systemId, title: title, detail: d.detail,
            taskCode: d.taskCode, partNumbers: d.partNumbers,
            intervalMonths: d.intervalMonths, intervalHours: d.intervalHours, dueMonth: d.dueMonth,
            warnDays: d.warnDays ?? 30,
            baselineDate: baselineDate, baselineHours: d.baselineHours,
            basis: basis, state: state, provenance: provenance, enabled: d.enabled ?? true
        )
    }

    static func buildPart(_ d: PartRefDTO, vessel: UUID, issues: inout [ImportIssue]) -> PartRef? {
        let idText = d.id ?? "<no id>"
        guard let id = parseUUID(d.id) else {
            if d.id == nil { missingID(.partsIndex, into: &issues) } else { badID(.partsIndex, d.id!, into: &issues) }
            return nil
        }
        var ok = true
        var documentId: UUID?
        if d.documentId != nil {
            documentId = referenceUUID(d.documentId, field: "documentId", entity: .partsIndex, id: idText, issues: &issues)
            if documentId == nil { ok = false }
        }
        var systemId: UUID?
        if d.systemId != nil {
            systemId = referenceUUID(d.systemId, field: "systemId", entity: .partsIndex, id: idText, issues: &issues)
            if systemId == nil { ok = false }
        }
        var provenance: Provenance?
        if d.provenance != nil {
            provenance = buildProvenance(d.provenance, entity: .partsIndex, idText: idText, issues: &issues)
            if provenance == nil { ok = false }
        }
        guard ok else { return nil }
        return PartRef(id: id, vesselId: vessel, documentId: documentId, partNumber: d.partNumber, name: d.name, systemId: systemId, provenance: provenance)
    }

    static func buildMatch(_ d: MatchDTO, issues: inout [ImportIssue]) -> WorkMatch? {
        let idText = d.id ?? "<no id>"
        guard let id = parseUUID(d.id) else {
            if d.id == nil { missingID(.matches, into: &issues) } else { badID(.matches, d.id!, into: &issues) }
            return nil
        }
        var ok = true
        let maintenanceItemId = referenceUUID(d.maintenanceItemId, field: "maintenanceItemId", entity: .matches, id: idText, issues: &issues)
        if maintenanceItemId == nil { ok = false }
        let workItemId = referenceUUID(d.workItemId, field: "workItemId", entity: .matches, id: idText, issues: &issues)
        if workItemId == nil { ok = false }
        let method: WorkMatch.Method? = enumValue(d.method, field: "method", entity: .matches, id: idText, required: true, issues: &issues)
        if method == nil { ok = false }
        if d.score == nil {
            issues.append(ImportIssue(entity: .matches, id: idText, field: "score", reason: "score is required"))
            ok = false
        }
        guard ok, let maintenanceItemId, let workItemId, let method, let score = d.score else { return nil }
        return WorkMatch(id: id, maintenanceItemId: maintenanceItemId, workItemId: workItemId, method: method, score: score, confirmed: d.confirmed ?? false)
    }
}

extension DocumentDTO {
    /// Documents carry no provenance refs in the spec object shape; kept as
    /// an extension point so phase A reads uniformly.
    func provenanceDocumentRefs() -> [UUID] { [] }
}
