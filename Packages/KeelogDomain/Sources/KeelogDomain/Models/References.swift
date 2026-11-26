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

    public init(
        id: UUID = UUID(),
        vesselId: UUID,
        documentId: UUID? = nil,
        partNumber: String? = nil,
        name: String? = nil,
        systemId: UUID? = nil,
        provenance: Provenance? = nil
    ) {
        self.id = id
        self.vesselId = vesselId
        self.documentId = documentId
        self.partNumber = partNumber
        self.name = name
        self.systemId = systemId
        self.provenance = provenance
    }

    enum CodingKeys: String, CodingKey {
        case id
        case vesselId
        case documentId
        case partNumber
        case name
        case systemId
        case provenance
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
