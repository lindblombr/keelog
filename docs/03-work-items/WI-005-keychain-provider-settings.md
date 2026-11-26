# WI-005 — Keychain wrapper + provider settings

**Milestone:** M0 · **Depends on:** WI-002 · **Lane:** B

## Goal
Secret storage (Security framework) + the non-secret endpoint config plumbing (endpoint CRUD
lives in WI-004's table; this card is the wrapper + config service over it).

## Deliverables
`Packages/KeelogKeychain`:
- `protocol SecretStore: Sendable { get(account:) -> String?; set(_:account:); delete(account:) }`
- `KeychainStore`: kSecClassGenericPassword, `kSecUseDataProtectionKeychain`, service
  `com.keelog.keys`, account = endpoint id, label `Keelog — <label>` (label stored as
  kSecAttrComment), `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. Precise error mapping
  (item-not-found ≠ unexpected; unexpected-OSStatus surfaces typed error with code, no key material).
- `InMemorySecretStore` for tests/mocks.
- Tests: using `KeychainStore` against a **façade-injected fake** at unit level; plus one gated
  integration test (real Keychain) that is skipped unless `KEELOG_RUN_KEYCHAIN_TESTS=1` env —
  CI-safe. Cover set/get/delete/overwrite/not-found and that label contains no secret.

`Packages/KeelogPersistence`: `ProviderSettingsService`:
- CRUD `provider_endpoints` (wire enum, base URL normalize: trim trailing slash, validate URL,
  reject `http://` unless `allow_insecure` — creating insecure endpoint requires explicit flag).
- Default presets factory: Anthropic (`https://api.anthropic.com`), OpenAI
  (`https://api.openai.com/v1`) with curated starter model lists + friendly tags
  ("Best for reading documents", "Fastest", "Cheapest") per docs/01 FR-8; reconciliation
  against fetched list happens later (WI-006 probe) — here just the preset data shape
  `ModelInfo(id, displayName, tag?, capabilities{vision,pdf,webSearch})`.
- Settings keys: `defaultEndpointId`, `defaultModel`, `visionModel`, `askEveryImport`,
  `currentVesselId`, `learnWebLookupAllowed`.
- Report exactly one endpoint config for deletion ⇒ `SecretStore.delete` called (test with fake).

## Acceptance criteria
- [ ] No secret ever lands in SQLite/JSON/log (test asserts settings + `os_log` capture-free design: redaction middleware exists and unit-tested with fake secret sentinels)
- [ ] Presets compile & list with capability flags
- [ ] `swift test` green for both packages; keychain integration test skipped cleanly without env var

## Verification
Test tails; demonstrate `kSecClass` attributes used (paste the attrs dict).
