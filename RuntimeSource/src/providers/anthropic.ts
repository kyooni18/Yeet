import { ProviderError } from "../errors.js";
import { providerFetch, providerFetchAttempts, readJson } from "../http.js";
import type { ProviderFetchLogger } from "../http.js";
import { parseSSE } from "../sse.js";
import { promptCacheCapabilities, supportsAnthropicDeferredToolReferences } from "../cache-capabilities.js";
import type {
  ProviderCallRequest,
  CallResult,
  FetchLike,
  Message,
  ModelInfo,
  ProviderAdapter,
  ProviderState,
  StreamEvent,
  ToolChoice,
} from "../types.js";
import { normalizeFinishReason, normalizeModelInfo, normalizeToolCall, safeJsonParse, selectStableAndRecentIndexes, splitLeadingSystem, toolResultContent, usage } from "../util.js";

export interface AnthropicProviderOptions {
  id?: string;
  apiKey?: string;
  accessToken?: string;
  baseUrl?: string;
  version?: string;
  /** Installed Claude Code version reported with subscription OAuth requests. */
  clientVersion?: string;
  fetch?: FetchLike;
  apiCallLogger?: ProviderFetchLogger;
}

function mapToolChoice(choice: ToolChoice | undefined, model: string): unknown {
  // Sonnet 5.5 currently rejects Anthropic's forced `tool` and `any` choices.
  // Keep its schemas available and let the model select a tool instead.
  if (/^claude-sonnet-5-5(?:-|$)/.test(model)
      && (choice === "required" || (choice !== undefined && typeof choice === "object"))) {
    return { type: "auto" };
  }
  if (!choice || choice === "auto") return { type: "auto" };
  if (choice === "none") return { type: "none" };
  if (choice === "required") return { type: "any" };
  return { type: "tool", name: choice.name };
}

const EPHEMERAL_CACHE_CONTROL = { type: "ephemeral" } as const;
const CONTEXT_MANAGEMENT_BETA = "context-management-2025-06-27";
const THINKING_BINDING_BETA = "thinking-binding-controls-2026-08-01";
const THINKING_DISPLAY_UPDATES_BETA = "thinking-display-updates-2026-08-18";
// Newer models reject subscription requests from Claude Code clients older than
// the version they launched with. Used only when no local Claude Code is found.
const FALLBACK_CLAUDE_CODE_VERSION = "2.1.296";

// Without an explicit maxTokens, the old 4k fallback left no room for adaptive
// thinking plus the answer, so turns stopped with `max_tokens`. Use each
// family's documented output cap; newer Claude 4+ models accept 32k.
function defaultMaxTokens(model: string): number {
  if (/^claude-3-(?:haiku|opus|sonnet)(?:-|$)/.test(model)) return 4_096;
  if (/^claude-3-5-/.test(model)) return 8_192;
  return 32_000;
}

function contextManagementForRequest(request: ProviderCallRequest): unknown | undefined {
  // Recoverable windows own their capacity and immutable history. Provider-side
  // tool clearing would rewrite that history even though our request is unchanged.
  if (request.metadata?.contextManagement === "recoverable-windows") return undefined;
  return request.providerOptions?.context_management;
}

function blockCacheControl(requested: unknown): Record<string, unknown> {
  if (!requested || typeof requested !== "object" || Array.isArray(requested)) {
    return EPHEMERAL_CACHE_CONTROL;
  }
  const value = requested as Record<string, unknown>;
  return {
    type: "ephemeral",
    ...(value.ttl === "1h" ? { ttl: "1h" } : {}),
  };
}

function markLastCacheableBlock(
  content: any[],
  enabled: boolean,
  cacheControl: Record<string, unknown>,
): any[] {
  if (!enabled || content.length === 0) return content;
  const last = content.length - 1;
  content[last] = { ...content[last], cache_control: cacheControl };
  return content;
}

