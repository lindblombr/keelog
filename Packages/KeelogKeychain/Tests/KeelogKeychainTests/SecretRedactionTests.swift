import Foundation
import Testing
@testable import KeelogKeychain

/// First-class sentinel-leak tests for the redaction middleware every lane
/// (App / AI / Pipelines) must use before logging (WI-005 acceptance,
/// CONTEXT.md rule 5).
@Test("registered secret is stripped from log-shaped messages")
func redactsRegisteredSentinel() {
    let redaction = SecretRedaction()
    // Sentinel shaped like a real provider key but fake by construction.
    redaction.register(sentinelSecret)
    #expect(redaction.registeredCount == 1)

    let logLine = "POST https://api.anthropic.com/v1/messages 401 "
        + "headers=[x-api-key: \(sentinelSecret)] body=invalid x-api-key"
    let safe = redaction.redact(logLine)

    #expect(!safe.contains(sentinelSecret))
    #expect(!safe.contains("sk-fake"))
    #expect(safe.contains(SecretRedaction.placeholder))
    // Non-secret context survives — redaction must not shred the log.
    #expect(safe.contains("api.anthropic.com"))
    #expect(safe.contains("401"))
}

@Test("unregistered text passes through untouched; unregister restores that")
func passThroughAndUnregister() {
    let redaction = SecretRedaction()
    #expect(redaction.redact("plain message") == "plain message")

    redaction.register(secret: sentinelRotation, account: "endpoint-7")
    #expect(redaction.containsRegisteredSecret("err: \(sentinelRotation) leaked"))
    redaction.unregister(sentinelRotation)
    #expect(redaction.registeredCount == 0)
    #expect(redaction.redact("err: \(sentinelRotation) leaked").contains(sentinelRotation))
}

@Test("overlapping registrations redact longest-first (no fragments)")
func longestFirstRedaction() {
    let redaction = SecretRedaction()
    redaction.register("abc123xyz") // long key
    redaction.register("abc123") // prefix of the long key
    let out = redaction.redact("key=abc123xyz&other=abc123")
    #expect(out == "key=[REDACTED]&other=[REDACTED]")
    #expect(!out.contains("abc123"))
}

@Test("trivially short or empty values are not registered (would shred prose)")
func shortValuesIgnored() {
    let redaction = SecretRedaction()
    redaction.register("")
    redaction.register("ab")
    #expect(redaction.registeredCount == 0)
    #expect(redaction.redact("abandon hope") == "abandon hope")
}

@Test("stateless one-shot redaction for key-holding call sites")
func oneShotRedaction() {
    let out = SecretRedaction.redact(
        "provider error: key \(sentinelSecret) rejected",
        secrets: [sentinelSecret, sentinelRotation]
    )
    #expect(!out.contains(sentinelSecret))
    #expect(!out.contains(sentinelRotation))
    #expect(out.contains(SecretRedaction.placeholder))
}

@Test("end-to-end: KeychainError for a sentinel-carrying account logs clean")
func keychainErrorThroughRedaction() throws {
    // Even though KeychainError is designed secret-free, defense in depth:
    // anything an upstream lane builds around a failed fetch goes through
    // redaction before os_log.
    let redaction = SecretRedaction()
    redaction.register(sentinelSecret)
    let upstreamMessage = "fetch failed after storing \(sentinelSecret)"
    let logged = redaction.redact("provider(settings): \(upstreamMessage)")
    #expect(!logged.contains(sentinelSecret))
}

@Test("shared registry is isolated from instance registries")
func sharedVsInstance() {
    SecretRedaction.shared.unregisterAll()
    let instance = SecretRedaction()
    instance.register(sentinelSecret)
    #expect(SecretRedaction.shared.registeredCount == 0)
    #expect(SecretRedaction.shared.redact(sentinelSecret) == sentinelSecret)
    SecretRedaction.shared.register(sentinelSecret)
    #expect(SecretRedaction.shared.containsRegisteredSecret(sentinelSecret))
    SecretRedaction.shared.unregisterAll()
}
