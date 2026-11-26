import Foundation

/// JSON node tree with *ordered* object keys — the canonical-form writer for
/// docs/05 §1.
///
/// **Chosen ordered-key mechanism (WI-010 report):** `JSONEncoder` cannot
/// guarantee a custom key order (its keyed containers sort arbitrarily or
/// alphabetically with `.sortedKeys`), so interchange DTOs project into this
/// node tree and `CanonicalJSON.data(_:)` serializes it verbatim:
/// UTF-8, 2-space indent, LF line endings, one trailing newline, object keys
/// in emission order. Arrays are emitted in emission order (the Exporter
/// applies the §1 sort rules when it builds the tree).
indirect enum CanonicalNode: Sendable {
    case null
    case bool(Bool)
    /// Pre-formatted canonical number text (see `CanonicalNumber.text`).
    case number(String)
    case string(String)
    case array([CanonicalNode])
    case object([(key: String, value: CanonicalNode)])

    static let emptyArray: CanonicalNode = .array([])
}

/// Builder that preserves insertion order for `CanonicalNode.object`.
struct CanonicalObjectBuilder {
    private(set) var pairs: [(key: String, value: CanonicalNode)] = []

    mutating func put(_ key: String, _ node: CanonicalNode) {
        pairs.append((key, node))
    }

    /// Optional **string** fields export as explicit `null` when absent
    /// (docs/05 §1: "null for absent optional strings").
    mutating func putString(_ key: String, _ value: String?) {
        put(key, value.map(CanonicalNode.string) ?? .null)
    }

    /// Optional **number** fields are *omitted entirely* when absent
    /// (docs/05 §1: "omitted for absent optional numbers").
    mutating func putNumber(_ key: String, _ value: Double?, decimals: Int? = nil) {
        if let value { put(key, .number(CanonicalNumber.text(value, decimals: decimals))) }
    }

    mutating func putInt(_ key: String, _ value: Int?) {
        if let value { put(key, .number(String(value))) }
    }

    mutating func putBool(_ key: String, _ value: Bool) {
        put(key, .bool(value))
    }

    mutating func putArray(_ key: String, _ nodes: [CanonicalNode]) {
        put(key, nodes.isEmpty ? .emptyArray : .array(nodes))
    }

    var node: CanonicalNode { .object(pairs) }
}

/// Canonical number rendering (docs/05 §1: "no trailing zeros; costs rounded
/// to 2 decimals; hours to 1 decimal").
enum CanonicalNumber {
    /// - Parameter decimals: when set, the value is rounded to that many
    ///   fraction digits first (costs → 2, hours → 1). Rounding is
    ///   round-half-to-even (Swift's default `.rounded()`), which the spec
    ///   leaves unspecified.
    ///
    /// Integral values (after rounding) render without a fraction ("237");
    /// other values use Swift's shortest round-trip representation, which
    /// never carries trailing zeros ("-0" collapses to "0" via the integral
    /// branch). Non-finite input degrades to "0" — the DDL cannot produce
    /// NaN/inf through the repos.
    static func text(_ value: Double, decimals: Int? = nil) -> String {
        guard value.isFinite else { return "0" }
        var v = value
        if let decimals {
            let factor = pow(10.0, Double(decimals))
            v = (v * factor).rounded() / factor
        }
        if v == v.rounded(), abs(v) < 1_000_000_000_000_000 {
            // Int64(-0.0) == 0, so "-0" cannot leak out.
            return String(Int64(v))
        }
        return String(v)
    }
}

/// Canonical serializer. Output is fully deterministic: the same node tree
/// always produces identical bytes (the two-successful-exports sha256 rule).
enum CanonicalJSON {
    static func data(_ root: CanonicalNode) -> Data {
        var out = ""
        write(root, depth: 0, into: &out)
        out += "\n" // §1: trailing newline
        return Data(out.utf8)
    }

    private static func pad(_ depth: Int) -> String {
        String(repeating: "  ", count: depth) // §1: 2-space indent
    }

    private static func write(_ node: CanonicalNode, depth: Int, into out: inout String) {
        switch node {
        case .null:
            out += "null"
        case let .bool(value):
            out += value ? "true" : "false"
        case let .number(text):
            out += text
        case let .string(value):
            out += quote(value)
        case let .array(elements):
            if elements.isEmpty {
                out += "[]"
                return
            }
            out += "[\n"
            for (index, element) in elements.enumerated() {
                if index > 0 { out += ",\n" }
                out += pad(depth + 1)
                write(element, depth: depth + 1, into: &out)
            }
            out += "\n" + pad(depth) + "]"
        case let .object(pairs):
            if pairs.isEmpty {
                out += "{}"
                return
            }
            out += "{\n"
            for (index, pair) in pairs.enumerated() {
                if index > 0 { out += ",\n" }
                out += pad(depth + 1) + quote(pair.key) + ": "
                write(pair.value, depth: depth + 1, into: &out)
            }
            out += "\n" + pad(depth) + "}"
        }
    }

    /// JSON string escaping: mandatory escapes only; printable non-ASCII is
    /// emitted raw (the container is UTF-8 per §1).
    static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }
}

/// Minimal recursive JSON value used for the `documents[].extraction` subtree
/// (docs/05 §4.a: "raw model payload") whose internal shape is *not* spec'd.
/// Codable so it rides the DTO decode path unchanged; canonical export sorts
/// its object keys lexicographically, which is what makes round-trip
/// byte-stability hold for arbitrary payloads (spec §1 pins order only for
/// the fields it lists).
indirect enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "value is not valid JSON"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    /// Parse a stored JSON blob text (`documents.raw_extraction`). `nil` when
    /// the text is not valid JSON at all (e.g. a raw failed-model-output dump,
    /// docs/02 §12c dual meaning) — the exporter then emits `extraction: null`.
    static func parse(_ text: String) -> JSONValue? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// Compact storage text (leaf-payload blob in `documents.raw_extraction`).
    func storedText() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Canonical node: keys sorted lexicographically at every level; numbers
    /// rendered through `CanonicalNumber` (integral values without fraction).
    func canonicalNode() -> CanonicalNode {
        switch self {
        case .null: .null
        case let .bool(value): .bool(value)
        case let .number(value): .number(CanonicalNumber.text(value))
        case let .string(value): .string(value)
        case let .array(values): .array(values.map { $0.canonicalNode() })
        case let .object(entries):
            .object(
                entries.keys.sorted().map { key in
                    (key: key, value: entries[key]!.canonicalNode())
                }
            )
        }
    }
}