// Claude subscription OAuth tokens only serve non-Haiku models when the system
// prompt opens with Claude Code's identity as its own text block; otherwise the
// API answers with an opaque 429 rate_limit_error.
const CLAUDE_CODE_IDENTITY = "You are Claude Code, Anthropic's official CLI for Claude.";

function mapSystem(
  system: string | undefined,
  promptCacheEnabled: boolean,
  cacheControl: Record<string, unknown>,
  claudeCodeIdentity = false,
): unknown | undefined {
  const identity = claudeCodeIdentity ? [{ type: "text", text: CLAUDE_CODE_IDENTITY }] : [];
  if (!system) return identity.length > 0 ? identity : undefined;
  if (!promptCacheEnabled && identity.length === 0) return system;
  return [
    ...identity,
    { type: "text", text: system, ...(promptCacheEnabled ? { cache_control: cacheControl } : {}) },
  ];
}

function anthropicToolSchema(input: Record<string, unknown>): Record<string, unknown> {
  const schema = { ...input };
  // Anthropic accepts JSON Schema unions below the root, but rejects root-level
  // oneOf/anyOf/allOf on custom tool input_schema. Yeet validates tool arguments
  // locally, so keep the descriptive object schema and drop only the unsupported
  // root combinators instead of weakening nested parameter schemas for Claude.
  delete schema.oneOf;
  delete schema.anyOf;
  delete schema.allOf;
  if (typeof schema.type !== "string") schema.type = "object";
  if (schema.type === "object" && (!schema.properties || typeof schema.properties !== "object" || Array.isArray(schema.properties))) {
    schema.properties = {};
  }
  return schema;
}

function mapTools(
  tools: ProviderCallRequest["tools"],
  deferredTools: NonNullable<ProviderCallRequest["deferredTools"]>,
  promptCacheEnabled: boolean,
  cacheControl: Record<string, unknown>,
): any[] {
  const loaded = (tools ?? []).map((tool) => ({
    name: tool.name,
    ...(tool.description ? { description: tool.description } : {}),
    input_schema: anthropicToolSchema(tool.inputSchema),
  }));
  const deferred = deferredTools.map((tool) => ({
    name: tool.name,
    ...(tool.description ? { description: tool.description } : {}),
    input_schema: anthropicToolSchema(tool.inputSchema),
    defer_loading: true,
  }));
  const mapped: any[] = [...loaded, ...deferred];
  if (!promptCacheEnabled || mapped.length === 0) return mapped;

  // Anthropic's cache hierarchy starts with tools. Keep one breakpoint on the
  // last eagerly-loaded schema so this usually-large, highly stable prefix can
  // survive message-cache churn. Deferred definitions are intentionally kept
  // outside that eagerly-loaded prefix by the provider.
  const index = loaded.length > 0 ? loaded.length - 1 : mapped.length - 1;
  mapped[index] = { ...mapped[index], cache_control: cacheControl };
  return mapped;
}

function toolResultWithDeferredReferences(
  message: Message,
  deferredToolNames: Set<string>,
): unknown {
  const plain = toolResultContent(message);
  if (message.name !== "search_tools" || deferredToolNames.size === 0) return plain;
  const parsed = safeJsonParse(plain) as any;
  const deferred = Array.isArray(parsed?.deferred)
    ? parsed.deferred.filter((name: unknown) => typeof name === "string" && deferredToolNames.has(name))
    : [];
  if (deferred.length === 0) return plain;

  const remainder: Record<string, unknown> = {};
  if (Array.isArray(parsed?.loaded) && parsed.loaded.length > 0) remainder.loaded = parsed.loaded;
  if (parsed?.moreMatches !== undefined) remainder.moreMatches = parsed.moreMatches;
  return [
    ...deferred.map((toolName: string) => ({ type: "tool_reference", tool_name: toolName })),
    ...(Object.keys(remainder).length > 0
      ? [{ type: "text", text: JSON.stringify(remainder) }]
      : []),
  ];
}

