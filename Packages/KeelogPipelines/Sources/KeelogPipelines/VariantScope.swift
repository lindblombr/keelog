import Foundation
import KeelogAI
import KeelogDomain
import os

/// The Learn sheet's coverage probe (multi-product manuals): one cheap,
/// bounded call over the manual's OPENING pages only, answering
/// `variant_scope` — "does this document cover several products (engine /
/// drive / boat variants) rather than exactly the reader's?" The App-side
/// view-model owns the decision flow (ask the owner, persist the choice on
/// `documents.variant_scope`, put it in the job payload); this type is the
/// mechanical part: preview text, request, tolerant answer, timeout.
///
/// Failure posture (hard rule): a missing helper, transport failure,
/// timeout or unparseable answer is NOT an error — `check` answers `nil`
/// and learning proceeds unscoped. The probe must never block a learn.
public enum VariantScopeProbe {
    /// The answer, normalized. Missing fields decode to defaults and
    /// wrong-typed fields are dropped rather than throwing, so a
    /// half-shaped reply never costs a repair conversation — and a garbage
    /// reply still settles as "unscoped", never as a failure.
    public struct Answer: Codable, Sendable, Equatable {
        public var multiVariant: Bool
        public var variants: [String]

        public init(multiVariant: Bool, variants: [String]) {
            self.multiVariant = multiVariant
            self.variants = Self.normalizeVariants(variants)
        }

        enum CodingKeys: String, CodingKey {
            case multiVariant, variants
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // A field that won't coerce reads as "absent", not "throw".
            multiVariant = ((try? container.decodeIfPresent(Bool.self, forKey: .multiVariant)) ?? nil) ?? false
            let raw = (try? container.decodeIfPresent([String].self, forKey: .variants)) ?? nil ?? []
            variants = Self.normalizeVariants(raw)
        }

        /// Trim, drop blanks, de-dupe case-insensitively, keep order.
        static func normalizeVariants(_ raw: [String]) -> [String] {
            var seen = Set<String>()
            var out: [String] = []
            for name in raw {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !seen.contains(trimmed.lowercased()) else { continue }
                seen.insert(trimmed.lowercased())
                out.append(trimmed)
            }
            return out
        }

        /// Multi-product with at least two usable names — the state in
        /// which asking the owner is actually possible.
        public var needsOwnerChoice: Bool { multiVariant && variants.count >= 2 }
    }

    /// Preview bounds: first pages only, ~4000 words — a coverage
    /// question is answerable from the cover/foreword, and the probe must
    /// stay cheap and quick.
    public static let previewPageLimit = 8
    public static let previewWordLimit = 4000

    /// Provider response grace. Past this the sheet stops waiting and
    /// learns unscoped; a late answer is dropped, not awaited.
    public static let defaultTimeout: TimeInterval = 45

    private static let log = Logger(subsystem: "com.keelog.app", category: "learn")

    /// "Page N:" blocks for the first `previewPageLimit` pages, truncated
    /// to `previewWordLimit` words (the whole probe input, reused from
    /// `DocReading`'s own page text).
    public static func preview(
        pages: [DocReading.ReadPage],
        pageLimit: Int = previewPageLimit,
        wordLimit: Int = previewWordLimit
    ) -> String {
        var out: [String] = []
        var words = 0
        for page in pages.prefix(max(0, pageLimit)) {
            guard !page.text.isEmpty else { continue }
            var pieces: [String] = []
            for word in page.text.split(whereSeparator: \.isWhitespace) {
                if words >= wordLimit { break }
                pieces.append(String(word))
                words += 1
            }
            if !pieces.isEmpty {
                out.append("Page \(page.pageNumber): \(pieces.joined(separator: " "))")
            }
            if words >= wordLimit { break }
        }
        return out.joined(separator: "\n\n")
    }

    public static func request(
        vessel: Vessel?, filename: String, preview: String
    ) -> ChatRequest {
        ChatRequest(
            system: ManualPrompts.scopeSystemPrompt(
                vesselName: vessel?.name, make: vessel?.make, model: vessel?.model,
                filename: filename
            ),
            messages: [ChatMessage(
                role: .user,
                text: ManualPrompts.scopeUserInstruction(filename: filename, preview: preview)
            )],
            schema: VariantScopeSchema.schema,
            maxTokens: 320
        )
    }

    /// Run the probe with a hard grace period. ANY failure (including the
    /// §12 repair retry exhausting against a garbage answer, and the
    /// repair round itself finding no fixture / timing out) answers `nil`:
    /// "no answer" — the caller proceeds unscoped, silently.
    public static func check(
        client: any ProviderClient,
        request: ChatRequest,
        timeout: TimeInterval = defaultTimeout
    ) async -> Answer? {
        let answer: Answer? = await withTaskGroup(of: Answer?.self) { group in
            group.addTask {
                try? await StructuredOutput.run(request, via: client, as: Answer.self)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(1, timeout) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        if answer == nil {
            Self.log.info("coverage check answered nothing for \"\(filenameHint(of: request), privacy: .public)\" — learning covers the whole manual")
        }
        return answer
    }

    static func filenameHint(of request: ChatRequest) -> String {
        // The user message starts with `Document: <filename>`; the hint is
        // for the log line only and never carries file contents.
        guard let first = request.messages.first?.text else { return "?" }
        guard first.hasPrefix("Document: ") else { return "?" }
        let rest = first.dropFirst("Document: ".count)
        let name = rest.prefix { $0 != "\n" }.prefix(80)
        return name.isEmpty ? "?" : String(name)
    }
}
