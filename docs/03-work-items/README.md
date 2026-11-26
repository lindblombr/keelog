# Work Items — Index & Execution Plan

Read `CONTEXT.md` first — it's the shared brief to paste into every sub-agent prompt alongside its card.
Each card is self-contained: goal, scope, acceptance criteria, verification. Sub-agents cannot ask
questions mid-run, so cards pin down the decisions.

## Shared brief
- [CONTEXT.md](CONTEXT.md) — project context, constraints, coding rules (embed in every dispatch)

## Milestones & lanes

| Milestone | Gate (smoke criterion) |
|---|---|
| **M0 Foundations** | App builds & launches empty; schema v1 migrates clean; unit tests green |
| **M1 Invoice→History** | Drop a fixture PDF with StubProvider → review sheet → accepted items appear in history. End-to-end test passes |
| **M2 Log & Portability** | Hours logged; export→fresh-store import→re-export byte-identical (fixture) |
| **M3 Learning** | Manual fixture → draft maintenance items with verified quotes → review queue; cancel/resume works |
| **M4 Status** | Golden scheduler fixtures render Upcoming/Due/Overdue; Record-done updates |
| **M5 Ship-shape** | Onboarding, Jobs panel, settings polish, eval harness CLI green on fixture set |

| Lane | Focus | Cards (order) |
|---|---|---|
| — (serial first) | Scaffold + domain | 001 → 002 |
| A — data | Persistence, interchange, history UI | 003 → 004 → {010, 011} |
| B — AI | Keychain, providers, eval harness | 005 → 006 → 015 |
| C — features | Intake, extraction, hours, learning, status, settings | 007 → 008 → 009 → 012 → 013 → 014 |

Cross-lane dependencies (hard):
- 007 needs 003+004+005 · 008 needs 006+007 · 012 needs 006+007(+004) · 013 needs 004(+009 work items/hours exist) · 010 needs 004 · 015 needs 006.
Recommended dispatch: 001,002 serial → {003, 005} parallel → {004, 006} parallel → {007, 010, 015} → {008, 011} → {009, 012} → {013, 014}.

## Cards

| ID | Title | Milestone |
|---|---|---|
| [WI-001](WI-001-project-scaffold.md) | XcodeGen project scaffold, packages, CI-ready build | M0 |
| [WI-002](WI-002-domain-model.md) | Domain models, lifecycle, taxonomy seed | M0 |
| [WI-003](WI-003-sqlite-persistence-core.md) | SQLite wrapper, schema v1, migrations | M0 |
| [WI-004](WI-004-repositories.md) | Repositories + DocumentStore | M0 |
| [WI-005](WI-005-keychain-provider-settings.md) | Keychain wrapper + provider settings model | M0 |
| [WI-006](WI-006-provider-clients.md) | OpenAI + Anthropic clients, structured output, StubProvider | M0/M1 |
| [WI-007](WI-007-intake-jobqueue.md) | Document intake (drop/menu/dedupe/vessel prompt) + JobQueue | M1 |
| [WI-008](WI-008-invoice-extraction.md) | Invoice extraction pipeline + review sheet | M1 |
| [WI-009](WI-009-hours-tracking.md) | Engine hours tracking | M2 |
| [WI-010](WI-010-json-interchange.md) | JSON export/import per v1 spec | M2 |
| [WI-011](WI-011-work-history-views.md) | Work history list/detail + manual entry | M2 |
| [WI-012](WI-012-manual-learning.md) | "Learning Vessel Features" job + review queue | M3 |
| [WI-013](WI-013-status-engine-views.md) | Scheduler wiring, matcher, Status view | M4 |
| [WI-014](WI-014-onboarding-settings-polish.md) | Onboarding, settings UI, copy pass | M5 |
| [WI-015](WI-015-eval-harness.md) | KeelogEval CLI + fixtures + offline replay | M5 |

## Dispatch notes for the orchestrator (me/parent agent)

1. One card per sub-agent run; card + CONTEXT.md in the prompt; respond to the card's **Verification** section — a run that can't show its verification output fails review.
2. Never run two cards editing the same package in parallel (lanes above enforce this).
3. After each card lands: `xcodebuild test` lane suite green before dispatching dependents.
4. UI cards (007–014) inherit design §3 plain-language glossary; reviewers reject AI jargon in copy.
