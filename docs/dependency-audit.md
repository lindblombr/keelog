# Dependency audit (ADR-001)

**Policy:** zero third-party runtime dependencies — no remote SPM packages, no
vendored third-party code. Apple frameworks only (SwiftUI, Observation, PDFKit,
Vision, Security, libsqlite3, URLSession, CryptoKit, UniformTypeIdentifiers,
os.log). Dev-time tooling is limited to XcodeGen (project generation) and the
system toolchain; nothing else enters the build graph. See
`docs/02-architecture.md` §2 (ADR-001) and `docs/03-work-items/CONTEXT.md` rule 1.

## What is scanned

`Scripts/audit-deps.sh` walks the repo (skipping `.git`, `DerivedData`,
`build`, `.build`, `*.xcodeproj`, `.swiftpm`) and fails (exit 1) if any
`Package.swift` or `project.yml` contains:

- a remote URL (`http://`, `https://`, `git@…`), or
- an SPM/XcodeGen remote-dependency key (`url:`), or
- a `.git` dependency suffix.

Local packages must be declared as `path:` entries in `project.yml` and must
have no `.package(url:)` items in any `Package.swift`.

## How to run

```sh
Scripts/audit-deps.sh            # exit 0 = clean, 1 = violation, 2 = nothing found
```

The audit also runs as a unit test (`KeelogTests/DependencyAuditTests.swift`)
inside `make test`, so a violating commit fails the lane suite — the
CI-enforcement hook required by architecture §2.

## Exemptions

None. If a future decision ever needs an exception, it requires a new ADR and
an explicit allow-list entry in the script — never an inline suppression.
