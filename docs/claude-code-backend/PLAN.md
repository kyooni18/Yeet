# Claude Code as a Yeet backend

A `claude-code/<model>` model (`fable`, `opus`, `sonnet`, `haiku`, or a full id) hands the run to the `claude` CLI.
Claude Code keeps its own agent loop, tools, compaction, MCP servers, hooks and `CLAUDE.md`; Yeet is the interface and
session list.

## The seam

`Harness.run` returns early into `ClaudeCodeRun` (`Sources/YeetCore/ClaudeCodeBackend.swift`). It is not a GenericAI
`Provider`: `Harness.loop` runs every tool call a provider returns, and Claude Code has already run them. A text-only
`ClaudeCodeProvider` (no tools, no saved session) serves the harness's side calls, such as the Goal judge.

## Behaviour

- **Events.** `ClaudeCodeEventMapper` maps stream-json lines to `Harness.Event`. A reply closes at `message_stop`, or when
  a permission request for one of its calls arrives. Subagent traffic is skipped.
- **Approvals.** `--permission-mode default --permission-prompt-tool stdio`. Each `can_use_tool` request goes to Yeet's
  `PermissionBroker`. An `unlimited` or auto-approving sandbox policy allows without asking, as for Yeet's own tools.
  `allowedCommands` become `--allowedTools`. A session grant for a simple command covers its first two words; a chained or
  redirected command is covered only as written. Claude Code's own allow rules apply before any request is made.
- **Questions.** `AskUserQuestion` is answered by Yeet's question dialog, and disabled when nothing can answer.
- **Sessions.** `claude-code.json` in the session folder holds the Claude Code session id. The next turn passes `--resume`
  and sends only the new prompts. When the history changed (another model replied, a rewind) or the session is gone, a new
  one starts with the earlier turns as a transcript.
- **Settings.** User, project and local settings load as they do for `claude`. `YEET_CLAUDE_SETTING_SOURCES=project,local`
  leaves out personal hooks and plugins.
- **Effort** is passed as `--effort`. Context roots are passed as `--add-dir`.

## Not covered

- Yeet's own tools, skills (`$name`), memory, MCP servers and `hooks.json` do not apply to these runs.
- Commands run by Claude Code are not inside Yeet's Seatbelt sandbox. Approval is the only Yeet control.
- Slash commands of Claude Code are not forwarded; `/compact` answers that Claude Code compacts its own context.
- Subagent activity is not shown; only the `Agent` call and its result.
- Windows is untested.

`samples/` holds stream-json captures (claude 2.1.346) that the mapper test decodes. Re-capture on CLI upgrades.
