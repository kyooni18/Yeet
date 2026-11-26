import type { CallRequest } from "./types.js";
import { parseModelId } from "./types.js";

type ReasoningLevel = "low" | "medium" | "high" | "xhigh" | "max";

function record(value: unknown): Record<string, unknown> {
  return value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function selectedReasoningLevel(request: CallRequest): ReasoningLevel | undefined {
  const value = request.metadata?.reasoningLevel?.trim().toLowerCase();
  return (["low", "medium", "high", "xhigh", "max"] as const).find((level) => level === value);
}

function isAuxiliary(request: CallRequest): boolean {
  return request.metadata?.purpose === "session-title" || request.metadata?.purpose === "context-compaction";
}

function gptVersion(model: string): { major: number; minor: number } | undefined {
  const match = /^gpt-(\d+)(?:\.(\d+))?/.exec(model);
  if (!match) return undefined;
  return { major: Number(match[1]), minor: Number(match[2] ?? 0) };
}

function openAIAuxiliaryEffort(model: string): "minimal" | "none" | "low" {
  const version = gptVersion(model);
  if (!version) return "minimal";
  if (version.major > 5) return "low";
  if (version.major === 5 && version.minor >= 6) return "none";
  return "minimal";
}

function normalizeOpenAIEffort(model: string, requested: ReasoningLevel): ReasoningLevel {
  const version = gptVersion(model);
  if ((requested === "xhigh" || requested === "max")
      && !(version && (version.major > 5 || (version.major === 5 && version.minor >= 6)))) {
    return "high";
  }
  return requested;
}

/** Parse `claude-<family>-<major>[.-<minor>]` ignoring dated suffixes (8 digits) and case. */
function claudeVersion(model: string): { family: string; major: number; minor: number } | undefined {
  const match = /^claude-(fable|mythos|opus|sonnet|haiku)-(\d{1,2})(?:[.-](\d{1,2}))?(?![\d])/i.exec(model.trim());
  if (!match) return undefined;
  return { family: (match[1] ?? "").toLowerCase(), major: Number(match[2]), minor: Number(match[3] ?? 0) };
}

function anthropicEffort(model: string, requested: ReasoningLevel): ReasoningLevel | undefined {
  const version = claudeVersion(model);
  if (!version) return undefined;
  const modern = version.major >= 5 || (version.major === 4 && version.minor >= 6 && version.family !== "haiku");
  if (!modern) return undefined;
  if ((requested === "xhigh" || requested === "max") && version.major === 4 && version.minor === 6) return "high";
  return requested;
}

function supportsAnthropicProgressUpdates(model: string): boolean {
  return /^claude-(?:fable|mythos)-5(?:\.|-|$)/.test(model)
    || /^claude-(?:opus|sonnet)-5[.-](?:5|[6-9]|\d{2,})(?:-|$)/.test(model)
    || /^claude-(?:fable|mythos|opus|sonnet)-[6-9](?:\.|-|$)/.test(model);
}

function geminiThinkingConfig(model: string, requested: ReasoningLevel): Record<string, unknown> | undefined {
  if (/^gemini-3(?:\.|-|$)/.test(model)) {
    let thinkingLevel: "low" | "medium" | "high" = requested === "xhigh" || requested === "max"
      ? "high"
      : requested;
    if (/^gemini-3-pro-preview(?:-|$)/.test(model) && thinkingLevel === "medium") thinkingLevel = "high";
    if (/^gemini-3\.1-flash-lite-image(?:-|$)/.test(model) && thinkingLevel !== "high") thinkingLevel = "high";
    return { thinkingLevel };
  }
  if (/^gemini-2\.5-(?:pro|flash|flash-lite)(?:-|$)/.test(model)) {
    const thinkingBudget = requested === "low" ? 1_024 : requested === "medium" ? 8_192 : 24_576;
    return { thinkingBudget };
  }
  return undefined;
}

/** Apply one provider-aware reasoning policy without overriding explicit raw provider choices. */
export function withReasoningPolicy(request: CallRequest): CallRequest {
  const parsed = parseModelId(request.model);
  const requested = selectedReasoningLevel(request);
  const auxiliary = isAuxiliary(request);
  const existing = request.providerOptions ?? {};
  const openCode = parsed.provider === "opencode" || parsed.provider === "opencode-go";
  const routedModel = parsed.model.includes("/") ? parsed.model.slice(parsed.model.indexOf("/") + 1) : parsed.model;
  const anthropicRoute = parsed.provider === "anthropic"
    || parsed.provider === "claude"
    || parsed.provider === "claude-api"
    || (openCode && routedModel.startsWith("claude-"));
  const geminiRoute = parsed.provider === "gemini"
    || parsed.provider === "gemini-web"
    || (openCode && routedModel.startsWith("gemini-"));

  if (["openai", "codex-cli", "opencode", "opencode-go"].includes(parsed.provider)
      && /^(?:gpt-|o\d|muse-spark-|grok-)/.test(routedModel)) {
    if (existing.reasoning !== undefined) {
      const reasoning = record(existing.reasoning);
      return reasoning.summary !== undefined ? request : {
        ...request, providerOptions: { ...existing, reasoning: { ...reasoning, summary: "auto" } },
      };
    }
    const effort = requested
      ? normalizeOpenAIEffort(routedModel, requested)
      : auxiliary
        ? openAIAuxiliaryEffort(routedModel)
        : "low";
    return {
      ...request,
      providerOptions: { ...existing, reasoning: { effort, summary: "auto" } },
    };
  }

  if (anthropicRoute) {
    const outputConfig = record(existing.output_config);
    const effort = anthropicEffort(routedModel, requested ?? (auxiliary ? "low" : "high"));
    const adaptive = effort !== undefined || /^claude-mythos-preview(?:-|$)/.test(routedModel);
    const manual = /^claude-(?:sonnet|opus|haiku)-4(?:[.-](?:1|5))?(?:-|$)/.test(routedModel)
      || /^claude-3[.-]7-sonnet(?:-|$)/.test(routedModel);
    // Effort alone does not turn on Claude thinking. Both subscription OAuth
    // (Claude Code) and API-key routes need the native thinking option.
    // Forced tool choices and explicit temperatures must retain their execution
    // semantics rather than being silently rewritten to enable thinking.
    let thinking = existing.thinking;
    const compatible = request.toolChoice !== "required" && typeof request.toolChoice !== "object"
      && (request.temperature === undefined || request.temperature === 1);
    if (!auxiliary && compatible && thinking === undefined) {
      if (adaptive) {
        thinking = supportsAnthropicProgressUpdates(routedModel)
          ? { type: "adaptive", display: "updates" }
          : { type: "adaptive" };
      } else if (manual) {
        const maximum = request.maxTokens ?? 4_096;
        const desired = requested === "medium" ? 8_192 : requested && requested !== "low" ? 24_576 : 1_024;
        const budget = Math.min(desired, Math.floor(maximum / 2));
        if (budget >= 1_024) thinking = { type: "enabled", budget_tokens: budget };
      }
    }
    const addEffort = outputConfig.effort === undefined && effort && (requested || auxiliary);
    if (thinking === existing.thinking && !addEffort) return request;
    return {
      ...request,
      providerOptions: {
        ...existing,
        ...(thinking !== undefined ? { thinking } : {}),
        ...(addEffort ? { output_config: { ...outputConfig, effort } } : {}),
      },
    };
  }

  if (geminiRoute) {
    const generationConfig = record(existing.generationConfig);
    const supported = geminiThinkingConfig(routedModel, requested ?? "low");
    if (!supported) return request;
    const explicit = generationConfig.thinkingConfig;
    const thinkingConfig = {
      ...(explicit !== undefined ? record(explicit) : requested || auxiliary ? supported : {}),
      // Thought summaries power live reasoning status; leave explicit opt-outs intact.
      ...(!auxiliary && record(explicit).includeThoughts === undefined ? { includeThoughts: true } : {}),
    };
    if (auxiliary && explicit !== undefined) return request;
    return {
      ...request,
      providerOptions: {
        ...existing,
        generationConfig: { ...generationConfig, thinkingConfig },
      },
    };
  }

  if (parsed.provider === "exaone") {
    // K-EXAONE always reasons; reasoning_effort accepts low / high / max.
    // preserve_thinking keeps prior reasoning across agent tool turns, as the
    // EXAONE docs recommend for agentic and multi-turn use.
    const kwargs = record(existing.chat_template_kwargs);
    const effort = existing.reasoning_effort !== undefined ? undefined
      : requested === "low" ? "low"
      : requested === "medium" || requested === "high" ? "high"
      : requested === "xhigh" || requested === "max" ? "max"
      : auxiliary ? "low" : undefined;
    return {
      ...request,
      providerOptions: {
        ...existing,
        ...(effort ? { reasoning_effort: effort } : {}),
        chat_template_kwargs: { preserve_thinking: true, ...kwargs },
      },
    };
  }

  if (parsed.provider === "openrouter") {
    // Request returned reasoning even at the default effort. OpenRouter can
    // otherwise omit it, leaving the shared transcript with no middle phase.
    const reasoning = record(existing.reasoning);
    if (existing.reasoning !== undefined) {
      // Do not undo explicit opt-outs (enabled:false / exclude:true), token
      // budgets, or effort choices supplied by the caller.
      if (reasoning.enabled !== undefined || reasoning.effort !== undefined || reasoning.max_tokens !== undefined) return request;
      return { ...request, providerOptions: { ...existing, reasoning: { ...reasoning, enabled: true } } };
    }
    const [vendor, ...modelParts] = parsed.model.split("/");
    const routedModel = modelParts.join("/");
    const baseEffort = requested ?? "low";
    const effort = vendor === "openai" && routedModel
      ? normalizeOpenAIEffort(routedModel, baseEffort)
      : baseEffort;
    return {
      ...request,
      providerOptions: { ...existing, reasoning: requested || auxiliary ? { effort } : { enabled: true } },
    };
  }

  // Custom OpenAI-compatible providers can opt into the common reasoning field.
  // If they reject it, the adapter's selective unsupported-parameter retry removes
  // only `reasoning` while preserving native tools and the rest of the request.
  if ([
    "openai", "codex-cli", "opencode", "opencode-go", "openrouter", "exaone",
    "anthropic", "claude", "claude-api", "antigravity", "gemini", "gemini-web",
  ].includes(parsed.provider)) return request;

  if (requested && existing.reasoning === undefined
      && !["anthropic", "claude", "gemini", "gemini-web"].includes(parsed.provider)) {
    return {
      ...request,
      providerOptions: { ...existing, reasoning: { effort: requested } },
    };
  }

  return request;
}