function anthropicThinkingBlocks(message: Message, provider: string, model: string): any[] {
  const state = message.providerState;
  if (!state || state.provider !== provider || state.protocol !== "anthropic-messages") return [];
  if (state.model && state.model !== model) return [];
  const data = state.data as any;
  return Array.isArray(data?.thinkingBlocks) ? data.thinkingBlocks : [];
}

function anthropicProviderState(blocks: any[], provider: string, model: string): ProviderState | undefined {
  const thinkingBlocks = blocks.filter((block) => block?.type === "thinking" || block?.type === "redacted_thinking");
  if (thinkingBlocks.length === 0) return undefined;
  return { provider, protocol: "anthropic-messages", model, data: { thinkingBlocks } };
}

function hasActiveThinking(request: ProviderCallRequest): boolean {
  const type = (request.providerOptions?.thinking as Record<string, unknown> | undefined)?.type;
  return type === "enabled" || type === "adaptive";
}

function thinkingBindingForRequest(request: ProviderCallRequest, provider: string): Record<string, unknown> | undefined {
  const thinking = request.providerOptions?.thinking as Record<string, unknown> | undefined;
  // Binding controls are only valid for active thinking configurations. Replayed
  // blocks do not enable thinking, and `disabled` rejects block_binding entirely.
  if (!hasActiveThinking(request)) return undefined;
  const replayingThinking = request.messages.some((message) => message.role === "assistant"
    && anthropicThinkingBlocks(message, provider, request.model).length > 0);
  if (!replayingThinking) return undefined;
  // Tool discovery, context rollover and regenerated prefixes can invalidate a
  // signed block. Let Anthropic verify and drop only mismatches rather than
  // deleting all reasoning state (including valid tool-round-trip state).
  // The deprecated mismatch_behavior alias cannot coexist with its replacement.
  const { mismatch_behavior: _legacyMismatchBehavior, ...binding } =
    (thinking?.block_binding as Record<string, unknown> | undefined) ?? {};
  return {
    ...thinking,
    block_binding: {
      ...binding,
      prefix_mismatch_behavior: "drop_block",
    },
  };
}

function mapMessages(
  messages: Message[],
  promptCacheEnabled: boolean,
  cacheControl: Record<string, unknown>,
  maxExplicitBreakpoints: number,
  deferredToolNames: Set<string>,
  provider: string,
  model: string,
  includeThinking: boolean,
): unknown[] {
  const breakpointCandidates = promptCacheEnabled
    ? messages
      .map((message, index) => message.cacheBreakpoint === true ? index : -1)
      .filter((index) => index >= 0)
    : [];
  const explicitBreakpoints = selectStableAndRecentIndexes(
    breakpointCandidates,
    maxExplicitBreakpoints,
  );
  const output: any[] = [];
  for (const [index, message] of messages.entries()) {
    const cacheBreakpoint = explicitBreakpoints.has(index);
    if (message.role === "tool") {
      const block = {
        type: "tool_result",
        tool_use_id: message.toolCallId ?? message.toolResult?.toolCallId ?? "",
        content: toolResultWithDeferredReferences(message, deferredToolNames),
        ...(message.toolResult?.isError !== undefined ? { is_error: message.toolResult.isError } : {}),
        ...(cacheBreakpoint ? { cache_control: cacheControl } : {}),
      };
      const last = output.at(-1);
      if (last?.role === "user" && Array.isArray(last.content)) last.content.push(block);
      else output.push({ role: "user", content: [block] });
      continue;
    }

    if (message.role === "assistant") {
      const content: any[] = [];
      const thinkingBlocks = anthropicThinkingBlocks(message, provider, model);
      // Signatures bind reasoning to the exact message prefix and tool list.
      // A follow-up that no longer enables thinking cannot use the binding
      // controls, so it must not replay signed blocks from an earlier turn.
      if (includeThinking) content.push(...thinkingBlocks);
      if (message.content) content.push({ type: "text", text: message.content });
      for (const tool of message.toolCalls ?? []) {
        content.push({ type: "tool_use", id: tool.id, name: tool.name, input: tool.arguments });
      }
      // A thinking-only assistant turn becomes empty after stripping. Anthropic
      // rejects empty content arrays, so omit that now-empty historical turn.
      if (!includeThinking && thinkingBlocks.length > 0 && content.length === 0) continue;
      output.push({ role: "assistant", content: markLastCacheableBlock(content, cacheBreakpoint, cacheControl) });
      continue;
    }

    if (message.images?.length) {
      const content = [
        ...(message.content ? [{ type: "text", text: message.content }] : []),
        ...message.images.map((image) => ({
          type: "image",
          source: { type: "base64", media_type: image.mediaType, data: image.data },
        })),
      ];
      output.push({
        role: "user",
        content: markLastCacheableBlock(content, cacheBreakpoint, cacheControl),
      });
    } else if (cacheBreakpoint) {
      output.push({
        role: "user",
        content: [{ type: "text", text: message.content ?? "", cache_control: cacheControl }],
      });
    } else {
      output.push({ role: "user", content: message.content ?? "" });
    }
  }
  return output;
}

