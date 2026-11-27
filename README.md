# YeetCore
One class, `Harness`: provider routing + settings + the agent tool loop, on top of GenericAI. Meant as the execution engine under richer harnesses.

```swift
let h = Harness(settingsDirectory: URL(fileURLWithPath: NSHomeDirectory() + "/.yeet"),  // config.json + credentials.json (Yeet format)
                apiKeys: ["gemini": "..."])                                              // optional, wins over files/env
h.tools = [Tool("get_weather", "…", parameters: .object(["city": .string()])) { (a: JSON) in "sunny" }]
h.toolGate = { call in .allow }          // permission hook
h.prepare  = { messages in messages }    // compaction / request-only guidance hook
for try await e in h.run("Weather in Paris?", model: "claude-api/claude-haiku-5-5") { … }  // .text .reasoning .toolCall .toolResult .turn .finished
```
Models are `provider/model`: `anthropic|claude-api`, `gemini`, `openai`, `openrouter`, custom ids from `config.json` `providers`, or `register(provider, as:)`. Env keys (`ANTHROPIC_API_KEY`, …) are the last fallback. Cancel by cancelling the consuming task.

## Engine features
- **Usage**: `h.usage`, `h.usageByModel`, `h.estimatedCostUSD` (set `settings.pricing["provider/model"] = Pricing(input:output:cacheRead:cacheWrite:)`), `resetUsage()`. Includes compaction calls.
- **Reasoning**: `settings.reasoning` or `run(..., reasoning: "low|medium|high|xhigh|max")`; `ReasoningPolicy` maps it per provider/model (adaptive effort, manual budgets, Gemini level/budget; xhigh/max only where supported).
- **Prompt cache**: `settings.promptCache` (default on): Anthropic auto cache marker; OpenAI `prompt_cache_key` when `run(..., cacheKey:)` is given (Yeet-compatible `yeet-v2-…`).
- **Compaction**: `settings.compactAtTokens` (+ `keepRecentTokens`, `compactModel`); automatic before a model call, or call `h.compact(messages)`. Emits `.compacted`. Simplified plain-text summary (not Yeet's JSON checkpoint).
All of these are also readable from `config.json` (`promptCache`, `compactAtTokens`, `keepRecentTokens`, `compactModel`, `pricing`).

## Built-in tools
`h.useBuiltinTools(Workspace(path: "/project"))` adds `read_file`, `list_dir`, `grep`, `shell`, and (unless `allowWrites = false`) `write_file`, `edit_file`.
- Paths are confined to the workspace root (symlinks resolved via `realpath`); writes under `.git`/`.yeet` are refused.
- `shell` runs `/bin/zsh -c` in the root under macOS Seatbelt by default (`sandboxShell`): writes only inside the workspace and tmp, `.git`/`.yeet` read-only, no network. Timeout (default 120 s, max 600), output capped at 64 KiB, cancelled with the consuming task. Combine with `toolGate` for approval policy.
- Not included (Yeet has them): shell command-policy classifier, semantic/tree-sitter edits, apply_file_edits batching, web search, MCP, sub-agents.
