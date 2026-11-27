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
- `shell` runs `/bin/bash --noprofile --norc -c` in the root under Yeet's Seatbelt profile (`(deny default)` + `system.sb`, read-only trusted tool roots, writable scratch dir as `HOME`/`TMPDIR`, workspace read, workspace write except any `.git`/`.yeet` path component, no network) with Yeet's sandbox environment. Timeout (default 120 s, max 600), head+tail output cap 64 KiB, cancelled with the consuming task.
- **Command policy**: `ShellPolicy.restrictedOperation(cmd)` (ported classifier: write executables, mutating git/npm/cargo…, `sed -i`, `find -delete/-exec`, wrappers, `bash -c`, `eval`, PowerShell/cmd) gates `shell`; flagged commands are refused unless `Workspace.approveRestricted` returns true (`enforceShellPolicy = false` disables). `ShellPolicy.isReadOnlyInspection(cmd)` is also public. The parser is a hand-written tokenizer, not tree-sitter-bash; unparseable input is classified conservatively.
- Not included (Yeet has them): shell jobs/yield/PTY (`run_shell` is simplified: one foreground command, merged stdout/stderr, own tool descriptions), semantic/tree-sitter edits, apply_file_edits batching, web search, MCP, sub-agents.