function requestBody(
  request: ProviderCallRequest,
  stream: boolean,
  providerId = "anthropic",
  claudeCodeIdentity = false,
): Record<string, unknown> {
  // Only the immutable leading system prefix belongs in Anthropic's top-level
  // system field. Request-local coordinator overlays intentionally remain at
  // the tail, where mapMessages represents them as user guidance. Hoisting
  // those volatile overlays invalidates the provider prompt prefix every
  // agent round.
  const split = splitLeadingSystem(request.messages, request.system);
  const promptCacheEnabled = request.promptCache !== false;
  const requestedCacheControl = request.providerOptions?.cache_control;
  const contextManagement = contextManagementForRequest(request);
  const thinkingBinding = thinkingBindingForRequest(request, providerId);
  const {
    cache_control: _cacheControl,
    context_management: _contextManagement,
    ...providerOptions
  } = request.providerOptions ?? {};
  const cacheCapabilities = promptCacheCapabilities("anthropic", request.model);
  const deferredTools = request.toolChoice !== "none"
    && supportsAnthropicDeferredToolReferences(request.model)
    && request.tools?.some((tool) => tool.name === "search_tools")
    ? (request.deferredTools ?? []).filter((tool) => !request.tools?.some((loaded) => loaded.name === tool.name))
    : [];
  const deferredToolNames = new Set(deferredTools.map((tool) => tool.name));
  const explicitBreakpointCount = split.messages.filter((message) => message.cacheBreakpoint === true).length;
  const explicitCacheControl = blockCacheControl(requestedCacheControl);
  const mappedTools = mapTools(request.tools, deferredTools, promptCacheEnabled, explicitCacheControl);
  const reservedPrefixBreakpoints = Number(promptCacheEnabled && mappedTools.length > 0)
    + Number(promptCacheEnabled && Boolean(split.system));
  // A coordinator-selected explicit marker already identifies the reusable
  // prefix. Do not also cache the volatile request tail automatically: Yeet's
  // orientation/retry overlays intentionally change every round and a paid
  // automatic cache write there cannot be reused. Callers without an explicit
  // boundary retain Anthropic's normal automatic caching behavior. Prefix
  // breakpoints for tools/system are reserved first because they are reusable
  // across more turns than message-level cache writes.
  const automaticCacheEnabled = promptCacheEnabled && explicitBreakpointCount === 0;
  const maxMessageBreakpoints = automaticCacheEnabled
    ? 0
    : Math.max(0, (cacheCapabilities.maxExplicitBreakpoints ?? 0) - reservedPrefixBreakpoints);
  return {
    ...providerOptions,
    ...(thinkingBinding ? { thinking: thinkingBinding } : {}),
    model: request.model,
    max_tokens: request.maxTokens ?? defaultMaxTokens(request.model),
    messages: mapMessages(
      split.messages,
      promptCacheEnabled,
      explicitCacheControl,
      maxMessageBreakpoints,
      deferredToolNames,
      providerId,
      request.model,
      hasActiveThinking(request),
    ),
    stream,
    ...(split.system || claudeCodeIdentity
      ? { system: mapSystem(split.system, promptCacheEnabled, explicitCacheControl, claudeCodeIdentity) }
      : {}),
    ...(request.temperature !== undefined ? { temperature: request.temperature } : {}),
    ...(mappedTools.length > 0 ? { tools: mappedTools } : {}),
    ...(request.toolChoice ? { tool_choice: mapToolChoice(request.toolChoice, request.model) } : {}),
    ...(request.providerMetadata ? { metadata: request.providerMetadata } : {}),
    ...(contextManagement !== undefined ? { context_management: contextManagement } : {}),
    ...(automaticCacheEnabled
      ? { cache_control: blockCacheControl(requestedCacheControl) }
      : {}),
  };
}

