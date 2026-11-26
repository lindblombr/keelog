# Environment Notes (orchestrator-owned; safe to cite in dispatches)

Accumulated verified toolchain/host facts that cost a child-agent session to discover.

- **Data-protection Keychain (-34018 errSecMissingEntitlement):** `kSecUseDataProtectionKeychain` items are unreachable from unsigned CLI/SwiftPM test binaries on this host; ad-hoc/dev-cert signing + entitlements gets SIGKILL'd by AMFI (restricted entitlement, no provisioning profile). Only signed app bundles can use the shipping path. Convention adopted (WI-005): gated keychain tests run a file-backed `SecItem*` fallback via an internal-init selector; production path stays spec-exact. UI tests or the running app exercise the real data-protection path.
- **Xcode 27.0 beta toolchain** accepts MACOSX_DEPLOYMENT_TARGET=14.0 (ADR-003 intact); `import SQLite3` works directly against the macOS SDK — no shim modulemap.
- XcodeGen 2.49.0 ignores the `TestTarget:` key in project.yml; UI-test host wiring uses `TEST_TARGET_NAME`. KeelogTests (unit) is host-less so it can shell out to Scripts/audit-deps.sh.
- Debug builds are ad-hoc signed with `get-task-allow`; must be dropped before notarization (noted in Keelog.entitlements).
- Sandbox container app-support path confirmed at runtime: `~/Library/Containers/com.keelog.app/Data/Library/Application Support/Keelog`.

## Orchestrator decisions log
- 2026-11-25 (wave 4 REVISED): WI-007 dispatches **solo**. Reason: WI-010's Interchange files live under KeelogPersistence/Sources and therefore compile into every workspace build — WI-007's required `make test` gate would hit WI-010's half-written sources. After WI-007 lands: wave 4b = WI-010 (Interchange package-side, xcodegen forbidden) ∥ WI-015 (Eval/ + Makefile eval target, xcodegen allowed for its own target, ImportPipeline available then). WI-007 MUST run `xcodegen generate` (only live agent; new App/ files need project regeneration) and must wire composition-root `TaskCodeRepo.seedBuiltinTaxonomy()` after `migrate()` (WI-004 deviation).
- 2026-11-25 (wave 3b, WI-006 landed a0a1505): `KeelogError` taxonomy currently lives in **KeelogAI**; KeelogPersistence will surface its own storage-error type (layering forbids Persistence→AI import). If a third variant appears at M1 integration, consolidation ticket = move a merged taxonomy verbatim into KeelogDomain and re-export from both. Watch at WI-007 dispatch.
- 2026-11-25 (wave 2): WI-005 reduced to KeelogKeychain package only; `ProviderSettingsService` (endpoint CRUD + presets) folded into WI-004's dispatch to avoid two agents in KeelogPersistence. WI-004 may add a KeelogKeychain path dependency to KeelogPersistence's Package.swift.
- 2026-11-25 (wave 3): WI-006 may add a KeelogKeychain path dependency to KeelogAI's Package.swift (SecretStore injection + SecretRedaction before os_log). KeelogAI's real-Keychain data-protection path is untestable in CLI (see -34018 above) — AI tests use InMemorySecretStore.
- 2026-11-25: architecture §5 DDL comment typos fixed to match JSON spec (`drivetrain`, provenance `{documentId,page,quote}`) — WI-002 had already resolved these in code per docs/05; docs were the stale side.
