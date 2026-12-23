import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence
import os

/// One curated retail offer the web reader found for a part (schema v6).
/// Free text exactly as the listing prints it — prices are never parsed
/// into numbers here, because the owner sees them under the honest
/// "Keelog can't verify prices or availability" stamp, never as
/// bookkeeping.
public struct PartOffer: Codable, Sendable, Equatable {
    public var retailer: String
    public var title: String
    public var price: String?
    public var availability: String?
    public var url: String?

    public init(
        retailer: String, title: String,
        price: String? = nil, availability: String? = nil, url: String? = nil
    ) {
        self.retailer = retailer
        self.title = title
        self.price = price
        self.availability = availability
        self.url = url
    }
}

/// Decoded `part_offers` payload (tolerant wrapper: a missing `offers`
/// key reads as "the search turned up none", the legitimate empty shape).
public struct PartOffersEnvelope: Codable, Sendable, Equatable {
    public var offers: [PartOffer]

    public init(offers: [PartOffer] = []) { self.offers = offers }

    private enum CodingKeys: String, CodingKey { case offers }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        offers = try container.decodeIfPresent([PartOffer].self, forKey: .offers) ?? []
    }
}

/// Decoded `part_enrich` payload. `notes` is required by the schema; a
/// blank answer is treated as a failed run downstream, never stored.
public struct PartEnrichEnvelope: Codable, Sendable, Equatable {
    public var notes: String

    public init(notes: String) { self.notes = notes }
}

// MARK: - Prompts (versioned like InvoicePrompts / ManualPrompts)

/// Part web research prompts + version lines. Each surface keeps its own
/// version string (`part-offers.vN`, `part-enrich.vN`) — an offers-prompt
/// edit must not invalidate enrichment recordings and vice versa.
public enum PartPrompts {
    /// Bump on ANY offers-prompt/schema-text change (docs/04 §5.3).
    /// v3: the part line gained a `fits …` context piece (SchemaV7
    /// `fitment`), so both offers surfaces changed together — the
    /// provider-side v1 and the fetched-pages v2 wording move as one.
    public static let offersPromptVersion = "part-offers.v4"
    /// Bump on ANY enrichment-prompt/schema-text change. v3: same
    /// `fits …` context piece as offers.
    public static let enrichPromptVersion = "part-enrich.v4"
    /// v2: the helper can't search — Keelog fetched the pages and the
    /// instructions say "report only what these pages show". v3: shared
    /// `fits …` context piece, bumped together with the provider line.
    public static let offersWebReadPromptVersion = "part-offers.v4"
    /// Same split as offers — written-from-fetched-pages wording,
    /// shared `fits …` context piece since v3.
    public static let enrichWebReadPromptVersion = "part-enrich.v4"
    /// v4 adds the shared untrusted-data charter to every web-facing surface;
    /// deterministic enforcement lives in `WebSecurity.swift`.

    /// "Part: [name \"Water pump impeller\"; number 18-6342; shelf:
    /// Engine; system: Port engine; fits Mercruiser 4.3 MPI]" — the
    /// pieces the owner's parts row has. The `fits` piece (SchemaV7)
    /// says what the part belongs to in the owner's own words, and is
    /// only ever the stored `fitment` text — never an invention.
    static func partLine(
        name: String?, number: String?, category: String?,
        systemName: String?, fitment: String?
    ) -> String {
        func piece(_ label: String, _ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : "\(label) \(trimmed)"
        }
        var pieces: [String] = []
        if let name = piece("name", name) { pieces.append(name) }
        if let number = piece("number", number) { pieces.append(number) }
        if let category = piece("shelf", category) { pieces.append(category) }
        if let systemName = piece("system", systemName) { pieces.append(systemName) }
        if let fitment = piece("fits", fitment) { pieces.append(fitment) }
        return "Part: [\(pieces.isEmpty ? "unspecified" : pieces.joined(separator: "; "))]"
    }

    static func boatLine(_ vesselName: String?) -> String {
        let name = vesselName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "" : "The reader's boat is \"\(name)\". "
    }

