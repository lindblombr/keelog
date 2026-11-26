import Foundation
import KeelogDomain
import KeelogPersistence
import Observation

/// WI-014 (FR-9 + the WI-010 deferral): the brains behind
/// File ▸ Export Vessel Data… / Import Vessel Data…. Wraps the verified
/// `Exporter`/`Importer` and holds exactly the state the two sheets need.
///
/// The import rule from today's rulings lives here: picking a file only
/// ever *plans* (dry run). The database sees nothing until the owner reads
/// the report sheet and taps Import — and the sheet won't offer that tap
/// while the plan carries problems.
@MainActor
@Observable
final class DataTransferViewModel {
    /// Export has run; the sheet shows what's inside and saves it.
    struct ExportTicket: Identifiable, Equatable {
        static func == (lhs: ExportTicket, rhs: ExportTicket) -> Bool { lhs.id == rhs.id }
        let id = UUID()
        var fileName: String
        var byteCount: Int
        var notes: [String]
        var data: Data
        var savedPath: String?
    }

    /// A file was picked; the sheet shows the dry-run report before commit.
    struct ImportTicket: Identifiable, Equatable {
        static func == (lhs: ImportTicket, rhs: ImportTicket) -> Bool { lhs.id == rhs.id }
        let id = UUID()
        var fileName: String
        var data: Data
        var mode: ImportMode = .merge
        var busy = false
        var plan: ImportPlan?
        /// Whole-file refusal or plan-time failure, in plain language.
        var refusal: String?
        var committed: ImportReport?
        var commitFailure: String?
    }

    var exportTicket: ExportTicket?
    var importTicket: ImportTicket?
    /// A prepare-time problem that has no sheet to live in (e.g. export
    /// itself failed) — RootView shows it as a one-line alert.
    var errorNotice: String?

    private let exporter: Exporter
    private let importer: Importer
    private let vessels: VesselRepo

    init(db: SQLDB, store: DocumentStore, vessels: VesselRepo) {
        self.exporter = Exporter(db: db, store: store)
        self.importer = Importer(db: db, store: store)
        self.vessels = vessels
    }

    // MARK: - Export

    /// Build the file in memory and show the report sheet. Nothing touches
    /// disk until the owner picks a path in the save panel.
    func prepareExport(scope: Exporter.Scope = .allVessels) async {
        do {
            let result = try await exporter.export(scope: scope)
            var notes: [String] = []
            if let warning = result.warning { notes.append(warning) }
            if result.unassignedDocumentsSkipped > 0 {
                notes.append(UserCopy.exportUnassignedNote(result.unassignedDocumentsSkipped))
            }
            if result.extractionsExportedAsNull > 0 {
                notes.append(UserCopy.exportNullExtractionNote(result.extractionsExportedAsNull))
            }
            if result.missingDocumentFiles > 0 {
                notes.append(UserCopy.exportMissingFileNote(result.missingDocumentFiles))
            }
            let vesselName: String? = switch scope {
            case .allVessels: nil
            case .vessel(let id): try? await vessels.fetch(id: id)?.name
            }
            exportTicket = ExportTicket(
                fileName: Exporter.suggestedFileName(scope: scope, vesselName: vesselName),
                byteCount: result.data.count,
                notes: notes,
                data: result.data
            )
        } catch {
            errorNotice = UserCopy.errorCopy(for: error)
        }
    }

    func markExportSaved(id: UUID, path: String) {
        if var ticket = exportTicket, ticket.id == id {
            ticket.savedPath = path
            exportTicket = ticket
        }
    }

    // MARK: - Import (plan first, commit only on the owner's tap)

    /// Picking the file NEVER writes: it only plans and opens the sheet.
    func beginImport(data: Data, fileName: String) {
        importTicket = ImportTicket(fileName: fileName, data: data)
        Task { await replanImport() }
    }

    /// Owner changed merge/replace — the counts change with the mode, so
    /// the dry run is redone before anything is shown as final.
    func setImportMode(_ mode: ImportMode) async {
        guard var ticket = importTicket, ticket.mode != mode, ticket.committed == nil else { return }
        ticket.mode = mode
        ticket.plan = nil
        ticket.refusal = nil
        importTicket = ticket
        await replanImport()
    }

    func replanImport() async {
        guard var ticket = importTicket else { return }
        ticket.busy = true
        importTicket = ticket
        do {
            let plan = try await importer.plan(data: ticket.data, mode: ticket.mode)
            ticket.plan = plan
            ticket.refusal = nil
        } catch let refusal as ImportRefusal {
            ticket.plan = nil
            ticket.refusal = refusal.message       // already plain language
        } catch {
            ticket.plan = nil
            ticket.refusal = UserCopy.errorCopy(for: error)
        }
        ticket.busy = false
        importTicket = ticket
    }

    /// The owner's explicit go. One transaction; a failure keeps the
    /// database as it was, and the sheet says so.
    func commitImport() async {
        guard var ticket = importTicket, let plan = ticket.plan, plan.canCommit else { return }
        ticket.busy = true
        importTicket = ticket
        do {
            let report = try await importer.commit(plan)
            ticket.committed = report
            ticket.commitFailure = nil
        } catch {
            ticket.committed = nil
            ticket.commitFailure = UserCopy.importFailureNote(UserCopy.errorCopy(for: error))
        }
        ticket.busy = false
        importTicket = ticket
    }

    /// Report rows for the sheet, plain-language, stable order.
    static func reportLines(_ report: ImportReport) -> [String] {
        ImportEntity.allCases.compactMap { entity in
            let added = report.inserted[entity] ?? 0
            let skipped = report.skipped[entity] ?? 0
            let rejected = report.rejected[entity] ?? 0
            guard added + skipped + rejected > 0 else { return nil }
            return UserCopy.importCountsLine(
                entity.userPlural, added, skipped, rejected
            )
        }
    }

    func dismiss() {
        exportTicket = nil
        importTicket = nil
    }
}
