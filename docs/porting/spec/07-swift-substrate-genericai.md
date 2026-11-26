# Chapter 07 — Swift substrate: GenericAI (`~/Code/GenericAI`)

The Swift port is to be built on the existing local library **GenericAI** (`~/Code/GenericAI`, SwiftPM package `GenericAI`, Swift 6.4, macOS 13+/iOS 16+, no dependencies; git HEAD at time of writing `30a50f4`). This chapter maps Yeet's provider/sidecar responsibilities (Ch01 §3–§8, Ch06 §6–§7) onto GenericAI and lists what GenericAI lacks. Everything about GenericAI below was read from its README and `Sources/GenericAI/*` (2742 lines); behavior of its provider formats was NOT re-verified against live APIs.

## 1. What GenericAI provides (verified from source)
| Area | GenericAI | File |
|---|---|---|
| Messages | `Message{role, parts}`; `Part` = text / media / toolCall / toolResult / reasoning (with `signature`, `format`, `id`) ; `Media` (png/jpeg/pdf/url/data, `detail`) | Message.swift |
| Tools | `Tool(name, description, parameters: Schema/JSON, handler)`, `ToolCall{id,name,arguments,signature}`, `ToolResult{callID,name,content,isError}`, `Toolbox.run(calls)` (concurrent) | Tool.swift |
| Request | `ChatRequest{model,messages,tools,toolChoice(auto/none/required/tool),maxTokens,temperature,reasoning,reasoningBudget,imageDetail,maxImageDimension,extra}`; `extra` deep-merged into the provider body | Request.swift |
| Reasoning | open `ReasoningEffort` (none…ultra); per-provider mapping (Anthropic adaptive `thinking` + `output_config.effort`; OpenAI `reasoning.effort`; Gemini `thinkingLevel`/`thinkingBudget`; chat-compatible `reasoning_effort`); `supportedReasoningEfforts()`, `reasoningClamped` | Request.swift, Models.swift, Formats/* |
| Streaming | `StreamEvent` = `.text`, `.reasoning`, `.toolCall` (complete), `.done(ChatResponse)` | Request.swift |
| Usage | normalized `Usage{inputTokens(total incl. cache), outputTokens(incl. reasoning), cachedInputTokens, cacheWriteTokens, reasoningTokens, requests}`; `UsageTracker` (+pricing) | Request.swift, UsageTracker.swift |
| Providers | `HTTPProvider(name,baseURL,format,auth,headers,body,maxRetries,session)`; presets: openAI (Responses), openAIChat, codex (reads `~/.codex/auth.json`, auto-refresh), anthropic, gemini, openRouter, openCode, mistral, deepSeek, moonshot, qwen, zhipu, miniMax, ollama, openAICompatible | Provider.swift, Providers.swift, CodexAuth.swift |
| Formats | OpenAI Responses, Chat Completions, Anthropic Messages (`autoCache` adds top-level `cache_control:{type:"ephemeral"}`), Gemini | Formats/* |
| Token count | exact on Anthropic/Gemini/OpenAI Responses, estimate elsewhere | Models.swift |
| Models | `models()`, `modelInfo()` (context window, max output, vision, reasoning levels) | Models.swift |
| MCP client | `MCPClient.stdio/http` (protocol `2025-06-18`, `tools()` → `[Tool]`, `callTool`), HTTP session header | MCP.swift |
| Image prep | ImageIO downscale by `ImageDetail` | ImageProcessing.swift |
| Loop helper | `LLM.run(&history, tools:)` (≤20 steps) — NOT a harness; Yeet's loop (Ch02) replaces it | LLM.swift |

## 2. Mapping of Yeet components
| Yeet component (spec) | Swift implementation |
|---|---|
| Sidecar NDJSON bridge (`BridgeClient` ⇄ `RuntimeSource/bridge.ts`, Ch01 §3–§4) | **Not needed**: call GenericAI in-process. Keep the *semantic* contract: `CallRequest` → `ChatRequest`; `CallResult`/events → `StreamEvent`/`ChatResponse`. |
| Provider adapters & HTTP wire formats (Ch01 §6) | GenericAI `HTTPProvider` + `APIFormat`. Verify per-provider request shapes against Ch01 §6 where Yeet-specific behavior exists (e.g. headers, beta flags). |
| Reasoning policy (`request-policy.ts`, Ch06 §10) | Re-implement as a pure function `CallRequest → (ReasoningEffort?, extra)` in the harness; GenericAI covers the *transport* of effort but NOT: OpenAI `summary:"auto"`, Anthropic `thinking.display:"updates"`, adaptive-vs-manual selection per model id, Gemini 2.5 budgets 1024/8192/24576, EXAONE `chat_template_kwargs.preserve_thinking`, OpenRouter `reasoning.enabled`. Put these in `LLM.extra`. |
| Prompt-cache planning (Ch02 §12; sidecar `cache-capabilities.ts`) | GenericAI offers Anthropic `autoCache` only. Explicit breakpoints, OpenAI `prompt_cache_key`/Codex session keys, cost-aware `promptCache` disabling (Ch01 §6 `applyCacheCostPolicy`) must be added via `extra` or a wrapper `Provider`. |
| Auth (Ch01 §8): API keys, Claude Code OAuth token reuse, Codex login, Gemini OAuth, Mistral, Antigravity | GenericAI: env-var keys and Codex `auth.json` only. Claude-Code credential reuse, Gemini OAuth, usage/quota endpoints (`provider-usage.ts`) and the credential store (`credentials.json`) must be implemented in the harness (as `Auth` closures/custom `Provider`s). |
| Model catalog/pricing (`model-metadata.ts`, `pricing.ts`) | Partially: `models()`/`modelInfo()`; models.dev enrichment and pricing tables are separate work (`UsageTracker.cost` accepts a pricing map). |
| Request compaction (`RuntimeSource/src/compact/*`) | Not provided — port from the sidecar source (TS, ~985 lines) as harness code. NOTE: Ch01/Ch02 describe its triggers; the algorithm file set is `autoCompactor.ts`, `requestCompactor.ts`, `contextAssembler.ts`, `prompt.ts`. |
| Fields of Yeet `CallRequest` with no GenericAI counterpart | `contextKey`, `deferredTools` (provider deferred-tool search), `attachedCapabilities`, `providerMetadata`, `timeoutMs`, `retry`, `promptCache`, `providerOptions` (→ `extra`). |
| MCP client (Ch06 §6) | GenericAI `MCPClient` is a subset: protocol `2025-06-18` only; no modern `2026-07-28` discovery (`server/discover`, `_meta` protocol params, `Mcp-Method`/`Mcp-Name`/`Mcp-Param-*` headers), no elicitation (native-app approval), no OAuth (`mcp-auth.ts`), no SSE response parsing check, no pagination of `tools/list` verified, no persistent config (`mcp.json`). Extend or replace per Ch06 §6/§8. |
| Tool schema surface (Ch03 §15 verbatim JSON schemas) | Use `Tool(..., parameters: .raw(json))` so the exact schemas are sent unchanged. |

## 3. Integration rules
1. The harness (Ch02–Ch06) owns the agent loop, tool registry, sandbox and persistence; GenericAI is used only for `provider.stream(request)` and model discovery. Do not use `LLM.run`.
2. Preserve reasoning parts and tool-call `signature`s exactly as returned (GenericAI stores them in `Part.reasoning`/`ToolCall.signature`); Ch02 history helpers depend on append-only exactness.
3. Map Yeet error classes (Ch01 `ProviderError`/retry rules) onto `GenericAIError.http(status:body:)`; retry policy lives in `HTTPProvider.maxRetries` — it does NOT match Ch01's retry table (see §4.1); wrap it.
4. Gaps in §2 are work items; each cites the Yeet spec section that defines required behavior.

## 4. Verified comparisons (read `Provider.swift`, `Formats/*.swift` line by line)
### 4.1 Retry/transport vs Ch01 §5.2 (resolves U-07-01) — GenericAI does NOT match
| Aspect | Yeet (Ch01 §5.2) | GenericAI `HTTPProvider.run` |
|---|---|---|
| Attempts | `maxAttempts` 3 (request-overridable) | `maxRetries` 2 retries (3 attempts), per provider, not per request |
| Retryable statuses | 408, 409, 425, 429 (except quota-exhausted bodies), ≥500 | only 429 and ≥500 |
| Backoff | `min(maxDelayMs=5000, 300·2^(n-1))` ±20 % jitter; honors `retry-after-ms`/`retry-after` and Google `RetryInfo` | fixed `500 ms · 2^attempt` (1 s, 2 s), no jitter, ignores `Retry-After` |
| Network errors | retried | thrown immediately (not retried) |
| Timeout | per-request `timeoutMs` (abort signal) | `URLRequest.timeoutInterval = 600` fixed |
| Error body | `ProviderHTTPError{status,statusText,retryable,responseBody,requestId}` | `GenericAIError.http(status, body ≤ ~20 000 chars)`; no request-id/retryable flag |
Port action: wrap `HTTPProvider` (or replace `run`) with a Yeet-compatible retry layer implementing Ch01 §5.2 verbatim, `maxRetries: 0` on the inner provider.
### 4.2 SSE parsing
Lines are read with `AsyncBytes.lines` (which drops empty lines), so events are dispatched on a new `event:` line, a blank line, or when a following `data:` line arrives after the accumulated data already parses as complete JSON; `:` comments are skipped; `[DONE]` ignored; CRLF handled. Equivalent for well-formed one-line-per-event streams; multi-line `data:` payloads rely on JSON completeness.
### 4.3 Reasoning signatures (resolves U-07-03)
Verified in source: Anthropic `thinking` (+`signature_delta`) and `redacted_thinking` (stored with `id:"redacted"`, `signature = data`) are replayed only when `format == anthropic`; Gemini `thoughtSignature` on function calls, thought parts and text parts is preserved and replayed (`thought:true` parts); OpenAI Responses `reasoning` items replay `encrypted_content` from `signature`. Reasoning from a different provider format is dropped on replay (Yeet's adapters behave likewise per Ch01 §6). Chat Completions has no signature path (reasoning text only). Behavior under tests: not executed.
### 4.4 Remaining request-body comparison (U-07-02)
Only partially compared: GenericAI sets `Accept: text/event-stream`, `Content-Type: application/json`, per-format headers, deep-merges provider `body` then `ChatRequest.extra`. Field-by-field comparison of each format's body against Ch01 §6 (Yeet's adapters) was NOT performed; treat Ch01 §6 as authoritative and diff against `Formats/*.swift` when porting.

## UNVERIFIED
- U-07-01 RESOLVED (§4.1): retry semantics differ; a Yeet-compatible retry layer is required.
- U-07-02 Field-by-field request bodies of GenericAI formats vs Yeet's adapters (Ch01 §6) — only headers/merge order compared (§4.4).
- U-07-03 RESOLVED in source (§4.3); not exercised by running tests.
