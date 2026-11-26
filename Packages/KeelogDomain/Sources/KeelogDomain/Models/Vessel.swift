import Foundation

/// `vessels` table (architecture §5) / vessel object (JSON spec §3).
/// Timestamps are `Date`; the persist layer formats ISO-8601 UTC (WI-002 card).
public struct Vessel: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public var make: String?
    public var model: String?
    public var year: Int?
    public var hullId: String?
    public var notes: String?
    public var archived: Bool
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        make: String? = nil,
        model: String? = nil,
        year: Int? = nil,
        hullId: String? = nil,
        notes: String? = nil,
        archived: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.make = make
        self.model = model
        self.year = year
        self.hullId = hullId
        self.notes = notes
        self.archived = archived
        self.createdAt = createdAt
    }

    // CodingKeys pinned to JSON spec §3 field names (camelCase), per WI-002 AC.
    enum CodingKeys: String, CodingKey {
        case id
        case name
        case make
        case model
        case year
        case hullId
        case notes
        case archived
        case createdAt
    }
}

/// `systems` table (architecture §5) / systems[] object (JSON spec §3).
public struct SystemNode: Codable, Sendable, Identifiable, Hashable {
    /// `systems.kind` — raw values per JSON spec §3. NOTE: the DDL comment in
    /// architecture §5 spells this `drvetrain`; the binding JSON spec spells
    /// it `drivetrain`. JSON spec wins (flagged as a docs typo in WI-002 report).
    public enum SystemKind: String, Codable, Sendable, CaseIterable {
        case engine
        case genset
        case drivetrain
        case hull
        case electrical
        case fuel
        case steering
        case safety
        case other
    }

    public var id: UUID
    public var vesselId: UUID
    public var kind: SystemKind
    public var name: String
    public var sort: Int

    public init(
        id: UUID = UUID(),
        vesselId: UUID,
        kind: SystemKind,
        name: String,
        sort: Int = 0
    ) {
        self.id = id
        self.vesselId = vesselId
        self.kind = kind
        self.name = name
        self.sort = sort
    }

    enum CodingKeys: String, CodingKey {
        case id
        case vesselId
        case kind
        case name
        case sort
    }
}
