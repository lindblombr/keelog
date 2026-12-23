import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence
import os

/// Job payload for `scheduleLookup` (written by the Learn flow when the
/// owner opts in; replayed verbatim on resume).
public struct ScheduleLookupPayload: Codable, Sendable, Equatable {
    public var documentId: UUID
    /// The manual-basis drafts that had no interval. Empty = "resolve
    /// every still-open manual draft from this document" (resume path).
    public var itemIds: [UUID]

    public init(documentId: UUID, itemIds: [UUID] = []) {
        self.documentId = documentId
        self.itemIds = itemIds
    }

    public func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    public static func decode(_ text: String) -> ScheduleLookupPayload? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ScheduleLookupPayload.self, from: data)
    }
}

/// The `scheduleLookup` job (architecture §7 step 5, FR-6): ONLY the items
/// the manual left without an interval, ONLY when the owner opted in on the
/// Learn sheet, and ONLY when the endpoint's `webSearch` capability is on
/// (the App greys the checkbox otherwise). Each unresolved item gets one
/// web-search conversation; a suggestion with a source becomes a SEPARATE
/// `basis=web needsReview` draft so the manual's own silence stays visible
/// and the review queue can group by basis. A suggestion without a URL is
/// refused — no source, no draft (FR-6 "always shows you where it found
/// something"). Nothing is ever confirmed here (L3).
public struct ScheduleLookupPipeline: Sendable {
    public struct Deps: Sendable {
        public var documents: DocumentRepo
        public var vessels: VesselRepo
        public var systems: SystemRepo
        public var maintenance: MaintenanceRepo

        public init(
            documents: DocumentRepo, vessels: VesselRepo,
            systems: SystemRepo, maintenance: MaintenanceRepo
        ) {
            self.documents = documents
            self.vessels = vessels
            self.systems = systems
            self.maintenance = maintenance
        }
    }

    public struct ProviderPlan: Sendable {
        public var client: any ProviderClient
        public var capabilities: Capabilities
        /// Usability wave: the plain endpoint name the owner gave their
        /// helper (non-secret config, §10) — used on failure trails.
        public var helperName: String?

        public init(client: any ProviderClient, capabilities: Capabilities, helperName: String? = nil) {
            self.client = client
            self.capabilities = capabilities
            self.helperName = helperName
        }
    }

    public var deps: Deps
    public var provider: @Sendable () async -> ProviderPlan?
    public var lookupMaxTokens: Int
    public var addressResolver: WebAddressResolver
    public var nowProvider: @Sendable () -> Date

    private static let log = Logger(subsystem: "com.keelog.app", category: "lookup")

    public init(
        deps: Deps,
        provider: @escaping @Sendable () async -> ProviderPlan?,
        lookupMaxTokens: Int = 1024,
        addressResolver: @escaping WebAddressResolver = SystemWebAddressResolver.resolve,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.deps = deps
        self.provider = provider
        self.lookupMaxTokens = lookupMaxTokens
        self.addressResolver = addressResolver
        self.nowProvider = nowProvider
    }

    /// Deterministic validation for a decoded web suggestion. Invalid values
    /// are refused rather than becoming review-queue drafts.
    static func isValid(
        _ suggestion: SuggestionEnvelope,
        resolver: WebAddressResolver = SystemWebAddressResolver.resolve
    ) -> Bool {
        if let months = suggestion.interval?.months, months <= 0 || months > 1200 { return false }
        if let hours = suggestion.interval?.hours,
           !hours.isFinite || hours <= 0 || hours > 1_000_000 { return false }
        if let calendar = suggestion.interval?.calendarMonth, !(1...12).contains(calendar) {
            return false
        }
        for (text, maximum, allowLineBreaks) in [
            (suggestion.url ?? "", 2048, false),
            (suggestion.sourceName ?? "", 160, false),
            (suggestion.note ?? "", 2000, true),
        ] where !text.isEmpty {
            guard WebLookupSecurity.isSafeText(
                text, maxLength: maximum, allowLineBreaks: allowLineBreaks
            ) else { return false }
            if WebLookupSecurity.looksLikeInstruction(text) { return false }
        }
        if let url = suggestion.url, !url.isEmpty {
            guard let parsed = URL(string: url),
                  WebLookupSecurity.isSafeURL(parsed, resolver: resolver)
            else { return false }
        }
        return true
    }

