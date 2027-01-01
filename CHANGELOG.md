# Changelog

## [Unreleased]

- Extensions now run, and version 2 extensions can control the run: rewrite or refuse prompts, add instructions, change each model call, offer or replace tools, refuse or rewrite tool calls, keep a run going, write compaction summaries, and submit prompts. Each needs a declared permission, and project extensions need `yeet extension trust`. See `docs/EXTENSIONS.md`.
- `config.json` takes an `engine` object for the run loop's limits: `maxTurns`, `parallelTools`, and the continuation and retry counts.
- Web search falls back to bundled SearXNG engines, run once per search with no server or API key, when Exa fails or a search needs language, time or page filters. Release archives are about 55 MB larger for it.
- An Exa rate limit is now reported as one, and `EXA_API_KEY` is used when set.
- Add the `claude-code` backend: pick a `claude-code/` model to run a turn through the `claude` CLI, with Yeet's approval and question dialogs and the session resumed across turns.
- Add the `grok-cli` provider: sign in with a Grok subscription using `yeet auth login grok-cli` or the TUI's Authentication dialog, then use `grok-cli/` models. Yeet keeps its own sign-in, separate from Grok Build's.
- Add the `opencode-go` provider: sign in with an OpenCode account using `yeet auth login opencode-go` or the TUI's Authentication dialog, or use a Console API key, then pick an `opencode-go/` model.

## [0.3.0] - 2026-12-30

- Release binaries no longer include Yeet Remote (`yeet remote`) or its web UI. Build from source to keep using it; `YEET_WITHOUT_REMOTE=1` builds the same binary the release ships.

- macOS: commands in the sandbox work when Xcode is not at `/Applications/Xcode.app` (Xcode-beta, versioned installs).
- Windows: a running command shows its output as it arrives, and the stdio MCP bridge no longer holds back a server's replies.

- `yeet remote stop` and `status` no longer mistake another program for the server when its pid was reused, for example after a restart (macOS and Linux). `stop` now also waits until the process has ended.

- Commands that run without asking can no longer write to `.yeet`, where they could have loosened their own sandbox policy. Sandboxed `git` on macOS no longer fails with "You have not agreed to the Xcode license agreements".

- Bound Argon2 verification work (`YeetRemote`). `Argon2.verify` took its memory/pass/lane parameters and tag length straight from the stored PHC string with only lower bounds, so a tampered or foreign auth document could make one login attempt allocate gigabytes or burn unbounded CPU in `derive`. Parameters are now capped (m, t, p, tag length, salt length) before deriving — every hash this build writes (`m=19456,t=2,p=1`, 32-byte tag) is unaffected — and `derive`/`hashPrime` precondition on positive work/output for direct callers. Also replaced a force-cast of the persisted `passkey_user_id` in passkey registration with a safe optional cast.

- Harden numeric conversions against hostile input. `JSON.int` (YeetGateway) returned `Int(v)` unchecked, trapping on non-finite, out-of-range, or fractional doubles from model tool arguments and gateway messages; it now returns `nil` for those, and callers fall back to their defaults. The CBOR reader (YeetRemote/WebAuthn) trapped or looped on attacker-controlled counts: negative integers past `Int64.max`, byte/text lengths past input size, and array/map counts past remaining bytes are now rejected as truncated input, and oversized unsigned values read back as a `nil` integer instead of trapping. The Remote Files preview now reads at most 64 KiB instead of loading the whole file to show its first 200 lines.

## [0.2.6] - 2026-12-07

- Port the remaining Rust `yeet` CLI commands to the Swift harness: `doctor`, `update`, `run`, `agent`, `usage`, `sandbox`, `memory`, `search`, the remaining `skill` and `mcp` subcommands, and the `web` and `computer-use` install targets. The `mcpserver` command and `mcp` install target are dropped.

## [0.2.5] - 2026-12-07

- Fix spurious "The model returned an empty response (no text and no tool calls)" failures. Some OpenAI-compatible providers (and the non-stream `message` shape) return the assistant `content`/`reasoning` as an array of content parts rather than a plain string; the chat-completions parser read only the string form and dropped the whole reply, so a real answer was surfaced as an empty turn. GenericAI 0.1.2 now flattens both the string and array forms.

## [0.2.4] - 2026-12-07

- TUI: `/login` opens the Authentication dialog, `/status` matches the Rust output, and `/effort` is an alias for `/reasoning`.
- Surface empty model turns as run errors. A model that returns no text and no tool call across a whole run no longer reports a "completed" run that did nothing: the harness nudges once, then fails the run (`HarnessError.emptyResponse`).
- Tolerate goal verdicts wrapped in code fences or prose. The strict goal judge now reads the first balanced JSON object in the reply, so a model that cannot emit bare JSON is no longer stuck on "strict goal judge returned invalid JSON".
- `install.sh` downloads the prebuilt release for the host OS/arch by default (no Swift toolchain required) and verifies its checksum; `--build` keeps the from-source path and `--no-web` skips the Web UI.

## [0.2.2] - 2026-12-07

