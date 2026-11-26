# CONTEXT — shared brief for every implementation sub-agent

Paste this alongside your work-item card. You cannot ask questions; if genuinely blocked,
implement the nearest sensible thing and document the deviation in your final report.

## What we're building
"Keelog" — a macOS SwiftUI vessel-maintenance tracker. Users drop vendor invoices
(PDF/JPEG/PNG/TIFF/HEIC); the app reads them via a configured AI helper (Anthropic/OpenAI/custom
OpenAI-compatible endpoint), proposes work items for human review, tracks engine hours, learns
maintenance schedules from vessel manuals in background jobs, and shows Upcoming/Due/Overdue
items computed by deterministic code. Ships with **zero third-party runtime dependencies**
(Apple frameworks only: SwiftUI, Observation, PDFKit, Vision, Security, libsqlite3, URLSession,
CryptoKit, UniformTypeIdentifiers, os.log).

## Read before coding (repo: /Users/blindblom/work/keelog-swift)
- docs/01-design.md — requirements FR-1..FR-11, flows, plain-language glossary (§3), prototype lessons L1–L11 (§2)
- docs/02-architecture.md — module layout (§4), DDL (§5), sequences, provider table (§10), ADRs
- docs/05-json-interchange-v1.md — if your card touches import/export

## Hard rules
1. Swift 6 language mode, macOS 14 target. No third-party packages — app, test, or SPM (dev-tooling is limited to XcodeGen + `project.yml`).
2. Layering: App → Pipelines → {AI, Persistence} → Domain. `KeelogDomain` imports only Foundation. Pipelines never touch SQLite directly (repos only). Scheduler/Matcher never import KeelogAI.
3. The LLM never does arithmetic: all date/hour math lives in KeelogDomain.
4. Every AI-produced row starts `draft|needsReview` with provenance; nothing auto-confirms except per card rules.
5. Secrets: Keychain only (`KeelogKeychain`), never in SQLite, JSON, or logs. Logger subsystem `com.keelog.app`.
6. Truncation/parse failure on model JSON = hard error with one retry — never salvage partial results.
7. User-facing copy obeys the §3 glossary: the words model/LLM/prompt/token/API key never appear outside the Advanced settings screen.
8. Tests: Swift Testing (`@Test`) for unit/integration; every card lands its own tests green via `xcodebuild test -scheme Keelog -destination 'platform=macOS'` (or the package-level `swift test` for packages without app deps). UI tests (XCTest) only where the card says.
9. Follow the DDL and JSON spec exactly — they are contracts other lanes build against. If a contract seems wrong, implement as specced and flag in your report; do not unilaterally change it.
10. Conventions: UUID v4 string PKs; ISO-8601 UTC timestamps; `@Observable @MainActor final class` view-models; one-pipeline-stage-per-file; no giant View files (>400 lines gets split).

## Project skeleton (WI-001 creates it; later cards slot into it)
```
project.yml            App/  (KeelogApp target)
Packages/KeelogDomain  KeelogPersistence  KeelogAI  KeelogKeychain  KeelogPipelines
Eval/  docs/
```
Build: `xcodegen generate && xcodebuild -project Keelog.xcodeproj -scheme Keelog -configuration Debug build`

## Final report format (every card)
1. What was created/changed (paths) 2. Test commands run + actual output tail 3. Contract/notes for dependent cards 4. Deviations & flagged issues.
