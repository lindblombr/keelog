# WI-006 contract notes (KeelogAI) — for dependent lanes

Author: lane B (WI-006). Wire spec source: docs/02 §10/§12; test matrix: docs/04 §4.2.

## Public types pinned here (orchestrator ruling)
- `ModelInfo {id, displayName?, created: Date?, owner?}` — App lane maps
  persistence-side preset data ONTO this; KeelogAI never imports
  KeelogPersistence (layering).
- `Capabilities {vision, pdf, webSearch, listModels}` — all non-optional
  Bool (probe semantics: failure ⇒ false). This is the probe/flag OUTPUT
  type; `ProviderEndpoint.Capabilities` in KeelogDomain (optional Bools,
  "absent = unknown") remains the DB storage leaf. App converts between the
  two at the registry boundary.
- `KeelogError` — full §14 taxonomy lives in KeelogAI for now because
  WI-006 owns the `.provider`/`.unparseable` producers. If a later item
  wants it in KeelogDomain, the enum moves verbatim (no AI-specific payload
  leaked in); all payload strings are ALREADY secret-redacted at throw time
  (docs/04 §4.6 sentinel contract), so `description` is always log-safe.

## Chat surface
- `ProviderClient {chat, listModels, probe}` per §10; `ProviderWire.openAI(cfg)`
  / `.anthropic(cfg)` factories; §10 default bases
  `https://api.openai.com/v1` / `https://api.anthropic.com`.
- `ChatRequest {system?, messages, schema?, images:[ImagePart], pdf: PDFPart?,
  maxTokens, model?, webSearch}` — `model` is additive over the card sketch
  (needed to route vision calls to `visionModel`). Attachments merge into the
  LAST user turn wire-side (new user turn appended if none).
- `ChatResponse {text, json: JSONValue?, finishReason, usage}` — adapters
  pre-parse structured payloads into `json` (OpenAI content string, Anthropic
  tool_use.input); `.unknown` is the mapped catch-all finish.
- Clients take `apiKey` via `ProviderConfig` initializer (App injects from
  KeelogKeychain). KeelogAI never reads the Keychain; it registers every
  injected secret with `SecretRedaction.shared` at init AND scrubs all
  log/error strings with its own copy (belt + braces).

## Shared schemas (`InvoiceExtractionSchema`, `MaintenanceChunkSchema`)
- Names are wire contracts; field names fixed by this card.
- `maintenance_chunk` is verbatim arch §7:
  `{maintenance:[{title, system, interval{months?,hours?,calendarMonth?},
  quote, page}], parts:[{part_number, name, page}]}` (snake_case
  `part_number` preserved as spelled in §7; everything else camelCase).
- `invoice_extraction` follows docs/04 §5.1 gold shape:
  `{docClass enum[finalInvoice|estimate|deposit|manual|unclear],
  header{vendor,invoiceNo,date,subtotal,tax,total,currency,paymentStatus},
  lines[{desc,part,system,taskCode,qty,unitCost,cost,performedOn,
  isMaintenance,page}], hours[{system,value,page}],
  bookkeeping[{desc,cost,page}]}`.
  Additive vs §5.1: `header.currency`, `lines.{qty,unitCost,performedOn,page}`
  (work_items columns need them), `bookkeeping[].{cost,page}`. §5.1 gold
  `lines[].cost`/`hours[].value` names kept. Eval scorer (WI-015) should use
  these names.
- Strict-mode convention (both wires share ONE schema): EVERY declared
  property is `required` + `additionalProperties:false`; optionality is
  `{"type":["null","X"]}` (scalars/arrays) or enum∪null. NO `anyOf` anywhere
  in the shared schemas — builder can still emit it for exotic nodes but
  strict OpenAI would reject it.

## Transport behavior (both wires)
- Pre-flight refusal before any request: non-https without
  `allowInsecure`, unparseable/unsupported URL ⇒ `.provider(.transport)`.
- 401/403 ⇒ `.provider(.unauthorized)` (plain-language copy, never retried).
  Other 4xx ⇒ `.provider(.server)` no retry. 429 ⇒ retries then
  `.rateLimited`. 5xx ⇒ retries then `.server`. Network/timeout ⇒ retries
  then `.transport`. Cancelled ⇒ immediate `.transport` (never retried).
- Backoff: max 4 attempts, sleep 1s/2s/4s between; a present `Retry-After`
  (delta-seconds or HTTP-date) replaces that slot's backoff, clamped to 60s.
  Sleeper + log sink + URLSession are injectable (tests never real-sleep).
- URLSession has no separate connect-timeout knob: request bound 300 s
  covers connect (documented deviation from the "30s connect" card wording).
- Log lines go through SecretRedaction before `os.log` (category `provider`,
  subsystem `com.keelog.app`).

## Web search gating
Honored ONLY when `req.webSearch == true` AND endpoint
`capabilities.webSearch == true`; otherwise adapters log the downgrade and
send a plain chat request (ScheduleLookup UI greys the option itself).
Anthropic: `web_search_20250305` server tool + `anthropic-beta:
web-search-2025-03-05`. OpenAI: `POST {base}/responses`, system rides
`instructions`, attachments ride `input_image`/`input_file`, structured
format rides `text.format`; `status:"incomplete" +
"max_output_tokens"` maps to finish `.length`.

## probe()
ping (1-token "ping", non-empty reply) gates everything; `listModels` is
verified live; vision/pdf/webSearch carry the endpoint's stored flags
unless `CapabilityProbe.probeVision()` (explicit opt-in, 1×1 PNG) flips
`vision`. Ping failure ⇒ all-false `Capabilities`, never throws.

## StructuredOutput (§12)
- `run(_:via:as:itemsKey:invariants:)` implements the whole policy:
  fence/prose strip → bare-array ↔ `{items:[…]}` normalization (pass
  `itemsKey` for list payloads) → decode → invariant hooks → ONE repair
  retry on `.truncated`/`.unparseable` (maxTokens ×2, system +=
  "Output ONLY the complete JSON document…") → rethrow LAST failure with
  raw attached. Transport errors are NOT repair-retried.
- Failure taxonomy: `finishReason == .length` (even if JSON parsed —
  never partial) or unbalanced JSON where a payload started ⇒
  `.provider(.truncated(raw))`; text with no JSON at all / schema
  mismatch ⇒ `.unparseable(raw)`. Raw = that response's text.
- Invariant hook is for flagging (Σ-lines≠subtotal etc. → record
  needsReview in the payload via the hook); a THROW short-circuits without
  retry — use throw only for genuine hard invariants.

## StubProvider (all downstream tests + eval replay)
- actor; fixtures = `{requestHash | requestMatch | response}` JSON
  (`FixtureExchange`, loadable from file). Matching: exact canonical
  SHA-256 hash (reusable idempotent) → first unconsumed whose
  `requestMatch` substrings ALL appear in the canonical request JSON
  (consumed once — script sequences like truncated→complete) → first
  unconsumed keyless fixture (positional) → `.transport` error.
- Canonical string = sorted-key JSON of system/messages/blocks/model/
  schema/maxTokens/webSearch (`StubProvider.requestHash(_:)` exposed).
- Records every call: `calls() / chatCalls() / callCount()` — the
  pipelines "zero web-lookup calls" and "exactly one repair retry" style
  assertions read these.
