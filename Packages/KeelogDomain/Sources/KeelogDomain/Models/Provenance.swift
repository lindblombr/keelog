import Foundation

/// Provenance leaf payload stored in `work_items.provenance`,
/// `maintenance_items.provenance`, `parts_index.provenance` and
/// `documents.class_basis` (architecture §5), field names per JSON spec §4.b/§4.d:
/// `{documentId, page, quote}` plus optional `{url, sourceName}`.
///
/// Flag for later cards: the §5 DDL comment says `{doc,page,quote,bbox?}`;
/// the binding JSON spec (docs/05 §4) uses `documentId` and omits `bbox`.
/// JSON spec wins per WI-002 AC ("CodingKeys match JSON spec field names").
public struct Provenance: Codable, Sendable, Hashable {
    public var documentId: UUID?
    public var page: Int?
    public var quote: String?
    /// Web-sourced suggestions only (FR-6).
    public var url: String?
    public var sourceName: String?

    public init(
        documentId: UUID? = nil,
        page: Int? = nil,
        quote: String? = nil,
        url: String? = nil,
        sourceName: String? = nil
    ) {
        self.documentId = documentId
        self.page = page
        self.quote = quote
        self.url = url
        self.sourceName = sourceName
    }

    enum CodingKeys: String, CodingKey {
        case documentId
        case page
        case quote
        case url
        case sourceName
    }
}

/// `task_codes` table (architecture §5). PK is the code itself, not a UUID;
/// `Identifiable.id` is therefore the code string. The DDL column is `grp`
/// (not a JSON-spec entity); CodingKey keeps the DDL name so repositories
/// and the taxonomy seeder share it.
public struct TaskCode: Codable, Sendable, Identifiable, Hashable {
    public var code: String
    public var label: String
    public var group: String?
    /// Builtin taxonomy codes are protected; user-proposed codes are not.
    public var builtin: Bool

    public var id: String { code }

    public init(code: String, label: String, group: String? = nil, builtin: Bool = false) {
        self.code = code
        self.label = label
        self.group = group
        self.builtin = builtin
    }

    enum CodingKeys: String, CodingKey {
        case code
        case label
        case group = "grp"
        case builtin
    }
}