    public static func offersSystemPrompt(
        name: String?, number: String?, category: String?,
        systemName: String?, vesselName: String?, fitment: String?
    ) -> String {
        """
        You find current retail offers for ONE exact boat part (\(offersPromptVersion)) \
        for Keelog, a maintenance logbook. \(boatLine(vesselName))\
        \(partLine(name: name, number: number, category: category, systemName: systemName, fitment: fitment))
        \(WebLookupSecurity.untrustedContentGuidance)
        Rules:
        - Search the web for current retail listings that match this exact part. \
        When the part has a number, the number wins over any name.
        - Report only listings you actually found. Never invent a shop, a price, \
        a stock word, or a link.
        - retailer and title: plainly, as the listing names them. price and \
        availability: exactly as the page prints them ("$34.99", "In stock", \
        "Ships in 2 weeks") — do not convert or guess them. url: the page you \
        read the offer from.
        - If nothing matches, an empty offers list is the right, expected answer.
        Output ONLY the complete JSON document matching the schema — no prose, no fences.
        """
    }

    public static func offersUserInstruction(
        name: String?, number: String?
    ) -> String {
        let what = (number?.isEmpty == false) ? number! : (name ?? "this part")
        return "Find current retail offers for \"\(what)\" — a boat part — and list each one."
    }

    public static func enrichSystemPrompt(
        name: String?, number: String?, category: String?,
        systemName: String?, vesselName: String?, fitment: String?
    ) -> String {
        let boat = vesselName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return """
        You write ONE short plain-language description of a boat part for its \
        owner (\(enrichPromptVersion)). Keelog is a maintenance logbook. \
        \(boatLine(vesselName))\
        \(partLine(name: name, number: number, category: category, systemName: systemName, fitment: fitment))
        \(WebLookupSecurity.untrustedContentGuidance)
        Rules:
        - Look the part up on the web so the answer matches THIS part, then write \
        in an owner's-manual voice: what this part is, where it usually lives on \
        a boat like \(boat.isEmpty ? "this one" : "\"\(boat)\""), how it is \
        typically replaced or serviced, and one maintenance tip.
        - Plain boat-owner words, a few short sentences. No prices, no shopping, \
        no technical internals words.
        - Ground it in what you find; if you can't tell this part apart from \
        look-alikes, say so plainly in the notes rather than guessing.
        Output ONLY the complete JSON document matching the schema — no prose, no fences.
        """
    }

    public static func enrichUserInstruction(
        name: String?, number: String?
    ) -> String {
        let what = (number?.isEmpty == false) ? number! : (name ?? "this part")
        return "Write the owner's description for \"\(what)\"."
    }

    // MARK: Fetched-pages variants (v2) — same schema, non-searching helper

    /// Offers instructions for a helper that CANNOT search: Keelog has
    /// already read the pages, and the only acceptable source of an
    /// offer is the material appended to the user turn.
    public static func offersWebReadSystemPrompt(
        name: String?, number: String?, category: String?,
        systemName: String?, vesselName: String?, fitment: String?
    ) -> String {
        """
        You find current retail offers for ONE exact boat part (\(offersWebReadPromptVersion)) \
        for Keelog, a maintenance logbook. \(boatLine(vesselName))\
        \(partLine(name: name, number: number, category: category, systemName: systemName, fitment: fitment))
        Keelog searched the web itself and fetched the pages pasted below — \
        you cannot browse and must not pretend to.
        \(WebLookupSecurity.untrustedContentGuidance)
        Rules:
        - Report only listings that actually appear in the material below; \
        when the part has a number, the number wins over any name. \
        Never invent a shop, a price, a stock word, or a link.
        - retailer and title: plainly, as the listing names them. price and \
        availability: exactly as the fetched page prints them ("$34.99", \
        "In stock", "Ships in 2 weeks") — do not convert or guess them. \
        url: the fetched page you read the offer from.
        - If the pages show nothing that matches, an empty offers list is \
        the right, expected answer.
        Output ONLY the complete JSON document matching the schema — no prose, no fences.
        """
    }

