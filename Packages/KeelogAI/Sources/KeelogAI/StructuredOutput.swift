import Foundation

/// Structured-output handling per architecture §12 (L9 hardened):
/// strip code fences → normalize bare-array vs `{"items":[…]}` (both
/// accepted) → decode against the schema type → invariant hooks → on *any*
/// failure: exactly one repair retry (doubled `maxTokens`, stricter
/// instruction appended) → then a hard error with the raw payload attached.
/// Truncation (`finishReason == .length`) is a hard error — never partial
/// results (docs/01 L9, docs/02 §6).
public enum StructuredOutput {
    /// Text appended to the system prompt for the repair attempt (§12
    /// "stricter instruction").
    public static let repairInstruction =
        " Previous output was truncated or unreadable. Output ONLY the complete JSON document — no prose, no markdown fences, every array fully written out."

    // MARK: - Tolerant extraction (no salvage of *content*, only of wrapper)

    /// Removes ```json … ``` / ``` … ``` fences around the payload.
    public static func stripFences(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("```") else { return t }
        // Drop opening fence + optional language tag line.
        if let newline = t.firstIndex(of: "\n") {
            t = String(t[t.index(after: newline)...])
        }
        if t.hasSuffix("```") {
            t = String(t.dropLast(3))
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extracts the first balanced JSON object/array from `text` (tolerates
    /// leading/trailing prose wrappers — a wrapper is noise, missing content
    /// is still a hard failure downstream). Returns nil when no JSON present.
    public static func extractJSONFragment(from text: String) -> String? {
        let stripped = stripFences(text)
        guard let start = stripped.firstIndex(where: { $0 == "{" || $0 == "[" }) else {
            return nil
        }
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < stripped.endIndex {
            let ch = stripped[index]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else {
                switch ch {
                case "\"": inString = true
                case "{", "[": depth += 1
                case "}", "]":
                    depth -= 1
                    if depth == 0 {
                        return String(stripped[start...index])
                    }
                    if depth < 0 { return nil } // closed something we never opened
                default: break
                }
            }
            index = stripped.index(after: index)
        }
        return nil // unbalanced → truncated payload; caller hard-fails
    }

    /// Tolerant text → JSONValue (fences + prose wrappers removed).
    public static func jsonValue(from text: String) -> JSONValue? {
        guard let fragment = extractJSONFragment(from: text) else { return nil }
        return try? JSONValue.decode(fragment)
    }

    /// L9 normalization: both a bare array `[..]` and the wrapped object
    /// `{"items":[..]}` are accepted for list payloads.
    public static func normalize(_ value: JSONValue, itemsKey: String?) -> JSONValue {
        guard let itemsKey else { return value }
        switch value {
        case .array:
            return .object([itemsKey: value])
        case .object(let o) where o.count == 1 && o[itemsKey] != nil:
            return o[itemsKey]!
        default:
            return value
        }
    }

    /// Decode a model response (text or already-structured json) into `T`.
    /// `itemsKey` enables the bare-array/`{items:[]}` normalization for list
    /// payloads (nil when the schema's root is a plain object consumed
    /// as-is). Throws `.provider(.truncated)` on `.length` and
    /// `.unparseable(raw)` on any extraction/decode failure.
    public static func decode<T: Decodable>(
        text: String,
        json: JSONValue?,
        finishReason: FinishReason,
        as type: T.Type,
        itemsKey: String? = nil,
        invariants: (@Sendable (T) throws -> Void)? = nil
    ) throws -> T {
        // Truncation is a hard error even when partial JSON parsed (L9).
        if finishReason == .length {
            throw KeelogError.provider(.truncated(raw: text))
        }
        let fragment = extractJSONFragment(from: text)
        if let json {
            return try decodeValue(
                json, text: text, as: type, itemsKey: itemsKey, invariants: invariants)
        }
        if let fragment, let value = try? JSONValue.decode(fragment) {
            return try decodeValue(
                value, text: text, as: type, itemsKey: itemsKey, invariants: invariants)
        }
        // JSON started but never balanced ⇒ cut off mid-stream (§12).
        if fragment != nil || text.contains("{") || text.contains("[") {
            throw KeelogError.provider(.truncated(raw: text))
        }
        // No JSON anywhere ⇒ refusal/gibberish class.
        throw KeelogError.unparseable(raw: text)
    }

    /// Decode a JSONValue into `T` trying direct first, then normalized
    /// (bare array ↔ `{"items":[…]}` both accepted, L9).
    private static func decodeValue<T: Decodable>(
        _ value: JSONValue,
        text: String,
        as type: T.Type,
        itemsKey: String?,
        invariants: (@Sendable (T) throws -> Void)?
    ) throws -> T {
        var lastThrown: Error?
        for candidate in [value, normalize(value, itemsKey: itemsKey)] {
            do {
                let decoded: T
                if T.self == JSONValue.self {
                    // Generic pass-through: the JSON tree *is* the model.
                    decoded = candidate as! T
                } else {
                    decoded = try candidate.decoded(as: T.self)
                }
                try invariants?(decoded)
                return decoded
            } catch let e as KeelogError {
                lastThrown = e // invariant errors are the caller's — propagate
                if case .unparseable = e { continue }
                throw e
            } catch {
                lastThrown = error
            }
        }
        _ = lastThrown
        throw KeelogError.unparseable(raw: text)
    }

    /// Convenience decoding a ``ChatResponse`` directly.
    public static func decode<T: Decodable>(
        _ response: ChatResponse,
        as type: T.Type,
        itemsKey: String? = nil,
        invariants: (@Sendable (T) throws -> Void)? = nil
    ) throws -> T {
        try decode(
            text: response.text,
            json: response.json,
            finishReason: response.finishReason,
            as: type,
            itemsKey: itemsKey,
            invariants: invariants)
    }

    // MARK: - One-repair-retry policy (§12)

    /// Full §12 pipeline: `chat` → decode → on truncation/parse failure do
    /// ONE repair retry (doubled `maxTokens` + ``repairInstruction``) →
    /// decode again → still failing ⇒ rethrow the second failure with the
    /// raw payload attached (`.truncated` or `.unparseable`). Transport
    /// errors propagate untouched — they are the transport's own concern.
    /// Never returns a partially parsed result.
    public static func run<T: Decodable>(
        _ request: ChatRequest,
        via client: any ProviderClient,
        as type: T.Type,
        itemsKey: String? = nil,
        invariants: (@Sendable (T) throws -> Void)? = nil
    ) async throws -> T {
        let first = try await client.chat(request)
        do {
            return try decode(first, as: type, itemsKey: itemsKey, invariants: invariants)
        } catch let parseError {
            guard isRepairable(parseError) else { throw parseError }
            var repair = request
            repair.maxTokens = request.maxTokens * 2
            repair.system = (request.system ?? "") + repairInstruction
            let second = try await client.chat(repair)
            do {
                return try decode(second, as: type, itemsKey: itemsKey,
                                  invariants: invariants)
            } catch let secondError {
                if isRepairable(secondError) { throw secondError } // raw attached
                throw secondError
            }
        }
    }

    /// Truncation / unparseable get the single repair retry; everything else
    /// (transport, unauthorized, caller invariant throws) short-circuits.
    static func isRepairable(_ error: Error) -> Bool {
        guard let e = error as? KeelogError else { return false }
        switch e {
        case .unparseable: return true
        case .provider(.truncated): return true
        default: return false
        }
    }
}