function cacheCreationTokens(value: any): number | undefined {
  if (typeof value?.cache_creation_input_tokens === "number") return value.cache_creation_input_tokens;
  const creation = value?.cache_creation;
  if (!creation || typeof creation !== "object") return undefined;
  const fiveMinute = typeof creation.ephemeral_5m_input_tokens === "number" ? creation.ephemeral_5m_input_tokens : 0;
  const oneHour = typeof creation.ephemeral_1h_input_tokens === "number" ? creation.ephemeral_1h_input_tokens : 0;
  return fiveMinute + oneHour || undefined;
}

function inclusiveAnthropicInputTokens(
  ordinary: number | undefined,
  cached: number | undefined,
  cacheWrite: number | undefined,
): number | undefined {
  if (ordinary === undefined && cached === undefined && cacheWrite === undefined) return undefined;
  return (ordinary ?? 0) + (cached ?? 0) + (cacheWrite ?? 0);
}

export class AnthropicProvider implements ProviderAdapter {
  readonly id: string;
  readonly #apiKey: string | undefined;
  readonly #accessToken: string | undefined;
  readonly #baseUrl: string;
  readonly #version: string;
  readonly #clientVersion: string;
  readonly #fetch: FetchLike | undefined;
  readonly #apiCallLogger: ProviderFetchLogger | undefined;

  constructor(options: AnthropicProviderOptions = {}) {
    this.id = options.id ?? "anthropic";
    this.#apiKey = options.apiKey;
    this.#accessToken = options.accessToken;
    this.#baseUrl = (options.baseUrl ?? "https://api.anthropic.com").replace(/\/$/, "");
    this.#version = options.version ?? "2023-06-01";
    this.#clientVersion = options.clientVersion ?? FALLBACK_CLAUDE_CODE_VERSION;
    this.#fetch = options.fetch;
    this.#apiCallLogger = options.apiCallLogger;
  }