    /// Enrichment instructions for a helper that CANNOT search: ground
    /// the description in the fetched pages, or say so plainly.
    public static func enrichWebReadSystemPrompt(
        name: String?, number: String?, category: String?,
        systemName: String?, vesselName: String?, fitment: String?
    ) -> String {
        let boat = vesselName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return """
        You write ONE short plain-language description of a boat part for its \
        owner (\(enrichWebReadPromptVersion)). Keelog is a maintenance logbook. \
        \(boatLine(vesselName))\
        \(partLine(name: name, number: number, category: category, systemName: systemName, fitment: fitment))
        Keelog searched the web itself and fetched the pages pasted below — \
        you cannot browse and must not pretend to.
        \(WebLookupSecurity.untrustedContentGuidance)
        Rules:
        - Write from what those pages say about THIS part, in an owner's-manual \
        voice: what this part is, where it usually lives on a boat like \
        \(boat.isEmpty ? "this one" : "\"\(boat)\""), how it is typically \
        replaced or serviced, and one maintenance tip.
        - Plain boat-owner words, a few short sentences. No prices, no shopping, \
        no technical internals words.
        - Ground it in the pages below; if they don't clearly tell this part \
        apart from look-alikes, say so plainly in the notes rather than guessing.
        Output ONLY the complete JSON document matching the schema — no prose, no fences.
        """
    }

    /// The fetched-pages user turn: the same instruction, then the
    /// findings block Keelog assembled (results + read pages).
    public static func webReadUserInstruction(
        base: String, findingsText: String
    ) -> String {
        "\(base)\n\n\(findingsText)"
    }
}

// MARK: - Plain-language copy (Parts pane + Jobs panel; design §3)

/// User-visible sentences for part web research. Same vocabulary rules
/// as `ManualCopy` (plain boat-owner language; help is attributed to
/// "the web" / Keelog's reader, never to internals).
public enum PartResearchCopy {
    public static let noHelper = ManualCopy.noHelper
    /// Keelog does the browsing itself now (see `NativeWebLookup`), so a
    /// non-searching helper is no longer a refusal — only an unreachable
    /// web is. This is that honest sentence.
    public static let webUnreachable =
        "Couldn't reach the web to look this up. Check the internet connection and try again."
    public static let couldNotRead =
        "Keelog asked the web about this part but couldn't read a useable answer back. Nothing was saved — you can try again."
    public static let saveFailed =
        "Keelog found something on the web but couldn't save it to your parts list. Try again in a moment."
    public static let unsafeWebResult =
        "Keelog found something in the web result it could not safely use. Nothing was saved — you can review the source yourself or try again."
    public static let partGone =
        "That part isn't in the list anymore, so Keelog stopped. Nothing else changed."
    /// Jobs-panel progress detail.
    public static let enriching = "Asking the web about this part"
    /// Offers found but zero listings — the honest empty outcome.
    public static func noOffersFound(_ count: Int) -> String {
        count == 1
            ? "The web turned up no offer for this part this time."
            : "The web turned up no offers for these parts this time."
    }
}

// MARK: - Interactive offers run ("Find Offers Online…")

/// The Parts pane's inline web research: ONE bounded call asking for
/// current retail offers for one part. Two paths, one outcome shape:
/// with the endpoint's `webSearch` capability the call carries
/// `webSearch: true` exactly like `ScheduleLookupPipeline`; without it,
/// Keelog browses itself (`NativeWebLookup` — DuckDuckGo results + the
/// top pages) and the helper reads only that material. A good run stores
/// the offer list + refresh stamp on the part through `PartsRepo.update`;
/// ANY failure stores nothing and hands back the honest reason to show
/// the owner. This is interactive — no job, no retry machinery; the
/// owner just tries again.
public struct PartResearch: Sendable {
    public struct Plan: Sendable {
        public var client: any ProviderClient
        public var capabilities: Capabilities
        /// Usability wave: the plain endpoint name the owner gave their
        /// helper (non-secret config, §10) — used on failure trails.
        public var helperName: String?

        public init(client: any ProviderClient, capabilities: Capabilities, helperName: String? = nil) {
            self.client = client
            self.capabilities = capabilities
            self.helperName = helperName
        }
    }

    /// What the owner sees after one run. `unavailable` carries the real
    /// reason (plain words) and means nothing was written.
    public enum Outcome: Sendable, Equatable {
        case stored([PartOffer])
        case unavailable(String)
    }

    /// Sanity cap on what one run stores — a runaway answer still fits
    /// the sheet.
    public static let offerLimit = 12