    public func run(job: JobRecord, context: JobContext) async throws {
        guard let payload = ScheduleLookupPayload.decode(job.payload),
              let document = try await deps.documents.fetch(id: payload.documentId),
              let vesselID = document.vesselId
        else {
            throw JobQueue.JobFailure(message: ManualCopy.couldNotOpenFile, rawPayload: nil)
        }
        guard let plan = await provider() else {
            throw JobQueue.JobFailure(message: ManualCopy.noHelper, rawPayload: nil)
        }
        guard plan.capabilities.webSearch else {
            throw JobQueue.JobFailure(message: ManualCopy.webHelperNeeded, rawPayload: nil)
        }
        let vessel = try await deps.vessels.fetch(id: vesselID)
        let systems = try await deps.systems.list(vesselID: vesselID)
        let idFilter = Set(payload.itemIds)
        let openItems = try await deps.maintenance
            .list(vesselID: vesselID, state: .needsReview, enabledOnly: true)
            .filter { item in
                guard item.basis == .manual, item.provenance?.documentId == document.id else { return false }
                let open = item.intervalMonths == nil && item.intervalHours == nil && item.dueMonth == nil
                guard open else { return false }
                return idFilter.isEmpty || idFilter.contains(item.id)
            }
        await context.progress(done: 0, of: max(1, openItems.count), detail: ManualCopy.lookingUp)

        // Dedupe: a web draft for the same normalized title already on the
        // board (earlier lookup run) is not created twice.
        var existingWebKeys = Set(
            try await deps.maintenance
                .list(vesselID: vesselID, state: nil, enabledOnly: false)
                .filter { $0.basis == .web }
                .map { ManualLearningPipeline.normalizeQuote($0.title) }
        )

        var suggested = 0
        for (index, item) in openItems.enumerated() {
            try await context.checkCancelled()
            let systemName = systems.first { $0.id == item.systemId }?.name
            let request = ChatRequest(
                system: ManualPrompts.lookupSystemPrompt(
                    vesselName: vessel?.name, make: vessel?.make, model: vessel?.model,
                    // Same scope the drafts were learned under (persisted on
                    // the document row): intervals stated only for a
                    // sibling product must not reach the review queue.
                    variant: document.variantScope
                ),
                messages: [ChatMessage(
                    role: .user,
                    text: ManualPrompts.lookupUserInstruction(title: item.title, systemName: systemName)
                )],
                schema: ScheduleSuggestionSchema.schema,
                maxTokens: lookupMaxTokens,
                webSearch: true
            )
            let suggestion: SuggestionEnvelope
            do {
                suggestion = try await StructuredOutput.run(
                    request, via: plan.client, as: SuggestionEnvelope.self)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // One item failing must not veto the others (never-fail-
                // silently: counted, logged in plain words, job continues).
                let reason = InvoiceExtractionPipeline.userCopy(for: error)
                Self.log.warning(
                    "lookup failed for item \(item.id.uuidString, privacy: .public): \(reason, privacy: .public)"
                )
                await context.progress(done: index + 1, of: openItems.count, detail: item.title)
                continue
            }
            guard Self.isValid(suggestion, resolver: addressResolver) else {
                Self.log.warning(
                    "lookup suggestion refused for item \(item.id.uuidString, privacy: .public): possible injection or unsafe value"
                )
                await context.progress(
                    done: index + 1, of: openItems.count, detail: ManualCopy.unsafeWebSuggestion
                )
                continue
            }
            let months = suggestion.interval?.months
            let hours = suggestion.interval?.hours
            let calendar = ManualLearningPipeline.validCalendarMonth(suggestion.interval?.calendarMonth)
            let hasTrigger = months != nil || hours != nil || calendar != nil
            // No source, no draft. A trigger without a URL is exactly the
            // hallucination shape FR-6 exists to stop.
            if hasTrigger, let url = suggestion.url, !url.isEmpty {
                let key = ManualLearningPipeline.normalizeQuote(item.title)
                if !existingWebKeys.contains(key) {
                    existingWebKeys.insert(key)
                    _ = try await deps.maintenance.insert(MaintenanceItem(
                        vesselId: vesselID,
                        systemId: item.systemId,
                        title: item.title,
                        detail: suggestion.note,
                        intervalMonths: months,
                        intervalHours: hours,
                        dueMonth: calendar,
                        basis: .web,
                        state: .needsReview,
                        provenance: Provenance(
                            documentId: nil,
                            page: nil,
                            quote: suggestion.note,
                            url: url,
                            sourceName: suggestion.sourceName
                        ),
                        enabled: true
                    ))
                    suggested += 1
                }
            }
            await context.progress(done: index + 1, of: openItems.count, detail: item.title)
        }
        Self.log.info(
            "scheduleLookup drafted \(suggested, privacy: .public) web suggestions for document \(payload.documentId.uuidString, privacy: .public)"
        )
    }
}

/// Decoded `schedule_suggestion` payload (tolerant: everything optional —
/// "no source found" is a legitimate shape).
public struct SuggestionEnvelope: Codable, Sendable, Equatable {
    public struct Interval: Codable, Sendable, Equatable {
        public var months: Int?
        public var hours: Double?
        public var calendarMonth: Int?
    }

    public var interval: Interval?
    public var url: String?
    public var sourceName: String?
    public var note: String?

    public init() {}
}

public enum ScheduleLookup {
    public static func jobHandler(_ pipeline: ScheduleLookupPipeline) -> JobQueue.JobHandler {
        { job, context in
            try await pipeline.run(job: job, context: context)
        }
    }
}
