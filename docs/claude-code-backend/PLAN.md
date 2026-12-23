# Claude Code as a Yeet backend: plan

Goal: Yeet works as another terminal UI for Claude Code. It drives the
`claude` CLI headless with:

    claude -p --output-format stream-json --input-format stream-json --verbose

Samples used for this plan (captured with claude_code_version 2.1.346):

- `samples/say-hi.jsonl`: a plain text reply, without partial messages.
- `samples/tool-glob.jsonl`: four turns, three tool calls (one of them an
  error), captured with `--include-partial-messages`.

Prototype: `Sources/YeetCore/ClaudeCode.swift` holds
`ClaudeCodeEventMapper` and `ClaudeCodeRunner`. The test is
`Tests/YeetCoreTests/ClaudeCodeEventMapperTests.swift`.

Note: `docs/CODEBASE.md` still describes the old Rust layout. The live
code is the Swift package.

## 1. The seam

The seam is `Harness.run(...)`, which returns
`AsyncThrowingStream<Harness.Event, Error>`. It is not the GenericAI
`Provider`.

Everything above the harness consumes `Harness.Event`:
`SessionRunner.execute` (shared by the TUI, the gateway/Web client and the
CLI), persistence and rendering. If `Harness.run` returns
`ClaudeCodeRunner.run(...)` for models of the form `claude-code/<model>`,
then none of those layers changes, and Yeet gains no second code path.

Why not a `Provider`: `Harness.loop` runs every tool call a provider
returns. Claude Code has already run those tools, so a Provider adapter
would either run each tool twice or have to hide the tool calls. The safe
option, in one line: a Provider that returns text only. It is simple, but
it shows no tool activity at all.

The wiring (not done yet) is a single early branch at the top of
`Harness.run`:

```swift
if let ccModel = ClaudeCodeRunner.model(from: model) {   // "claude-code/sonnet" -> "sonnet"
    return ClaudeCodeRunner.run(prompt: lastUserText(input), model: ccModel,
                                resume: ccSessionID, permissionMode: ...,
                                workingDirectory: cwd)
}
```

The Yeet harness then stops being the agent loop. Claude Code owns tools,
compaction, hooks and MCP, and Yeet becomes the renderer and session list.

## 2. Event mapping

| stream-json line | Yeet `Harness.Event` | Notes |
|---|---|---|
| `system` / `init` | none (mapper stores `session_id`, `model`) | Also carries `tools`, `slash_commands`, `permissionMode`, `mcp_servers` |
| `system` / `hook_started`, `hook_response`, `status`, `thinking_tokens`, `post_turn_summary` | ignored | Could feed a status line later |
| `stream_event` `content_block_delta` `text_delta` | `.text(delta)` | Live streaming; sets the mapper's partial mode |
| `stream_event` `content_block_delta` `thinking_delta` | `.reasoning(delta)` | |
| `stream_event` `input_json_delta`, `message_start/stop`, `content_block_start/stop`, `message_delta` | ignored | The full tool input arrives on the `assistant` line |
| `assistant` block `text` (no partials) | `.text` | One block per line; blocks share `message.id` |
| `assistant` block `thinking` (no partials) | `.reasoning` | Often empty (signature only), so it is skipped |
| `assistant` block `tool_use` | collected | |
| close of the assistant message (next `user` line, a new `message.id`, or `result`) | `.turn(n, ChatResponse)` then `.toolCall(ToolCall)` per tool_use | The order matches `Harness.loop`, so SessionRunner flushes text and adds running tool entries |
| `user` `tool_result` | `.toolResult(ToolResult(callID, name, content, isError))` | `content` is a string or blocks; text is kept and other blocks become JSON. `is_error` becomes a failed entry |
| `result` `success` | `.finished(Harness.Result)` | `num_turns` → turns; `stop_reason` → finishReason; `usage` → `Usage` (input = input + cache read + cache write; cached = cache read; reasoning = `output_tokens_details.thinking_tokens`) |
| `result` error / `is_error` | thrown `ClaudeCodeError` | SessionRunner's existing error path |
| `rate_limit_event` | ignored | Candidate for a quota indicator |
| any line with non-null `parent_tool_use_id` | skipped | Subagent traffic; render it nested later |

`total_cost_usd`, `permission_denials` and `modelUsage` from `result` are
not mapped yet.

## 3. Session resume

- Claude Code keeps its own transcript and is keyed by `session_id` (in the
  `init` and `result` lines). Yeet must not replay its history into it.
- Store the CC `session_id` with the Yeet session (`StoredSession`, a new
  optional field such as `backendSessionID`). It is filled from
  `mapper.sessionID` when the run finishes.
- On the next prompt in that session: `claude -p ... --resume <id>`, and
  stdin gets only the new user message. `ClaudeCodeRunner.arguments`
  already accepts `resume:`.