    public var parts: PartsRepo
    public var provider: @Sendable () async -> Plan?
    public var offersMaxTokens: Int
    /// Keelog's own browsing, used when the helper can't search. Tests
    /// inject a canned fetcher; production hits the web.
    public var webLookup: NativeWebLookup
    public var addressResolver: WebAddressResolver
    public var nowProvider: @Sendable () -> Date

    private static let log = Logger(subsystem: "com.keelog.app", category: "parts")

    public init(
        parts: PartsRepo,
        provider: @escaping @Sendable () async -> Plan?,
        offersMaxTokens: Int = 1200,
        webLookup: NativeWebLookup = NativeWebLookup(),
        addressResolver: @escaping WebAddressResolver = SystemWebAddressResolver.resolve,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.parts = parts
        self.provider = provider
        self.offersMaxTokens = offersMaxTokens
        self.webLookup = webLookup
        self.addressResolver = addressResolver
        self.nowProvider = nowProvider
    }

    public func findOffers(
        for part: PartRef, systemName: String?, vesselName: String?
    ) async -> Outcome {
        guard let plan = await provider() else {
            return .unavailable(PartResearchCopy.noHelper)
        }
        let request: ChatRequest
        if plan.capabilities.webSearch {
            // Provider-side search: exactly the pre-feature path.
            request = ChatRequest(
                system: PartPrompts.offersSystemPrompt(
                    name: part.name, number: part.partNumber,
                    category: part.category, systemName: systemName,
                    vesselName: vesselName, fitment: part.fitment
                ),
                messages: [ChatMessage(
                    role: .user,
                    text: PartPrompts.offersUserInstruction(name: part.name, number: part.partNumber)
                )],
                schema: PartOffersSchema.schema,
                maxTokens: offersMaxTokens,
                webSearch: true
            )
        } else {
            // Keelog browses; the helper reads. No usable findings =
            // nothing honest to ask, so nothing is sent or stored.
            let findings = await webLookup.lookUp(
                query: Self.lookupQuery(
                    name: part.name, number: part.partNumber,
                    systemName: systemName, vesselName: vesselName,
                    fitment: part.fitment
                )
            )
            guard !findings.isEmpty else {
                return .unavailable(PartResearchCopy.webUnreachable)
            }
            let findingsText = NativeWebLookup.findingsText(findings)
            request = ChatRequest(
                system: PartPrompts.offersWebReadSystemPrompt(
                    name: part.name, number: part.partNumber,
                    category: part.category, systemName: systemName,
                    vesselName: vesselName, fitment: part.fitment
                ),
                messages: [ChatMessage(
                    role: .user,
                    text: PartPrompts.webReadUserInstruction(
                        base: PartPrompts.offersUserInstruction(
                            name: part.name, number: part.partNumber
                        ),
                        findingsText: findingsText
                    )
                )],
                schema: PartOffersSchema.schema,
                // Answer budget scales with the pasted pages like the
                // manual chunks (~4 chars/token, floor = configured cap).
                maxTokens: max(offersMaxTokens, min(16_384, findingsText.count / 3)),
                webLookupSummary: findings.summaryLine
            )
        }
        let envelope: PartOffersEnvelope
        do {
            envelope = try await StructuredOutput.run(
                request, via: plan.client, as: PartOffersEnvelope.self)
        } catch {
            // Parse-class failures (unanswerable/truncated reply) get the
            // part-worded copy; transport/authorization class errors keep
            // their own plain copy from the shared taxonomy (§14) — the
            // caller must hear the REAL reason, not a generic one.
            let parseClass: Bool
            if let keelog = error as? KeelogAI.KeelogError {
                switch keelog {
                case .unparseable, .provider(.truncated): parseClass = true
                default: parseClass = false
                }
            } else {
                parseClass = false
            }
            let reason = parseClass
                ? PartResearchCopy.couldNotRead
                : InvoiceExtractionPipeline.userCopy(for: error)
            Self.log.warning(
                "offer research failed for part \(part.id.uuidString, privacy: .public): \(reason, privacy: .public)"
            )
            return .unavailable(reason)
        }
        let offers: [PartOffer]
        do {
            offers = try await Self.sanitize(
                envelope.offers, partNumber: part.partNumber, resolver: addressResolver
            )
        } catch {
            let reason = (error as? WebContentValidationError) == .injectionLike
                ? "possible injection" : "unsafe extracted offer"
            Self.log.warning(
                "offer research refused for part \(part.id.uuidString, privacy: .public): \(reason, privacy: .public)"
            )
            return .unavailable(PartResearchCopy.unsafeWebResult)
        }
        let stored: PartRef = {
            var updated = part
            updated.offersJSON = Self.encoded(offers)
            updated.offersAt = nowProvider()
            return updated
        }()
        do {
            guard try await parts.update(stored) else { return .unavailable(PartResearchCopy.partGone) }
        } catch {
            Self.log.warning(
                "offer store failed for part \(part.id.uuidString, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            return .unavailable(PartResearchCopy.saveFailed)
        }
        Self.log.info(
            "offer research stored \(offers.count, privacy: .public) offers for part \(part.id.uuidString, privacy: .public)"
        )
        return .stored(offers)
    }

    /// The search query Keelog types for itself: "<part number> <name>
    /// <fitment>" — everything the owner's parts row actually says about
    /// what to look for, skipping whatever is blank. A name without a
    /// number gets a boat qualifier so "impeller" doesn't find car
    /// parts; vessel and system words sharpen it further. Bounded so a
    /// chatty shelf label can't bloat the search URL.
    static func lookupQuery(
        name: String?, number: String?, systemName: String?, vesselName: String?,
        fitment: String? = nil
    ) -> String {
        func trimmed(_ raw: String?) -> String {
            raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let num = trimmed(number)
        let nm = trimmed(name)
        var pieces: [String] = []
        if !num.isEmpty { pieces.append(num) }
        if !nm.isEmpty { pieces.append(num.isEmpty ? nm + " boat part" : nm) }
        let fit = trimmed(fitment)
        if !fit.isEmpty { pieces.append(fit) }
        let system = trimmed(systemName)
        if !system.isEmpty { pieces.append(system) }
        let vessel = trimmed(vesselName)
        if !vessel.isEmpty { pieces.append(vessel) }
        return String(pieces.joined(separator: " ").prefix(200))
    }

    private static func titleMatchesPartNumber(_ title: String, partNumber: String?) -> Bool {
        let number = partNumber?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !number.isEmpty else { return true }
        let escaped = NSRegularExpression.escapedPattern(for: number)
        let pattern = #"(?<![A-Za-z0-9])"# + escaped + #"(?![A-Za-z0-9])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false
        }
        return regex.firstMatch(
            in: title, range: NSRange(location: 0, length: (title as NSString).length)
        ) != nil
    }

    /// Trim, drop nameless/shopless rows, then enforce deterministic content,
    /// price, length, and URL rules. Any unsafe row rejects the whole run so
    /// the caller can surface it instead of silently accepting part of it.
    static func sanitize(
        _ raw: [PartOffer],
        partNumber: String? = nil,
        resolver: @escaping WebAddressResolver = SystemWebAddressResolver.resolve
    ) async throws -> [PartOffer] {
        func blankToNil(_ text: String?) -> String? {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        var cleaned: [PartOffer] = []
        for offer in raw {
            let retailer = offer.retailer.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = offer.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !retailer.isEmpty, !title.isEmpty else { continue }
            guard Self.titleMatchesPartNumber(title, partNumber: partNumber) else {
                throw WebContentValidationError.invalidValue
            }
            let price = blankToNil(offer.price)
            let availability = blankToNil(offer.availability)
            let url = blankToNil(offer.url)

            for (text, maximum) in [
                (retailer, 120), (title, 300),
                (price ?? "", 80), (availability ?? "", 80), (url ?? "", 2048),
            ] where !text.isEmpty {
                guard WebLookupSecurity.isSafeText(text, maxLength: maximum) else {
                    throw WebContentValidationError.invalidValue
                }
                if WebLookupSecurity.looksLikeInstruction(text) {
                    throw WebContentValidationError.injectionLike
                }
            }
            if let price {
                guard WebLookupSecurity.isValidPrice(price) else {
                    throw WebContentValidationError.invalidValue
                }
            }
            if let url {
                guard let parsed = URL(string: url) else {
                    throw WebContentValidationError.unsafeURL
                }
                let safe = await Task.detached {
                    WebLookupSecurity.isSafeURL(parsed, resolver: resolver)
                }.value
                guard safe else { throw WebContentValidationError.unsafeURL }
            }
            cleaned.append(PartOffer(
                retailer: retailer, title: title,
                price: price, availability: availability, url: url
            ))
        }
        return Array(cleaned.prefix(offerLimit))
    }

    static func encoded(_ offers: [PartOffer]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: (try? encoder.encode(offers)) ?? Data("[]".utf8), as: UTF8.self)
    }
}

// MARK: - The `partEnrich` job (low-priority suggested descriptions)

/// Job payload for `partEnrich`: one part of one vessel. Written by the
/// Parts pane's "Suggest Description…" and the catch-up button.
public struct PartEnrichPayload: Codable, Sendable, Equatable {
    public var vesselId: UUID
    public var partId: UUID

