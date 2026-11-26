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
    /// WI-012 quote-verification flag: false records an extraction quote
    /// that could NOT be located in the source text at insertion time
    /// (FR-6 AC). nil = never checked (user-authored rows, pre-WI-012 data).
    /// Stored-column-local: like `classBasis`, the JSON interchange spec
    /// §4 does not carry it, so a file round trip drops the flag.
    public var quoteVerified: Bool?

    public init(
        documentId: UUID? = nil,
        page: Int? = nil,
        quote: String? = nil,
        url: String? = nil,
        sourceName: String? = nil,
        quoteVerified: Bool? = nil
    ) {
        self.documentId = documentId
        self.page = page
        self.quote = quote
        self.url = url
        self.sourceName = sourceName
        self.quoteVerified = quoteVerified
    }

    enum CodingKeys: String, CodingKey {
        case documentId
        case page
        case quote
        case url
        case sourceName
        case quoteVerified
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