- Port the `yeet auth` CLI to Swift: `set-key`, `status`, and `logout`, plus `install`, matching the Rust behaviour.

## [0.2.1] - 2026-12-07

A large pass over the TUI, now built on a pure-Swift terminal.

- Pure-Swift VT backend (`YeetTerminal`) underpins the TUI — no external terminal dependency.
- Transcript: styled Markdown spans, syntax-highlighted code panels, coloured tool statuses with a live spinner and diff-coloured details, dimmed italic reasoning with foldable long summaries, an accent scrollbar with a rows-below count, and cached stored rows so streaming only re-lays the reply's tail.
- Composer: multiline text buffer, prompt history, paste chips, readline keys, and `@` file mentions with a fuzzy workspace file picker.
- Mouse: drag/word/line selection with copy (OSC 52 or a platform tool), Ctrl+C to copy, clicks to switch tabs and open tool rows, and a right-click context menu (copy message as Markdown, copy selection, paste, clear).
- Themes: `TUITheme` from settings with 8 built-ins (including high contrast) and theme files, automatic light/dark from OSC 11, `YEET_THEME_MODE`, and live re-theming.
- Ctrl+P command palette with fuzzy search over slash commands, sessions, models, and workspace files; `/help` and an F1 key reference; unknown slash commands are reported instead of sent; `/new` is wired up.
- Window title, desktop notifications, and toast notices. Session message counts are cached so the session list opens fast.
- Auth: a `codex-cli` provider signed in through the Codex CLI (native ChatGPT OAuth login), kept separate from the OpenAI API key.
- Windows: build YeetCore and `yeet` on Windows (Safer-free executable and git lookup, `LockFileEx` scheduler lease, portable types and sleep), with CI building and uploading the Windows binary.

## [0.2.0] - 2026-11-30

- Yeet is rewritten in Swift. One `yeet` binary runs the TUI, the CLI subcommands, `yeet gateway` for the native app, and `yeet remote`.
- Yeet Remote is optional at build time: `YEET_WITHOUT_REMOTE=1 swift build` leaves it (and swift-nio) out. Release archives include it, with the web UI built by bun in `share/yeet/webui`.
- GenericAI, the provider layer, is now fetched from GitHub instead of a local checkout.
- Release archives cover macOS (arm64, x64) and Linux (x64, arm64); Windows and i686 packages are paused for this release.

## [0.1.15] - 2026-11-23