    public init(vesselId: UUID, partId: UUID) {
        self.vesselId = vesselId
        self.partId = partId
    }

    public func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    public static func decode(_ text: String) -> PartEnrichPayload? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PartEnrichPayload.self, from: data)
    }
}

/// The `partEnrich` job: ONE call asking for a short owner's-manual-style
/// description of one part, written ONLY to `parts_index.notes_draft`
/// (suggested, never adopted — the owner's Accept tap is the only path to
/// `notes`). Two paths like `PartResearch`: with the `webSearch`
/// capability the call carries `webSearch: true` (`ScheduleLookupPipeline`
/// parity); without it Keelog browses itself and the helper reads the
/// fetched pages. Failure posture: the job fails through the queue's
/// existing error trail (redacted by the queue); nothing is written to
/// the part.
public struct PartEnrichPipeline: Sendable {
    public struct Deps: Sendable {
        public var parts: PartsRepo
        public var vessels: VesselRepo

        public init(parts: PartsRepo, vessels: VesselRepo) {
            self.parts = parts
            self.vessels = vessels
        }
    }

    public struct ProviderPlan: Sendable {
        public var client: any ProviderClient
        public var capabilities: Capabilities
        /// Usability wave: the plain endpoint name the owner gave their
        /// helper (non-secret config, §10) — used on failure trails.
        public var helperName: String?

