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
3. Map Yeet error classes (Ch01 `ProviderError`/retry rules) onto `GenericAIError.http(status:body:)`; retry policy lives in `HTTPProvider.maxRetries` — verify it matches Ch01's retry table before relying on it. UNVERIFIED: GenericAI's retry semantics (not read in detail).
4. Gaps in §2 are work items; each cites the Yeet spec section that defines required behavior.

## UNVERIFIED
- U-07-01 GenericAI retry/backoff behavior vs Ch01 retry table (Provider.swift not read line-by-line).
- U-07-02 Exact request bodies of GenericAI formats vs Yeet's adapters (Ch01 §6).
- U-07-03 Whether GenericAI preserves Anthropic thinking `signature`/redacted blocks and Gemini thought signatures in all paths (README claims yes; tests not run).
