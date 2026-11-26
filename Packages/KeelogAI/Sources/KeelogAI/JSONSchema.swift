import Foundation

/// A named JSON Schema shared by both wires (arch §6: "Schema shared,
/// defined once in `KeelogAI/Schemas`"). Both adapters embed ``root``
/// verbatim — OpenAI as `response_format.json_schema.schema` (strict),
/// Anthropic as the forced tool's `input_schema`.
///
/// Authoring obeys OpenAI *strict mode* (arch §10): every declared property
/// is listed in `required`, `additionalProperties: false`, and optionality is
/// expressed as a nullable type union (`{"type":["null","string"]}`), never
/// as omission or `anyOf`. Anthropic's tool schemas accept the same shape.
public struct JSONSchema: Sendable, Equatable, Codable {
    /// Wire-safe identifier (`[a-z0-9_-]`, ≤64 chars): OpenAI json_schema
    /// name *and* the Anthropic forced-tool name.
    public var name: String
    public var description: String
    public var root: JSONValue

    public init(name: String, description: String = "", root: JSONValue) {
        self.name = name
        self.description = description
        self.root = root
    }
}

/// Minimal schema builder (WI-006 card): object/array/enum/number/string +
/// required + nullable. Every helper returns a plain ``JSONValue`` schema
/// node so schemas compose and serialize byte-deterministically.
public enum Schema {
    public static func string(_ description: String? = nil) -> JSONValue {
        node(type: "string", description: description)
    }

    public static func integer(_ description: String? = nil) -> JSONValue {
        node(type: "integer", description: description)
    }

    public static func number(_ description: String? = nil) -> JSONValue {
        node(type: "number", description: description)
    }

    public static func boolean(_ description: String? = nil) -> JSONValue {
        node(type: "boolean", description: description)
    }

    public static func enumerated(
        _ values: [String],
        _ description: String? = nil
    ) -> JSONValue {
        var n: [String: JSONValue] = ["enum": .array(values.map { .string($0) })]
        if let description { n["description"] = .string(description) }
        return .object(n)
    }

    public static func array(of element: JSONValue, _ description: String? = nil) -> JSONValue {
        var n: [String: JSONValue] = ["type": "array", "items": element]
        if let description { n["description"] = .string(description) }
        return .object(n)
    }

    /// Strict object: properties are emitted in declaration order,
    /// `required` lists **all** property names sorted, and
    /// `additionalProperties` is false. Author optional fields by passing
    /// ``nullable(_:)`` nodes, never by leaving a property out.
    public static func object(
        _ properties: [(key: String, value: JSONValue)],
        description: String? = nil
    ) -> JSONValue {
        var n: [String: JSONValue] = [
            "type": "object",
            "properties": .object(
                Dictionary(properties.map { ($0.key, $0.value) },
                           uniquingKeysWith: { first, _ in first })),
            "required": .array(properties.map(\.key).sorted().map { .string($0) }),
            "additionalProperties": .bool(false),
        ]
        if let description { n["description"] = .string(description) }
        return .object(n)
    }

    /// Marks a field optional under strict mode. Scalars and arrays become
    /// `{"type":["null","<t>"]}`; enums become `{"type":["null","string"],
    /// "enum":[…,null]}` (null joins the enum). `anyOf` survives only for
    /// untyped exotic nodes — OpenAI strict mode rejects `anyOf`, so the
    /// shared schemas use only the two clean forms.
    public static func nullable(_ node: JSONValue) -> JSONValue {
        guard case .object(var n) = node else {
            return .object(["anyOf": .array([node, ["type": "null"]])])
        }
        if n["anyOf"] == nil, let enumValues = n["enum"]?.arrayValue {
            // Enum optionality: null joins the enum, type becomes a union.
            var values = enumValues
            values.append(.null)
            n["enum"] = .array(values)
            n["type"] = .array(["null", "string"])
            return .object(n)
        }
        if case .string(let t) = n["type"], n["enum"] == nil, n["anyOf"] == nil {
            n["type"] = .array(["null", .string(t)])
            return .object(n)
        }
        return .object(["anyOf": .array([.object(n), ["type": "null"]])])
    }

    private static func node(type: String, description: String?) -> JSONValue {
        var n: [String: JSONValue] = ["type": .string(type)]
        if let description { n["description"] = .string(description) }
        return .object(n)
    }
}
