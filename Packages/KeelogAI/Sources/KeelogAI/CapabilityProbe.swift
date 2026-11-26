import Foundation

/// Capability probes (WI-006 card): ping (1-token "ping" → expect
/// non-empty), listModels, and an *opt-in* vision probe (1×1 base64 PNG
/// "what color?", any non-error response = vision works). Every failure
/// sets the corresponding flag false — never fatal.
public struct CapabilityProbe: Sendable {
    public init() {}

    /// Smallest valid PNG (1×1 black pixel), base64. Used by
    /// ``probeVision(_:model:)`` — a real image, not a placeholder.
    public static let onePixelPNGBase64 =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

    public static var onePixelPNG: ImagePart {
        ImagePart(
            data: Data(base64Encoded: onePixelPNGBase64) ?? Data(),
            mediaType: "image/png")
    }

    /// 1-token ping. True only when a non-empty reply comes back.
    public func ping(_ client: any ProviderClient) async -> Bool {
        let req = ChatRequest(
            messages: [ChatMessage(role: .user, text: "ping")],
            maxTokens: 16)
        do {
            let response = try await client.chat(req)
            return !response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } catch {
            return false
        }
    }

    /// `listModels` probe — nil when the endpoint cannot list models.
    public func listModels(_ client: any ProviderClient) async -> [ModelInfo]? {
        try? await client.listModels()
    }

    /// Opt-in vision probe (explicit call only — `probe()` never runs it).
    /// Any non-error round trip counts: the question's *answer* is not
    /// checked (proxies return prose in every language).
    public func probeVision(
        _ client: any ProviderClient,
        image: ImagePart? = nil,
        model: String? = nil
    ) async -> Bool {
        let req = ChatRequest(
            messages: [ChatMessage(
                role: .user,
                text: "What single color is this image? Answer with one word.")],
            images: [image ?? Self.onePixelPNG],
            maxTokens: 16,
            model: model)
        do {
            _ = try await client.chat(req)
            return true
        } catch {
            return false
        }
    }

    /// Compose a full ``Capabilities`` snapshot: `ping` gates everything,
    /// `listModels` is verified live, the rest carry `hints` (endpoint
    /// stored flags). Vision additionally verifiable via ``probeVision``.
    public func capabilities(
        via client: any ProviderClient,
        hints: Capabilities? = nil,
        verifyVision: Bool = false,
        visionModel: String? = nil
    ) async -> Capabilities {
        guard await ping(client) else { return Capabilities() }
        var caps = hints ?? Capabilities()
        caps.listModels = await listModels(client) != nil
        if verifyVision {
            caps.vision = await probeVision(client, model: visionModel)
        }
        return caps
    }
}