- Add Infinite goal mode (`/goal infinite`, the Goal toggle's INFINITE option, and Autonomy → Infinite goal in the Remote WebUI). It is a strict Goal that never gives up: transient API errors retry indefinitely and judge-reported blockers keep the agent working instead of pausing. It still ends on judge success, a non-retryable error, or interrupt.

## [0.1.14] - 2026-11-17

- Redesign the Remote WebUI as a standalone app: a fixed window frame with a title bar, a workspace status footer on wide screens, a compact source-list sidebar, segmented controls, and pages without large headers. Only the transcript, lists and file/diff panes scroll.
- Fix the Files page in the Remote WebUI, where the directory list filled the page and left no room for the file preview.
- Declare each built-in tool once, so progress, completion, transcript and TUI labels and icons agree.
- Shorten the shell, file-read and capability prompts; the tool-search prompt lists the real tools that can still be attached.
- Send tool-call status, attention and diff counts from Rust so the TUI and Remote WebUI show the same thing.
- Remove the unused React web client.

## [0.1.13] - 2026-11-16

- Avoid Claude thinking-signature failures after tool or conversation changes, including when thinking is off.
- Keep the Remote WebUI responsive in long sessions: only the newest 120 transcript rows are mounted (older rows load on request), unchanged rows are not re-rendered while a reply streams, and the activity spinner no longer drives view updates.
- Simplify the Remote WebUI: a flatter workspace panel that lists only status you act on, a single-row composer, full-width tool-call details, one corner scale and sentence-case labels.
- Fix the Remote WebUI losing follow-output when a transcript is replaced.

## [0.1.12] - 2026-11-16

- Fix Claude thinking replay when thinking is disabled.
- Fix Codex discovery on Linux and bound provider model requests and streaming completion.
- Publish each platform's release package as soon as its GitHub Actions build finishes.

## [0.1.11] - 2026-11-12

- Include the prebuilt compatibility Remote WebUI in release binaries on macOS, Linux, and Windows; no frontend build is required for binary installs.
- Show headerless, chronological tool calls in the TUI and Remote WebUI, and remove duplicate latest-tool failure activity.
- Fix Gemini tool-result turns, model discovery, and streaming failures; honor provider retry policy instead of retrying exhausted quota.
- Recover from Anthropic thinking-binding mismatches after tool discovery.
- Fix the Remote spinner center and remove redundant explanatory UI copy.
- Add a host-side Terminal-Bench runner using a Rosetta Docker-in-Docker daemon and dataset overrides for 2.1 runs.

## [0.1.10] - 2026-11-12

- Add Linux i686 (32-bit x86) release archives, i386 Debian packages, and installer architecture detection; report the unsupported 32-bit sandbox and fail closed unless unrestricted execution is explicitly enabled.
- Isolate Remote connections and reconcile streams without frame queues; resolve composer uploads before accepting submissions.
- Preserve session-management input across rerenders, isolate drafts, and restore authentication recovery.
- Load directory instructions before the first mutation and check instructions for move destinations.
- Fix dropped uppercase F key events in Remote and a UTF-8 truncation panic in MCP trace lists.
- Apply frontend dependency security fixes and clarify active versus historical browser test contracts.

## [0.1.9] - 2026-11-11

- Add the EXAONE API provider to the runtime and report its rate limits as provider usage.
- Render semantic tool details in the Remote workbench, with a literal, readable fallback for structured tools that only offer raw inspection.
- Refine the remote workbench and conversation surfaces: work-history organization, transcript update isolation, shell and workspace panel improvements, brand and navigation icon polish, and spacing and motion.
- Fix remote composer and mobile layout issues, preserve the embedded terminal across UI updates, and follow Safari document and visual-viewport scrolling.
- Connect remote settings, tasks, debate, agents and session management, harden task saves, and apply server themes with verified feature persistence; coalesce runtime snapshots and avoid settings lock stalls.
- Accept terminal line feeds as composer newlines in the TUI and avoid a UTF-8 panic in text-edit line mapping.

## [0.1.8] - 2026-11-07

- Add headless provider OAuth login with `--no-browser`, automatic SSH detection, and callback forwarding instructions.
- Add scheduled agent tasks with persistent background execution and a terminal task manager, including one-time, interval, and quota-reset schedules.
- Harden task editing, scheduler failover, running-session reservations, and task-state preservation across resets.
- Add the Mistral Vibe API provider, browser sign-in, and plan usage reporting.
- Remove the unsupported native desktop host and local GUI bridge; retain the existing Remote protocol and web compatibility client.

## [0.1.7] - 2026-11-04

- Add private native memory storage, opt-in session episodes, scoped shared recall, and offline hybrid search with managed CPU embeddings.
- Add a local TUI memory manager through settings and memory commands.
- Add MCP CLI OAuth and bearer-token login.
- Improve shell and file-edit reliability, whitespace-tolerant replacements, and ancestor instruction handling.
- Preserve goal history and resume interrupted context rollover.
- Improve TUI response selection, clipboard shortcuts, and default text contrast.
- Remove duplicate Anthropic and Gemini Web provider registrations.

## [0.1.6] - 2026-10-30

- Harden opt-in Remote: enforce browser Origin checks, throttle bad access keys, bind to loopback by default, and refuse unauthenticated non-loopback binds.
- Harden the MCP HTTP server: reject cross-origin browser requests, cap OAuth client registrations, and throttle authorization-key attempts.
- Permission prompts now offer allow once or allow for session; session approvals are saved with the session.
- Disabled tools, Skills, and MCP servers now ask for permission instead of failing the model's request.
- Offer to install the Computer Use runtime when the model requests it and it is missing.
- Split web search installer and result normalization into separate modules.

## [0.1.5] - 2026-10-30

- Stabilize terminal redraw verification during asynchronous Git refresh.

## [0.1.4] - 2026-10-30

- Add lightweight native web search and improve search configuration.
- Improve Linux shell handling and headless permission prompts.
- Improve Windows terminal input and suppress background console windows.
- Update web dependencies.

## [0.1.3] - 2026-10-26

- Add richer tool detail views for file edits, shell commands, and file reads, with explicit lifecycle status.
- Add TUI session management with rename, workspace moves, safe deletion, and Vim-style navigation and search.
- Stream shell output to paged disk transcripts and hand foreground timeouts off to background jobs.
- Improve shell timeout handling, output diagnostics, and working-directory accounting.
- Fix cold provider bridge startup and gaps in multiline TUI message backgrounds.

## [0.1.2] - 2026-10-23

- Improve TUI and Remote workbench navigation, tool displays, reasoning visibility, and rendering responsiveness.
- Preserve conversation context and current-run progress across context rollover.
- Improve file editing reliability, shell working-directory persistence, and tool output handling.
- Add main-agent user questions and improve goal-mode controls and blocked-goal handling.
- Improve provider compatibility, session persistence recovery, and shared Remote/TUI runtime behavior.

## [0.1.1] - 2026-10-09

- Improve agent group orchestration, task lifecycle handling, and agent controls.
- Improve TUI and WebUI workspace, session, composer, and activity behavior.
- Improve provider authentication and OpenAI reasoning compatibility.
- Improve installer replacement lifecycle handling.

## [0.1.0] - 2026-09-15

- Native Rust CLI/TUI with TypeScript provider runtime.
- Remote WebUI, MCP server, Skyline, extensions, and computer-use integration.
- OpenAI, Codex CLI, Claude, Gemini, OpenRouter, OpenCode, and custom OpenAI-compatible providers.
- macOS, Linux, and Windows releases for ARM64 and x64.
- Self-update support with SHA-256 verification.
- Docker support and release provenance attestations.
