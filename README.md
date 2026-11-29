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
`h.useBuiltinTools(Workspace(path: "/project"))` adds `read_file`, `list_files`, `search_workspace`, `run_shell`, `shell_job` and (unless `allowWrites = false`) `apply_file_edits`.
- `read_file`: Yeet's anchored output (`57qk|code`, two-letter marks from SHA-256), 160/480-line windows, `snapshot` handle `r_<sha256>`, `requests[]` batches. `search_workspace`: literal/regex line search (NSRegularExpression syntax, not Rust `regex`), skips generated dirs/binaries/>2 MiB, no `.gitignore` parsing. `list_files`: depth/entry limits.
- `apply_file_edits`: `patch` documents and `changes` (`replaceText` exact/relaxed incl. whitespace/indentation tiers, patch hunks, `replace`/`delete`/`insert` by line number or anchor, `fileOp` create/delete/move). All changes are validated in memory first; nothing is written unless every change succeeds; optional `snapshot` rejects stale files. Not ported: tree-sitter semantic edits, the edit daemon's read-coverage bookkeeping and cross-session edit lock (so no "read first" requirement).
- Paths are confined to the workspace root (symlinks resolved via `realpath`); writes under `.git`/`.yeet` are refused.
- `run_shell` (Yeet's verbatim description/schema, minus PTY/PowerShell/cmd) runs `command` or `executable`+`args` under Yeet's Seatbelt profile (`(deny default)` + `system.sb`, read-only trusted tool roots, scratch `HOME`/`TMPDIR`, workspace write except any `.git`/`.yeet` component, no network) with Yeet's sandbox environment; `shell` = auto|bash|zsh|sh, `loadConfig`, `login`. The working directory persists between calls (`shellCwd`), a leading `cd x &&` is rewritten (`cdNote`). `yieldSeconds` (default 120) hands a slow command off to a background job; `background:true` starts one immediately; `timeoutSeconds` is a hard deadline.
- `shell_job` (`list|check|wait|stop|forget|output`; `wait` supports `reportEverySeconds`). **Automatic job/PID management** (`ShellJobs`): every job runs in its own process group (so stop/timeout/shutdown signal descendants too: SIGTERM, SIGKILL after 3 s), children are reaped, ≤32 running jobs, ≤64 finished jobs kept for ≤1 h (oldest pruned), output retained per job (16 MiB) and paged by offset, `runningPIDs` lists live PIDs, and all running groups are killed on `Harness` dealloc / `shutdownShellJobs()`. Cancelling the task awaiting a foreground command stops its job. PTY actions (`input/resize/interrupt`) are not supported.
- **Command policy**: `ShellPolicy.restrictedOperation(cmd)` (ported classifier: write executables, mutating git/npm/cargo…, `sed -i`, `find -delete/-exec`, wrappers, `bash -c`, `eval`, PowerShell/cmd) gates `shell`; flagged commands are refused unless `Workspace.approveRestricted` returns true (`enforceShellPolicy = false` disables). `ShellPolicy.isReadOnlyInspection(cmd)` is also public. Fail-closed additions (from a security review): dynamic/glob/`$'…'` executables, shells reading stdin or script files (`curl … | sh`), `env -S`, `exec -a`, inline interpreters, `git -c`, `awk system()`. `Workspace.shellPolicyMode = .allowlist` requires approval for anything not recognised as read-only inspection. The parser is a hand-written tokenizer, not tree-sitter-bash; unparseable input is classified conservatively.
- Not included (Yeet has them): shell jobs/yield/PTY (`run_shell` is simplified: no PTY), semantic/tree-sitter edits, apply_file_edits batching, MCP, sub-agents.

## Web tools
`h.useWebTools(backend)` adds `web_search` and `web_read`, backed by the same services as Yeet: `ExaSearch()` (Exa's public MCP endpoint, no key), `SearXNGSearch(baseURL:)` (your instance with JSON format enabled), or `ChainedSearch([ExaSearch(), SearXNGSearch(baseURL: …)])` for Yeet's auto order. Searches run in-process, not through `run_shell`, because the sandbox has no network.
- `web_search`: one call takes up to 4 `queries` with 1–8 results each. `timeRange`, `language` and `page` are SearXNG-only; Exa refuses them, so a chain sends those calls to SearXNG.
- `web_read`: fetches only URLs that a `web_search` in this session returned. Allows http(s) only, refuses credentials, localhost and hosts that resolve to private or reserved addresses, re-checks redirects, and accepts text content types only. Returns 2,000–4,000 characters per call (`offset` continues) wrapped as untrusted data.
- Limits: every address a host resolves to must be public (as in Yeet), checked for each redirect too. The fetch resolves the host again when it connects, so a DNS-rebinding race is not closed. Search queries are sent to the backend.

## Code symbols (multi-language)

`outline` and `find_symbol` use a language-table lexer (comments/strings masked, declarations matched per language, nesting by braces or indentation) rather than tree-sitter, so they cover Rust, Swift, TS/JS, Python, Go, Java/Kotlin/C#/Scala, C/C++/ObjC, Ruby and PHP. Heuristic: unusual formatting can miss a declaration. Add a language by adding an entry to `Symbols.langs`.

### Terminal workbench (`yeet-tui`)

- Type `/` for command suggestions. Use ↑/↓ to browse, Tab to complete, or Enter to run.
- Use `/model` to search cached and available provider models, or `/model provider/model` to set one directly. This updates the default and the open conversation's model for its next turn.
- Use the mouse wheel or Page Up/Page Down to read history, even while composing. The transcript stays put as new output arrives; Ctrl+End resumes following it.
- Tool calls appear as they run and are kept in the session transcript. In transcript focus, use ↑/↓ to select a tool row and Enter to inspect its details.
- Ctrl+D detaches the TUI while a reply runs: the shell returns, and the reply keeps running in the background and is saved to its session when it finishes. Permission and question prompts from a detached run are refused, since nothing can answer them. Ctrl+D with nothing running quits.
- Ctrl+C asks before it stops a running reply. Confirming stops the reply, keeps what it has streamed, and quits the TUI; declining keeps the reply running. With nothing running, Ctrl+C quits. `q` asks the same way while a reply runs.
- A session with a run in progress is marked: a ● on its tab, a Running line in the status row, and "running" in the Sessions picker and the sidebar. This includes a run detached from another TUI. A session with a run in progress refuses new turns until that run finishes.

- `/capabilities` toggles optional built-in capabilities (Memory, Computer Use, Document Read, Data Analysis) for the project. A disabled capability's tools are no longer offered to the model from the next turn.
- The model finds and activates skills (project `.yeet/skills`, the user's skills folder, and `YEET_BUNDLED_SKILLS_DIR`/`YEET_CODEX_SKILLS`) with `find_capabilities` and `activate_capability`, then reads their supporting files with `skill_read_file`. A skill listed as `skill:<name>` in the project's disabled capabilities, or marked explicit-only, is not offered.
- Start a prompt with `$<skill-name>` to invoke a skill yourself: its instructions join that turn's system prompt, including skills marked explicit-only. An activated skill with a `scripts/` folder can run those helpers through `skill_run_script`, which goes through `run_shell`'s sandbox and approval rules.
- Skills appear in `/capabilities` below the built-ins. Enter switches a skill between lazy (found on demand) and attached; an attached skill's instructions are sent with every turn. Attachments save to the project's `capabilities.attached`.
- When a conversation reaches the context rollover threshold (or `compactAtTokens`), the next turn first summarizes the earlier conversation and saves the summary as a checkpoint in the session, shown as a "Compacted earlier conversation" line. Later turns replay from the latest checkpoint: the summary, then the recent turns it kept. `/compact` does the same on demand when no reply is running. This differs from Rust, which archives whole context windows instead of summarizing.
- `/goal on` turns on Goal mode for the shown session (or the next new one). Each finished reply becomes a checkpoint: a strict judge reads the run's tool results, and until it accepts, the reply continues with its feedback ("Goal checkpoint N: …"). Two blocked verdicts in a row pause the goal for your input; acceptance turns Goal mode off. `◎ Goal` leads the status row while it is on, and `/goal off`, Ctrl+C or stopping the run ends it. `/goal infinite` never pauses for blockers and keeps working around them. A bare `/goal` opens a dialog to pick Off, On or Infinite. While a reply runs, `/goal off` still stops it after the current step, but switching between On and Infinite waits until the reply ends.
- `/image PATH` queues an image (a relative path is read from the workspace) to send with your next prompt; `/image` shows how many are queued and `/image clear` drops them. Images go with that one prompt only and are not resent on later turns.
- `/cd PATH` sets the open session's working directory: relative tool paths and new shell commands start there. A directory outside the workspace becomes a context root, which the tools and the shell sandbox may read and write without asking, as they do the workspace. `/workspace` shows the session's environment; `/workspace add|remove PATH` changes its context roots and `/workspace reset` clears both. These are saved with the session and refused while its reply runs.
