# Keelog for Mac (codename)

SwiftUI vessel maintenance tracker — the successor to the `keelog` Python prototype.
Drop in vendor invoices, get a structured maintenance history; import manuals and let the
app learn your vessel's maintenance schedule; see what's upcoming, due now, or overdue.

**Working codename is "Keelog". Renaming is a find/replace away — say the word.**

## Build (WI-001 scaffold)

Requires XcodeGen (`brew install xcodegen`) and the project's Xcode toolchain.

```sh
make generate   # xcodegen generate -> Keelog.xcodeproj (generated, gitignored; ADR-005)
make build      # xcodebuild Debug build of the Keelog scheme (app + KeelogEval CLI)
make test       # xcodebuild test: KeelogTests + KeelogUITests (platform=macOS)
swift test --package-path Packages/KeelogDomain   # package-level tests, same for the other 4
make probe      # sandbox container write/read probe (WI-001 acceptance)
```

Zero third-party dependencies is CI-enforced: `Scripts/audit-deps.sh`
(see [docs/dependency-audit.md](docs/dependency-audit.md)), wired into `KeelogTests`.

## Documents

| Doc | Purpose |
|---|---|
| [docs/01-design.md](docs/01-design.md) | Formalized product design: requirements, flows, schedule semantics, UX rules |
| [docs/02-architecture.md](docs/02-architecture.md) | Software architecture: modules, data model, pipelines, provider layer, ADRs |
| [docs/05-json-interchange-v1.md](docs/05-json-interchange-v1.md) | Well-defined JSON import/export format (spec) |
| [docs/03-work-items/](docs/03-work-items/) | Implementation work items for sub-agents (`README.md` = sequencing/lanes index) |
| [docs/04-test-and-eval-plan.md](docs/04-test-and-eval-plan.md) | Test plan + LLM extraction/schedule evaluation plan |

## Hard constraints (recap)

1. **Zero third-party runtime dependencies.** Apple frameworks only (SwiftUI, PDFKit, Vision, Security, SQLite3).
2. Providers: **Anthropic + OpenAI first**, custom host/port allowed, API keys in **Keychain only**, never exported.
3. Full **JSON import/export** per the v1 spec.
4. Embedded **SQLite** (libsqlite3, ships with macOS).
5. End user has **zero AI knowledge** — plain-language UI, one-click setup, every AI suggestion shows where it came from and needs a human tap.

## Status

Design phase complete. Ready to dispatch work items to coding sub-agents in lanes (see work-items index).
