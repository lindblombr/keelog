# WI-014 contract notes — Gate 2 (Settings ▸ AI helper, call log, disclosure)

Landed with commit at gate 2 (2026-11-26). Build: `** BUILD SUCCEEDED **`.
Persistence package: 108/108. Hosted `KeelogAppTests`: 89/89 (18 suites).

## Call log = SchemaV4 (ENV-NOTES said "SchemaV3"; v3 was already taken)
`provider_call_log` (INTEGER PK autoincrement, called_at/helper/purpose/
system_summary/user_summary NOT NULL, attachment_count, estimated_cost_usd)
+ `provider_call_log_called_at` index. 16 tables, `applied == [1,2,3,4]`.
Storage-local like `snoozed_until` — NOT part of interchange v1.

`CallLogRepo` enforces the card rules itself, not trusting callers:
- **every** string field passes `SecretRedaction` on write (defense in
  depth below `CallRecordingClient`),
- rows older than 30 days are pruned on every insert, plus a hard size cap,
- `recent(limit:)` newest-first feeds the disclosure screen.

## Single write path
`App/Support/CallRecordingClient.swift` wraps every App-side provider chat
(invoice/manual/lookup/matching via `AppContainer`, settings-test via
`AIHelperViewModel`). Stores SUMMARIES only: fixed line per purpose for the
instructions, `UserCopy.sentSummary` (doc/page/character counts) for the
request, dollar estimate `HelperCostEstimate.estimateUSD` (published rates,
unknown ⇒ mid tier, always "about $X", rounded to cent; failures log with
no price). Never the raw request.

## Test-button model list
probe ∩ presets in preset order, preset tags carried (`PresetModel.tagString`
— `ModelInfo` itself has no tag). Empty/failed live list ⇒ presets shown
with `modelsConfirmedLive == false` (UI adds the "couldn't confirm" hint).

## Secrets
Access code: SecureField → `secrets.set` (account = endpoint id) +
`SecretRedaction.register` immediately; draft cleared on save and after any
failed test; never in settings rows, endpoint rows, call log, or error copy
(sentinel test asserts all four). Endpoint delete ⇒ row + Keychain purge
one confirmation (`EndpointDeletionReport.secretDeleteFailed` ⇒ honest
`advDeleteSecretWarn`).

## §14 failure copy
`runTest` failures map through `UserCopy.errorCopy` — fixed paragraphs
("access code wasn't accepted…", "couldn't reach your AI helper…"), never
the transport's raw message (the sentinel echo test proves it).
`saveAdvanced` additionally maps `ProviderSettingsError.invalidBaseURL` ⇒
`advAddressInvalid`, `.insecureHTTPNotAllowed` ⇒ `advAddressNeedsInsecureFlag`
so address problems name the fix in the field.

## AC-2 evidence (screenshots blocked-not-faked; ENV-NOTES ruling (d))
Step-count tables printed by `AIHelperSettingsTests`:
Anthropic = 5 steps (open Settings ▸ tap Claude ▸ paste+save ▸ Test ▸ pick);
OpenAI = same 5-step table. Both reach `.connected` with probe∩presets.
