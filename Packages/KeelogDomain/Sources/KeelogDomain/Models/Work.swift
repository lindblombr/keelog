import Foundation

/// `work_items` table (architecture §5) / workItems[] object (JSON spec §4.b).
/// One logged line of work (or bookkeeping line, `isMaintenance == false`).
public struct WorkItem: Codable, Sendable, Identifiable, Hashable {
    /// `work_items.state` — see `Lifecycle` for allowed transitions.
    public enum State: String, Codable, Sendable, CaseIterable {
        case draft
        case needsReview
        case confirmed
        case rejected
        case excludedBookkeeping
        case pendingEstimate
    }

    /// `work_items.source`
    public enum Source: String, Codable, Sendable, CaseIterable {
        case extraction
        case manual
        case estimateConfirmed
    }

    public var id: UUID
    public var vesselId: UUID
    /// The row's PRIMARY system: the first associated one (display label,
    /// meter attachment and the JSON interchange all key on it). Extra
    /// systems a line also covers (an invoice that clubs both engines
    /// into one row) live in `additionalSystemIds`.
    public var systemId: UUID?
    /// SchemaV8: systems beyond `systemId` this line of work covers
    /// (`work_item_systems` join rows; the primary is NOT repeated
    /// here). Storage-local by design: deliberately absent from
    /// `CodingKeys` — the JSON interchange v1 does NOT carry it (v1
    /// files stay byte-identical, `systemId` keeps its v1 semantics),
    /// joins the v2 interchange together with the other storage-local
    /// fields (`PartRef.category`, parts notes/offers/fitment,
    /// `MaintenanceItem.snoozedUntil`), and equality/hash ignore it
    /// exactly like those fields.
    public var additionalSystemIds: [UUID] = []
    public var documentId: UUID?
    /// Date performed (`performed_on`, exported as YYYY-MM-DD).
    public var performedOn: Date
    public var description: String
    public var partNumber: String?
    public var qty: Double?
    public var unitCost: Double?
    public var lineCost: Double?
    public var taskCode: String?
    public var state: State
    public var isMaintenance: Bool
    public var source: Source
    public var provenance: Provenance?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        vesselId: UUID,
        systemId: UUID? = nil,
        additionalSystemIds: [UUID] = [],
        documentId: UUID? = nil,
        performedOn: Date,
        description: String,
        partNumber: String? = nil,
        qty: Double? = nil,
        unitCost: Double? = nil,
        lineCost: Double? = nil,
        taskCode: String? = nil,
        state: State,
        isMaintenance: Bool = true,
        source: Source,
        provenance: Provenance? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.vesselId = vesselId
        self.systemId = systemId
        self.additionalSystemIds = additionalSystemIds
        self.documentId = documentId
        self.performedOn = performedOn
        self.description = description
        self.partNumber = partNumber
        self.qty = qty
        self.unitCost = unitCost
        self.lineCost = lineCost
        self.taskCode = taskCode
        self.state = state
        self.isMaintenance = isMaintenance
        self.source = source
        self.provenance = provenance
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Every system this line touches: the primary first, then the extra
    /// associations (deduped — the primary is never counted twice).
    public var associatedSystemIds: [UUID] {
        var seen = Set<UUID>()
        return ([systemId] + additionalSystemIds).compactMap { id in
            guard let id, seen.insert(id).inserted else { return nil }
            return id
        }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case vesselId
        case systemId
        // `additionalSystemIds` intentionally NOT here — the JSON
        // interchange v1 stays byte-identical (see the property doc).
        case documentId
        case performedOn
        case description
        case partNumber
        case qty
        case unitCost
        case lineCost
        case taskCode
        case state
        case isMaintenance
        case source
        case provenance
        case createdAt
        case updatedAt
    }

    /// Equality/hash ignore `additionalSystemIds` for the same reason the
    /// JSON does: it is storage-local association state, not the logged
    /// line itself (mirrors `PartRef`).
    public static func == (lhs: WorkItem, rhs: WorkItem) -> Bool {
        lhs.id == rhs.id && lhs.vesselId == rhs.vesselId && lhs.systemId == rhs.systemId
            && lhs.documentId == rhs.documentId && lhs.performedOn == rhs.performedOn
            && lhs.description == rhs.description && lhs.partNumber == rhs.partNumber
            && lhs.qty == rhs.qty && lhs.unitCost == rhs.unitCost && lhs.lineCost == rhs.lineCost
            && lhs.taskCode == rhs.taskCode && lhs.state == rhs.state
            && lhs.isMaintenance == rhs.isMaintenance && lhs.source == rhs.source
            && lhs.provenance == rhs.provenance && lhs.createdAt == rhs.createdAt
            && lhs.updatedAt == rhs.updatedAt
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(vesselId)
        hasher.combine(systemId)
        hasher.combine(documentId)
        hasher.combine(performedOn)
        hasher.combine(description)
        hasher.combine(partNumber)
        hasher.combine(qty)
        hasher.combine(unitCost)
        hasher.combine(lineCost)
        hasher.combine(taskCode)
        hasher.combine(state)
        hasher.combine(isMaintenance)
        hasher.combine(source)
        hasher.combine(provenance)
        hasher.combine(createdAt)
        hasher.combine(updatedAt)
    }
}

