import Foundation

/// `parts_index` table (architecture §5) / partsIndex[] object (JSON spec §4.e).
public struct PartRef: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var vesselId: UUID
    public var documentId: UUID?
    public var partNumber: String?
    public var name: String?
    public var systemId: UUID?
    public var provenance: Provenance?

    /// Plain-language shelf label ("Engine", "Hull", "Electronics",
    /// "Batteries", …) for the Parts list (SchemaV5). Storage-local by
    /// design: deliberately absent from `CodingKeys` (the JSON
    /// interchange v1 stays byte-identical; v2 carries it) and from
    /// `==`/`hash` below (an export→import round trip drops it, and the
    /// imported copy must still count as the same part for matching).
    public var category: String?

    /// Plain-language description of the part (SchemaV6). Owner-facing
    /// text: the reader writes it only into `notesDraft` as a suggestion;
    /// `notes` holds what the owner accepted. Storage-local by design:
    /// absent from `CodingKeys` (the JSON interchange v1 stays
    /// byte-identical) and from `==`/`hash` below, exactly like
    /// `category` above.
    public var notes: String?
    /// Suggested description awaiting the owner's Accept/Discard tap
    /// (SchemaV6). Never displayed as fact — storage-local like the rest.
    public var notesDraft: String?
    /// JSON array of curated web offers `[{retailer,title,price?,
    /// availability?,url?}]` the reader found (SchemaV6). Storage-local
    /// like the rest; always shown with the "can't verify" stamp.
    public var offersJSON: String?
    /// When `offersJSON` was last refreshed (SchemaV6). Storage-local.
    public var offersAt: Date?
    /// What this part fits, in the owner's own words — the Learn-sheet
    /// variant label ("4.3 MPI"), or the manual's own name, joined with
    /// the boat's make/model when the row carries one (SchemaV7). Only
    /// ever composed from text the owner already has; never invented.
    /// Storage-local by design: absent from `CodingKeys` (the JSON
    /// interchange v1 stays byte-identical) and from `==`/`hash` below,
    /// exactly like `category` above.
    public var fitment: String?
    /// The exploded-view group/section title this part was listed under
    /// in its manual ("Group 1 — Cylinder and Crank Case Group"); a
    /// shelf address for the part, not a part of its own (SchemaV7).
    /// Storage-local like the rest.
    public var partsGroup: String?

    public init(
        id: UUID = UUID(),
        vesselId: UUID,
        documentId: UUID? = nil,
        partNumber: String? = nil,
        name: String? = nil,
        systemId: UUID? = nil,
        provenance: Provenance? = nil,
        category: String? = nil,
        notes: String? = nil,
        notesDraft: String? = nil,
        offersJSON: String? = nil,
        offersAt: Date? = nil,
        fitment: String? = nil,
        partsGroup: String? = nil
    ) {
        self.id = id
        self.vesselId = vesselId
        self.documentId = documentId
        self.partNumber = partNumber
        self.name = name
        self.systemId = systemId
        self.provenance = provenance
        self.category = category
        self.notes = notes
        self.notesDraft = notesDraft
        self.offersJSON = offersJSON
        self.offersAt = offersAt
        self.fitment = fitment
        self.partsGroup = partsGroup
    }

    enum CodingKeys: String, CodingKey {
        case id
        case vesselId
        case documentId
        case partNumber
        case name
        case systemId
        case provenance
        // `category`, `notes`, `notesDraft`, `offersJSON`, `offersAt`,
        // `fitment` and `partsGroup` intentionally NOT here — see the
        // property comments: the JSON interchange v1 bytes must stay
        // stable, and an export→import round trip drops these
        // storage-local fields.
    }

    /// Equality/hash ignore `category`, `notes`, `notesDraft`,
    /// `offersJSON`, `offersAt`, `fitment` and `partsGroup` for the
    /// interchange-round-trip reason above (the imported copy must still
    /// count as the same part).
    public static func == (lhs: PartRef, rhs: PartRef) -> Bool {
        lhs.id == rhs.id && lhs.vesselId == rhs.vesselId
            && lhs.documentId == rhs.documentId
            && lhs.partNumber == rhs.partNumber && lhs.name == rhs.name
            && lhs.systemId == rhs.systemId && lhs.provenance == rhs.provenance
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(vesselId)
        hasher.combine(documentId)
        hasher.combine(partNumber)
        hasher.combine(name)
        hasher.combine(systemId)
        hasher.combine(provenance)
    }
}

/// `matches` table (architecture §5) / matches[] object (JSON spec §4.f).
public struct WorkMatch: Codable, Sendable, Identifiable, Hashable {
    /// `matches.method` — deterministic methods first (architecture §9).
    public enum Method: String, Codable, Sendable, CaseIterable {
        case partNumber
        case taxonomy
        case model
        case user
    }

    public var id: UUID
    public var maintenanceItemId: UUID
    public var workItemId: UUID
    public var method: Method
    public var score: Double
    /// Model-assist can never set this (type-enforced writer split, §9).
    public var confirmed: Bool

    public init(
        id: UUID = UUID(),
        maintenanceItemId: UUID,
        workItemId: UUID,
        method: Method,
        score: Double,
        confirmed: Bool = false
    ) {
        self.id = id
        self.maintenanceItemId = maintenanceItemId
        self.workItemId = workItemId
        self.method = method
        self.score = score
        self.confirmed = confirmed
    }

    enum CodingKeys: String, CodingKey {
        case id
        case maintenanceItemId
        case workItemId
        case method
        case score
        case confirmed
    }
}

/// `jobs` table (architecture §5, §11). "Record" suffix avoids clashing with
/// Swift Concurrency `Job` vocabulary; wire/DB name stays `jobs`.
public struct JobRecord: Codable, Sendable, Identifiable, Hashable {
    /// `jobs.kind`
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case invoiceExtract
        case manualLearn
        case scheduleLookup
        /// Low-priority "suggest a part description" run (SchemaV6 wave):
        /// one web-checked paragraph written to `parts_index.notes_draft`
        /// only — never to `notes` (suggested, not adopted).
        case partEnrich
    }

    /// `jobs.state`
    public enum State: String, Codable, Sendable, CaseIterable {
        case queued
        case running
        case paused
        case done
        case failed
        case cancelled
    }

    public var id: UUID
    public var vesselId: UUID?
    public var kind: Kind
    public var state: State
    public var progressDone: Int
    public var progressTotal: Int
    public var detail: String?
    public var error: String?
    /// Job params JSON (payload contract per pipeline card).
    public var payload: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        vesselId: UUID? = nil,
        kind: Kind,
        state: State = .queued,
        progressDone: Int = 0,
        progressTotal: Int = 0,
        detail: String? = nil,
        error: String? = nil,
        payload: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.vesselId = vesselId
        self.kind = kind
        self.state = state
        self.progressDone = progressDone
        self.progressTotal = progressTotal
        self.detail = detail
        self.error = error
        self.payload = payload
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Terminal states never resume (architecture §11 idempotency rule).
    public var isTerminal: Bool {
        switch state {
        case .done, .failed, .cancelled: return true
        case .queued, .running, .paused: return false
        }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case vesselId
        case kind
        case state
        case progressDone
        case progressTotal
        case detail
        case error
        case payload
        case createdAt
        case updatedAt
    }
}