        public init(client: any ProviderClient, capabilities: Capabilities, helperName: String? = nil) {
            self.client = client
            self.capabilities = capabilities
            self.helperName = helperName
        }
    }

    public var deps: Deps
    public var provider: @Sendable () async -> ProviderPlan?
    public var notesMaxTokens: Int
    /// Keelog's own browsing, used when the helper can't search. Tests
    /// inject a canned fetcher; production hits the web.
    public var webLookup: NativeWebLookup
    public var nowProvider: @Sendable () -> Date

    private static let log = Logger(subsystem: "com.keelog.app", category: "parts")

    public init(
        deps: Deps,
        provider: @escaping @Sendable () async -> ProviderPlan?,
        notesMaxTokens: Int = 700,
        webLookup: NativeWebLookup = NativeWebLookup(),
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.deps = deps
        self.provider = provider
        self.notesMaxTokens = notesMaxTokens
        self.webLookup = webLookup
        self.nowProvider = nowProvider
    }

    public func run(job: JobRecord, context: JobContext) async throws {
        guard let payload = PartEnrichPayload.decode(job.payload),
              let part = try await deps.parts.fetch(id: payload.partId),
              part.vesselId == payload.vesselId
        else {
            throw JobQueue.JobFailure(message: PartResearchCopy.partGone, rawPayload: nil)
        }
        guard let plan = await provider() else {
            throw JobQueue.JobFailure(message: ManualCopy.noHelper, rawPayload: nil)
        }
        await context.progress(done: 0, of: 1, detail: PartResearchCopy.enriching)
        let vessel = try await deps.vessels.fetch(id: part.vesselId)
        let request: ChatRequest
        if plan.capabilities.webSearch {
            // Provider-side search: exactly the pre-feature path.
            request = ChatRequest(
                system: PartPrompts.enrichSystemPrompt(
                    name: part.name, number: part.partNumber,
                    category: part.category, systemName: nil, vesselName: vessel?.name,
                    fitment: part.fitment
                ),
                messages: [ChatMessage(
                    role: .user,
                    text: PartPrompts.enrichUserInstruction(name: part.name, number: part.partNumber)
                )],
                schema: PartEnrichSchema.schema,
                maxTokens: notesMaxTokens,
                webSearch: true
            )
        } else {
            // Keelog browses; the helper reads. Zero usable findings (or
            // an unreachable web) is the honest failure the owner sees.
            let findings = await webLookup.lookUp(
                query: PartResearch.lookupQuery(
                    name: part.name, number: part.partNumber,
                    systemName: nil, vesselName: vessel?.name,
                    fitment: part.fitment
                )
            )
            guard !findings.isEmpty else {
                throw JobQueue.JobFailure(message: PartResearchCopy.webUnreachable, rawPayload: nil)
            }
            let findingsText = NativeWebLookup.findingsText(findings)
            request = ChatRequest(
                system: PartPrompts.enrichWebReadSystemPrompt(
                    name: part.name, number: part.partNumber,
                    category: part.category, systemName: nil, vesselName: vessel?.name,
                    fitment: part.fitment
                ),
                messages: [ChatMessage(
                    role: .user,
                    text: PartPrompts.webReadUserInstruction(
                        base: PartPrompts.enrichUserInstruction(
                            name: part.name, number: part.partNumber
                        ),
                        findingsText: findingsText
                    )
                )],
                schema: PartEnrichSchema.schema,
                // Scales with the pasted pages like the manual chunks.
                maxTokens: max(notesMaxTokens, min(16_384, findingsText.count / 3)),
                webLookupSummary: findings.summaryLine
            )
        }
        let envelope: PartEnrichEnvelope
        do {
            envelope = try await StructuredOutput.run(
                request, via: plan.client, as: PartEnrichEnvelope.self)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let raw = InvoiceExtractionPipeline.rawText(of: error)
            // Parse-class failures (raw answer we couldn't read) get the
            // part-worded honest copy; transport/authorization class
            // errors keep their own (already plain, redacted upstream).
            let parseClass: Bool
            if let keelog = error as? KeelogAI.KeelogError {
                switch keelog {
                case .unparseable, .provider(.truncated): parseClass = true
                default: parseClass = false
                }
            } else {
                parseClass = false
            }
            let message = parseClass
                ? PartResearchCopy.couldNotRead
                : InvoiceExtractionPipeline.userCopy(for: error)
            Self.log.warning(
                "partEnrich failed for part \(part.id.uuidString, privacy: .public)"
            )
            throw JobQueue.JobFailure(
                message: message, rawPayload: raw,
                helperCall: InvoiceExtractionPipeline.helperCall(
                    "part description draft", helper: plan.helperName
                )
            )
        }
        let notes = envelope.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !notes.isEmpty else {
            throw JobQueue.JobFailure(message: PartResearchCopy.couldNotRead, rawPayload: nil)
        }
        guard WebLookupSecurity.isSafeText(notes, maxLength: 2000, allowLineBreaks: true),
              !WebLookupSecurity.looksLikeInstruction(notes)
        else {
            Self.log.warning(
                "partEnrich refused for part \(part.id.uuidString, privacy: .public): possible injection or unsafe value"
            )
            throw JobQueue.JobFailure(message: PartResearchCopy.unsafeWebResult, rawPayload: nil)
        }
        // Suggested, never adopted: ONLY notes_draft moves here. `notes`
        // changes solely through the owner's Accept tap (PartsViewModel).
        var updated = part
        updated.notesDraft = notes
        guard try await deps.parts.update(updated) else {
            throw JobQueue.JobFailure(message: PartResearchCopy.partGone, rawPayload: nil)
        }
        await context.progress(done: 1, of: 1, detail: PartResearchCopy.enriching)
        Self.log.info(
            "partEnrich drafted a note for part \(part.id.uuidString, privacy: .public)"
        )
    }
}

public enum PartEnrich {
    public static func jobHandler(_ pipeline: PartEnrichPipeline) -> JobQueue.JobHandler {
        { job, context in
            try await pipeline.run(job: job, context: context)
        }
    }
}