/// `hour_entries` table (architecture §5) / hourEntries[] object (JSON spec §4.c).
public struct HourEntry: Codable, Sendable, Identifiable, Hashable {
    /// `hour_entries.source`
    public enum Source: String, Codable, Sendable, CaseIterable {
        case manual
        case extracted
    }

    public var id: UUID
    public var vesselId: UUID
    public var systemId: UUID
    /// SchemaV2 (WI-012 bundled ticket): the document an *extracted*
    /// reading came from (nullable FK `hour_entries.document_id`). The
    /// Hours view batches proposals by this link instead of parsing the
    /// provenance note; manual rows carry nil.
    public var documentId: UUID?
    public var hours: Double
    /// Date of the meter reading (`recorded_on`, exported as YYYY-MM-DD).
    public var recordedOn: Date
    public var source: Source
    public var note: String?
    /// Extracted readings stay unconfirmed until the user accepts (FR-5/L7).
    public var confirmed: Bool

    public init(
        id: UUID = UUID(),
        vesselId: UUID,
        systemId: UUID,
        documentId: UUID? = nil,
        hours: Double,
        recordedOn: Date,
        source: Source,
        note: String? = nil,
        confirmed: Bool = false
    ) {
        self.id = id
        self.vesselId = vesselId
        self.systemId = systemId
        self.documentId = documentId
        self.hours = hours
        self.recordedOn = recordedOn
        self.source = source
        self.note = note
        self.confirmed = confirmed
    }

    enum CodingKeys: String, CodingKey {
        case id
        case vesselId
        case systemId
        case documentId
        case hours
        case recordedOn
        case source
        case note
        case confirmed
    }
}

/// `maintenance_items` table (architecture §5) / maintenanceItems[] object
/// (JSON spec §4.d). Trigger fields are exposed as an `Interval` view via
/// `interval` — storage stays flat per the DDL.
public struct MaintenanceItem: Codable, Sendable, Identifiable, Hashable {
    /// `maintenance_items.basis` — where the schedule claim came from.
    public enum Basis: String, Codable, Sendable, CaseIterable {
        case manual
        case web
        case user
        case modelInferred
    }

    /// `maintenance_items.state` — 4-state lifecycle (no bookkeeping/estimate
    /// states; those are WorkItem-only, see `Lifecycle`).
    public enum State: String, Codable, Sendable, CaseIterable {
        case draft
        case needsReview
        case confirmed
        case rejected
    }

    public var id: UUID
    public var vesselId: UUID
    public var systemId: UUID?
    public var title: String
    public var detail: String?
    public var taskCode: String?
    public var partNumbers: [String]?
    public var intervalMonths: Int?
    public var intervalHours: Double?
    /// Calendar trigger month 1–12 (`due_month`).
    public var dueMonth: Int?
    public var warnDays: Int
    public var baselineDate: Date?
    public var baselineHours: Double?
    /// WI-013 "Snooze 30d": while `now < snoozedUntil` the status engine
    /// presents computed `due`/`overdue` as `upcoming` (a warn adjustment
    /// with a note, not a re-plan). Storage-local like `quoteVerified`:
    /// the JSON interchange §4.d does not carry it, so exports/goldens
    /// stay byte-identical (snoozes are device state, not vessel facts).
    public var snoozedUntil: Date?
    public var basis: Basis
    public var state: State
    public var provenance: Provenance?
    public var enabled: Bool

    public init(
        id: UUID = UUID(),
        vesselId: UUID,
        systemId: UUID? = nil,
        title: String,
        detail: String? = nil,
        taskCode: String? = nil,
        partNumbers: [String]? = nil,
        intervalMonths: Int? = nil,
        intervalHours: Double? = nil,
        dueMonth: Int? = nil,
        warnDays: Int = 30,
        baselineDate: Date? = nil,
        baselineHours: Double? = nil,
        snoozedUntil: Date? = nil,
        basis: Basis,
        state: State,
        provenance: Provenance? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.vesselId = vesselId
        self.systemId = systemId
        self.title = title
        self.detail = detail
        self.taskCode = taskCode
        self.partNumbers = partNumbers
        self.intervalMonths = intervalMonths
        self.intervalHours = intervalHours
        self.dueMonth = dueMonth
        self.warnDays = warnDays
        self.baselineDate = baselineDate
        self.baselineHours = baselineHours
        self.snoozedUntil = snoozedUntil
        self.basis = basis
        self.state = state
        self.provenance = provenance
        self.enabled = enabled
    }

    /// Trigger bundle over the flat DDL columns (WI-013 consumes these).
    public var interval: Interval {
        get {
            Interval(months: intervalMonths, hours: intervalHours, calendarMonth: dueMonth)
        }
        set {
            intervalMonths = newValue.months
            intervalHours = newValue.hours
            dueMonth = newValue.calendarMonth
        }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case vesselId
        case systemId
        case title
        case detail
        case taskCode
        case partNumbers
        case intervalMonths
        case intervalHours
        case dueMonth
        case warnDays
        case baselineDate
        case baselineHours
        case snoozedUntil
        case basis
        case state
        case provenance
        case enabled
    }
}
