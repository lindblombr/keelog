# WI-001 — Project scaffold (XcodeGen, packages, build)

**Milestone:** M0 · **Depends on:** none · **Lane:** serial-first

## Goal
Create the buildable skeleton of the repo exactly per architecture §4 so every later card
slots in without touching project generation. Repo root: `/Users/blindblom/work/keelog-swift`.

## Deliverables
- `project.yml` (XcodeGen): app target `Keelog` (bundle id `com.keelog.app`, macOS 14.0,
  Swift 6 language mode, App Sandbox entitlement with user-selected **read-only** files —
  drag/drop input arrives via drag pasteboard grant; no network-server entitlement; outgoing
  network allowed), unit-test target `KeelogTests`, UI-test target `KeelogUITests`, CLI target
  `KeelogEval` (empty `main.swift` placeholder, depends on all packages).
- Local packages (each with empty `Sources`, `Tests`, and a trivial smoke test):
  `KeelogDomain`, `KeelogPersistence` (link system `SQLite3` via system-library target,
  modulemap `module SQLite3 { header "shim.h" … }` or `import SQLite3` pattern),
  `KeelogAI`, `KeelogKeychain`, `KeelogPipelines`. Package deps wired per layering rule.
- `App/KeelogApp.swift`: `@main` SwiftUI App, one `WindowGroup` showing a placeholder
  "Keelog" `ContentView`, `AppContainer` struct with a `static let shared` stub.
- `.gitignore` (xcuserdata, DerivedData, .xcodeproj), `README` pointer to docs, `Info.plist`
  keys: `NSHumanReadableCopyright`, document types declared for pdf/jpeg/png/tiff/heic (viewer role ok).
- `Makefile`: `make generate`, `make build`, `make test`.
- `docs/dependency-audit.md` + script `Scripts/audit-deps.sh`: fails if
  `Package.swift`/`project.yml` reference any remote URL — wire as a test in `KeelogTests`.

## Acceptance criteria
- [ ] `xcodegen generate && make build` succeeds on macOS 14+ / Xcode 16 with no warnings-as-errors hacks
- [ ] App launches, shows placeholder window
- [ ] `swift test` passes for each package; `make test` (scheme) passes
- [ ] Dependency audit test passes with zero remote deps
- [ ] Sandbox: app runs under sandbox with container path `~/Library/Containers/com.keelog.app/…` (verify `Application Support` writable at runtime — add a debug menu item that writes+reads a probe file and shows the resolved path; remove-able later)

## Verification
Report actual tail output of `make build` and `make test`, plus container probe result.

## Out of scope
Any feature code, any UI beyond placeholder.
