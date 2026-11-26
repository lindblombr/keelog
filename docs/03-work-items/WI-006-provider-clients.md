# WI-006 — Provider clients (OpenAI + Anthropic), structured output, StubProvider

**Milestone:** M0/M1 · **Depends on:** WI-005 · **Lane:** B

## Goal
`KeelogAI` per architecture §10: one protocol, two wire adapters, schema-enforced JSON,
tolerant parse + hard-fail policy (L9), capability probes, and a fixture-replay stub that
unblocks every downstream lane offline.

## Deliverables (`Packages/KeelogAI`)
- `ProviderClient.swift`:
  ```swift
  public protocol ProviderClient: Sendable {
    func chat(_ req: ChatRequest) async throws -> ChatResponse
    func listModels() async throws -> [ModelInfo]
    func probe() async throws -> Capabilities
  }
  ```
  `ChatRequest { system, messages:[Message], schema: JSONSchema?, images:[ImagePart], pdf: PDFPart?, maxTokens, webSearch: Bool }`,
  `ChatResponse { text, json(Value)?, finishReason, usage }`. `KeelogError.provider(...)` taxonomy per arch §14.
- `JSONSchema.swift`: minimal builder (object/array/enum/number/string, required) → emits the
  shared schemas `InvoiceExtractionSchema`, `MaintenanceChunkSchema` used by pipelines.
- `OpenAI.swift`: Chat Completions — bearer auth, `response_format json_schema strict`,
  `image_url` data URLs, `file` part with `file_data` for PDF, `finish_reason` mapping;
  `listModels` GET /models; web search → `POST {base}/responses` with
  `tools:[{"type":"web_search_preview"}]` (only when requested + capability true).
- `Anthropic.swift`: Messages — `x-api-key` + `anthropic-version: 2023-06-01`, forced
  `tool_choice` + `input_schema`, `document` base64 block, `image` base64 block,
  `server_tool_use web_search_20250305` + beta header when webSearch, GET /v1/models.
- Transport shared: URLSession with 30s connect/300s request timeouts; retry 429/5xx/network
  exponential backoff 1/2/4s max 4 honoring `Retry-After`; typed `unauthorized` on 401/403 with
  plain-language message; header redaction in logs.
- `StructuredOutput.swift`: fence-strip → bare-array/`{items:[]}` normalization → decode →
  invariant hooks; `finishReason == .length` ⇒ `.truncated` error; one repair-retry (doubles
  maxTokens, appends "output ONLY the complete JSON") then rethrow with raw payloads attached.
- `CapabilityProbe.swift`: ping (1-token "ping"→expect non-empty), `listModels`, optional
  vision probe (1×1 base64 PNG "what color?" accept any non-error) behind explicit call.
  Produces `Capabilities{vision,pdf,webSearch,listModels}`; failures ⇒ flag false, never fatal.
- `StubProvider.swift`: load `[FixtureExchange]` JSON `{requestHash|requestMatch, response}`;
  deterministic; records calls for assertions; used in all package tests from here on.
- Tests (URLProtocol-injected session, no real network): header/auth differences per wire,
  structured-output happy/fenced/bare-array/truncated-retry-twice/fail paths, retry/backoff on
  429 w/ Retry-After, insecure base URL rejection before request, StubProvider replay, JSON
  schema builder golden output.

## Acceptance criteria
- [ ] Both wires verified against canned JSON fixtures byte-for-byte requests (URLProtocol capture)
- [ ] Truncation never yields partial success (test)
- [ ] No secret in any log line / error description (sentinel test)
- [ ] `swift test --package-path Packages/KeelogAI` green

## Verification
Test tails + one captured request fixture per wire pasted in report.