  #headers(request?: ProviderCallRequest): Record<string, string> {
    if (!this.#apiKey && !this.#accessToken) {
      if (this.id === "claude") {
        throw new Error("Claude subscription OAuth token is missing or expired. Run `claude auth login` to sign in again.");
      }
      throw new Error(`Missing API key or OAuth token for ${this.id}`);
    }
    const betas = [
      ...(this.#accessToken ? ["oauth-2025-04-20"] : []),
      ...(request && contextManagementForRequest(request) !== undefined ? [CONTEXT_MANAGEMENT_BETA] : []),
      ...(request && (thinkingBindingForRequest(request, this.id)
        || (request.providerOptions?.thinking as any)?.block_binding) ? [THINKING_BINDING_BETA] : []),
      ...(request && (request.providerOptions?.thinking as any)?.display === "updates" ? [THINKING_DISPLAY_UPDATES_BETA] : []),
    ];
    return {
      ...(this.#accessToken
        ? { authorization: `Bearer ${this.#accessToken}` }
        : { "x-api-key": this.#apiKey! }),
      ...(betas.length > 0 ? { "anthropic-beta": betas.join(",") } : {}),
      // Claude subscription OAuth credentials are Claude Code credentials, not
      // general Anthropic API tokens. The service validates the Claude Code
      // client identity in addition to the OAuth beta and bearer token.
      ...(this.id === "claude" && this.#accessToken ? { "user-agent": `claude-cli/${this.#clientVersion} (external, cli)`, "x-app": "cli" } : {}),
      "anthropic-version": this.#version,
      "content-type": "application/json",
    };
  }

  get #claudeSubscription(): boolean {
    return this.id === "claude" && this.#accessToken !== undefined;
  }

  async listModels(): Promise<string[]> {
    return (await this.listModelInfo()).map((model) => model.id);
  }

  async listModelInfo(): Promise<ModelInfo[]> {
    const models: ModelInfo[] = [];
    const seen = new Set<string>();
    let afterId: string | undefined;

    do {
      const url = new URL(`${this.#baseUrl}/v1/models`);
      if (afterId) url.searchParams.set("after_id", afterId);
      const response = await providerFetch(
        url,
        { method: "GET", headers: this.#headers() },
        {
          provider: this.id,
          ...(this.#fetch ? { fetch: this.#fetch } : {}),
          ...(this.#apiCallLogger ? { apiCallLogger: this.#apiCallLogger } : {}),
        },
      );
      const raw = await readJson<any>(response);
      for (const model of normalizeModelInfo(raw)) {
        if (!seen.has(model.id)) {
          seen.add(model.id);
          models.push(model);
        }
      }
      const next = raw.has_more && typeof raw.last_id === "string" ? raw.last_id : undefined;
      if (!next || next === afterId) break;
      afterId = next;
    } while (afterId);

    return models;
  }

  async complete(request: ProviderCallRequest): Promise<CallResult> {
    const response = await providerFetch(
      `${this.#baseUrl}/v1/messages`,
      { method: "POST", headers: this.#headers(request), body: JSON.stringify(requestBody(request, false, this.id, this.#claudeSubscription)) },
      {
        provider: this.id,
        ...(this.#fetch ? { fetch: this.#fetch } : {}),
        ...(this.#apiCallLogger ? { apiCallLogger: this.#apiCallLogger } : {}),
        ...(request.timeoutMs !== undefined ? { timeoutMs: request.timeoutMs } : {}),
        ...(request.retry ? { retry: request.retry } : {}),
        ...(request.signal ? { signal: request.signal } : {}),
      },
    );
    const transportAttempts = providerFetchAttempts(response);
    const raw = await readJson<any>(response);
    const text = (raw.content ?? []).filter((b: any) => b.type === "text").map((b: any) => b.text).join("");
    const reasoningSummary = (raw.content ?? [])
      .filter((b: any) => b.type === "thinking" && typeof b.thinking === "string")
      .map((b: any) => b.thinking)
      .filter((chunk: string) => chunk.length > 0)
      .join("\n\n");
    const extraSummary = (raw.content ?? [])
      .filter((b: any) => b.type === "thinking" && typeof b.summary === "string")
      .map((b: any) => b.summary)
      .join("");
    const toolCalls = (raw.content ?? [])
      .filter((b: any) => b.type === "tool_use")
      .map((b: any, index: number) => normalizeToolCall(b.id, b.name, b.input, index));
    const providerState = anthropicProviderState(raw.content ?? [], this.id, request.model);
    const cachedInputTokens = raw.usage?.cache_read_input_tokens;
    const cacheWriteInputTokens = cacheCreationTokens(raw.usage);
    const inputTokens = inclusiveAnthropicInputTokens(
      raw.usage?.input_tokens,
      cachedInputTokens,
      cacheWriteInputTokens,
    );
    const outputTokens = raw.usage?.output_tokens;
    const normalizedUsage = usage(
      inputTokens,
      raw.usage?.output_tokens,
      inputTokens !== undefined && outputTokens !== undefined ? inputTokens + outputTokens : undefined,
      cachedInputTokens,
      cacheWriteInputTokens,
      raw.usage?.output_tokens_details?.thinking_tokens,
      transportAttempts,
    );

    return {
      provider: this.id,
      model: raw.model ?? request.model,
      ...(raw.id ? { id: raw.id } : {}),
      text,
      ...(reasoningSummary || extraSummary ? { reasoningSummary: [reasoningSummary, extraSummary].filter(Boolean).join("\n\n") } : {}),
      toolCalls,
      ...(providerState ? { providerState } : {}),
      finishReason: normalizeFinishReason(raw.stop_reason),
      ...(normalizedUsage ? { usage: normalizedUsage } : {}),
      raw,
    };
  }

  async *stream(request: ProviderCallRequest): AsyncIterable<StreamEvent> {
    const response = await providerFetch(
      `${this.#baseUrl}/v1/messages`,
      { method: "POST", headers: this.#headers(request), body: JSON.stringify(requestBody(request, true, this.id, this.#claudeSubscription)) },
      {
        provider: this.id,
        ...(this.#fetch ? { fetch: this.#fetch } : {}),
        ...(this.#apiCallLogger ? { apiCallLogger: this.#apiCallLogger } : {}),
        ...(request.timeoutMs !== undefined ? { timeoutMs: request.timeoutMs } : {}),
        ...(request.retry ? { retry: request.retry } : {}),
        ...(request.signal ? { signal: request.signal } : {}),
      },
    );
    const transportAttempts = providerFetchAttempts(response);

    let started = false;
    let model = request.model;
    let id: string | undefined;
    let finishReason = normalizeFinishReason(undefined);
    let inputTokens: number | undefined;
    let outputTokens: number | undefined;
    let cachedInputTokens: number | undefined;
    let cacheWriteInputTokens: number | undefined;
    let reasoningTokens: number | undefined;
    const tools = new Map<number, { id?: string; name?: string; json: string }>();
    const thinkingBlocks = new Map<number, any>();

    for await (const event of parseSSE(response)) {
      let raw: any;
      try {
        raw = JSON.parse(event.data);
      } catch {
        continue;
      }

      if (raw.type === "message_start") {
        model = raw.message?.model ?? model;
        id = raw.message?.id ?? id;
        inputTokens = raw.message?.usage?.input_tokens ?? inputTokens;
        cachedInputTokens = raw.message?.usage?.cache_read_input_tokens ?? cachedInputTokens;
        cacheWriteInputTokens = cacheCreationTokens(raw.message?.usage) ?? cacheWriteInputTokens;
        reasoningTokens = raw.message?.usage?.output_tokens_details?.thinking_tokens ?? reasoningTokens;
        if (!started) {
          started = true;
          yield { type: "start", provider: this.id, model, ...(id ? { id } : {}) };
        }
        continue;
      }

      if (!started) {
        started = true;
        yield { type: "start", provider: this.id, model };
      }

      if (raw.type === "error") {
        throw new ProviderError(raw.error?.message ?? "Anthropic stream failed", { provider: this.id, retryable: raw.error?.type === "overloaded_error" });
      }
      if (raw.type === "content_block_start" && raw.content_block?.type === "server_tool_use") {
        const name = raw.content_block.name ?? "tool";
        yield { type: "activity", title: name === "web_search" ? "Searching web" : name === "web_fetch" ? "Reading web page" : `Running ${name.replaceAll("_", " ")}`, detail: "Provider-managed tool" };
      } else if (raw.type === "content_block_start" && raw.content_block?.type === "tool_use") {
        const index = raw.index ?? 0;
        tools.set(index, {
          id: raw.content_block.id,
          name: raw.content_block.name,
          json: raw.content_block.input && Object.keys(raw.content_block.input).length
            ? JSON.stringify(raw.content_block.input)
            : "",
        });
        yield {
          type: "tool-call-delta",
          index,
          ...(raw.content_block.id ? { id: raw.content_block.id } : {}),
          ...(raw.content_block.name ? { name: raw.content_block.name } : {}),
        };
      } else if (raw.type === "content_block_start"
          && (raw.content_block?.type === "thinking" || raw.content_block?.type === "redacted_thinking")) {
        const index = raw.index ?? 0;
        thinkingBlocks.set(index, { ...raw.content_block });
        yield { type: "reasoning-start" };
        if (raw.content_block.thinking) yield { type: "reasoning-summary-delta", delta: raw.content_block.thinking };
        if (raw.content_block.summary) yield { type: "reasoning-summary-delta", delta: raw.content_block.summary };
      } else if (raw.type === "content_block_start" && raw.content_block?.type === "text") {
        // Some Messages-compatible endpoints put commentary in the initial
        // block rather than a later delta. Keep those middle messages too.
        if (raw.content_block.text) yield { type: "text-delta", delta: raw.content_block.text };
      } else if (raw.type === "content_block_delta" && raw.delta?.type === "text_delta") {
        if (raw.delta.text) yield { type: "text-delta", delta: raw.delta.text };
      } else if (raw.type === "content_block_delta" && raw.delta?.type === "thinking_delta") {
        const index = raw.index ?? 0;
        const current = thinkingBlocks.get(index) ?? { type: "thinking", thinking: "" };
        current.thinking = `${current.thinking ?? ""}${raw.delta.thinking ?? ""}`;
        thinkingBlocks.set(index, current);
        if (raw.delta.thinking) yield { type: "reasoning-summary-delta", delta: raw.delta.thinking };
      } else if (raw.type === "content_block_delta" && raw.delta?.type === "signature_delta") {
        const index = raw.index ?? 0;
        const current = thinkingBlocks.get(index) ?? { type: "thinking", thinking: "" };
        current.signature = `${current.signature ?? ""}${raw.delta.signature ?? ""}`;
        thinkingBlocks.set(index, current);
      } else if (raw.type === "content_block_delta" && raw.delta?.type === "thinking_summary_delta") {
        const index = raw.index ?? 0;
        const current = thinkingBlocks.get(index) ?? { type: "thinking", thinking: "" };
        current.summary = `${current.summary ?? ""}${raw.delta.summary ?? ""}`;
        thinkingBlocks.set(index, current);
        if (raw.delta.summary) yield { type: "reasoning-summary-delta", delta: raw.delta.summary };
      } else if (raw.type === "content_block_delta" && raw.delta?.type === "input_json_delta") {
        const index = raw.index ?? 0;
        const current = tools.get(index) ?? { json: "" };
        current.json += raw.delta.partial_json ?? "";
        tools.set(index, current);
        if (raw.delta.partial_json) {
          yield { type: "tool-call-delta", index, argumentsDelta: raw.delta.partial_json };
        }
      } else if (raw.type === "message_delta") {
        finishReason = normalizeFinishReason(raw.delta?.stop_reason);
        outputTokens = raw.usage?.output_tokens ?? outputTokens;
        reasoningTokens = raw.usage?.output_tokens_details?.thinking_tokens ?? reasoningTokens;
      }
    }

    for (const [index, tool] of [...tools.entries()].sort(([a], [b]) => a - b)) {
      yield {
        type: "tool-call",
        index,
        toolCall: normalizeToolCall(tool.id, tool.name, safeJsonParse(tool.json), index),
      };
    }

    const inclusiveInputTokens = inclusiveAnthropicInputTokens(
      inputTokens,
      cachedInputTokens,
      cacheWriteInputTokens,
    );
    const normalizedUsage = usage(
      inclusiveInputTokens,
      outputTokens,
      inclusiveInputTokens !== undefined && outputTokens !== undefined
        ? inclusiveInputTokens + outputTokens
        : undefined,
      cachedInputTokens,
      cacheWriteInputTokens,
      reasoningTokens,
      transportAttempts,
    );
    const normalizedProviderState = anthropicProviderState(
      [...thinkingBlocks.entries()].sort(([a], [b]) => a - b).map(([, block]) => block),
      this.id,
      request.model,
    );
    yield {
      type: "finish",
      finishReason,
      ...(normalizedUsage ? { usage: normalizedUsage } : {}),
      ...(normalizedProviderState ? { providerState: normalizedProviderState } : {}),
    };
  }
}