- Yeet's own `messages` from `.finished` remain the display and search
  copy, not the source of truth.
- Forking (`--fork-session`) can back Yeet's "branch from here" later.
- If the CC session is missing (deleted, or another machine), the resume
  fails: start fresh and show a notice.

## 4. Permission prompts

The capture inherited `permissionMode: bypassPermissions` from the user's
settings. Yeet must set the mode explicitly. There are three options, in
the order I'd adopt them:

1. **Milestone:** `--permission-mode default|plan|acceptEdits` plus
   `--allowedTools`/`--disallowedTools` from Yeet's settings. Denied calls
   come back as `tool_result` errors and in `result.permission_denials`, and
   Yeet shows them as failed tool entries. No interactive prompt.
2. **Interactive:** keep stdin open and use the stream-json control
   protocol (`control_request` subtype `can_use_tool` → `control_response`
   allow/deny). Bridge it to `Harness.permissions` (`PermissionBroker`), so
   the existing `PermissionPromptDialog` (TUI) and the gateway's approval
   flow answer it unchanged. This needs a quick capture to confirm the
   exact shapes on this CLI version before building.
3. **Fallback:** `--permission-prompt-tool mcp__yeet__approve`, where Yeet
   serves a tiny MCP tool that blocks on the same broker. It needs more
   moving parts (an MCP server), so use it only if option 2 is unavailable.

## 5. Slash commands

Headless `-p` has no interactive UI. The `init` line lists the commands
that work headless (they are sent as the prompt text). In this capture they
include `compact`, `clear`, `context`, `usage` and `goal`, plus skills and
plugin commands.

Not available headless, so Yeet reimplements them or maps them to flags:

| Command | Yeet handling |
|---|---|
| `/model` | Yeet model picker; next run passes `--model` (resume keeps the session) |
| `/resume`, `/continue` picker | Yeet session list; `--resume <id>` |
| `/permissions` | Yeet settings; maps to `--permission-mode` and allow/deny lists |
| `/config`, `/status`, `/doctor`, `/color`, `/focus`, `/reload-plugins` (interactive-only, listed under `terminal_slash_commands`) | Not forwarded; show "not available in Claude Code backend" |
| `/cd`, `/workspace` (Yeet) | Change the child's working directory; a new CC session per directory |
| `/compact`, `/goal` (Yeet) | Forward to CC as `/compact` and `/goal` prompts instead of Yeet's implementation |
| `/clear` | Drop the stored CC session id and start fresh |

Rule: Yeet-local commands run locally. Anything listed in `init.slash_commands`
is forwarded as prompt text. Everything else shows a clear error.

## 6. Risks

- **User settings leak into the child.** The capture ran the user's
  SessionStart hook, which injected a reminder that made the model call
  ToolSearch and Foundation before answering. It cost turns and caused one
  tool error. Pin the sources with `--setting-sources project,local` (or
  `--settings <yeet file>`) and decide per user whether hooks or MCP should
  apply.
- **An unversioned schema.** Field order already differs (the `result`
  line does not start with `type`). Keep the mapper tolerant: decode by key,
  ignore unknown types, and re-capture samples on CLI upgrades. The one test
  decodes the saved samples, so it catches regressions.
- **Cost and quota** count against the user's Claude plan. Surface
  `total_cost_usd` and `rate_limit_event`.
- **Two agent loops.** Yeet features such as toolGate, hooks, compaction
  and `view_image` do not apply to CC sessions. Document that this backend
  is a different engine, not a model.
- **Model ids** are CC aliases (`sonnet`, `opus`, `haiku`) or full ids. They
  are not validated by Yeet's provider catalogue.
- **Platform.** The runner streams with `FileHandle.bytes` on Darwin only.
  Elsewhere it reads at exit, so there is no live streaming. Windows needs
  `claude.cmd` resolution through `HostCommand`.
- **Privacy.** `init` includes local paths, MCP server names and rate-limit
  details. The saved samples contain them; keep them out of public repos.
- **Process lifecycle.** Cancelling calls `terminate()`. An interrupted
  turn may leave CC's transcript mid-tool, and `--resume` will see that.

## 7. Smallest first milestone

1. In `Harness.run`, route `claude-code/<model>` to `ClaudeCodeRunner.run`
   with the last user message as the prompt, `--permission-mode default`,
   `--setting-sources project,local`, and no resume.
2. Choose `claude-code/sonnet` in the TUI model picker and send a prompt.
   Text streams, tool calls appear as running and then completed or failed,
   and the session saves like any other.
3. Done when: a manual run in the TUI shows a Glob tool call and answer,
   and the existing sample test still passes.

Next: store `session_id` and use `--resume`, then the `can_use_tool` bridge
to `PermissionBroker`, then subagent nesting.
