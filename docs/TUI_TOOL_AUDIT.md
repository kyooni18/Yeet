# TUI and tool audit

## Validated changes

- Clipboard shortcuts are Ctrl+Shift+C/V or Cmd+C/V when forwarded by the
  terminal. Plain Ctrl+V is not bound. Paste uses the same system-clipboard
  request path as the context menu; bracketed paste remains supported. Regression
  coverage checks lowercase/uppercase key events and preserves plain Ctrl keys.
- Default light (Adwaita) accent, warning, success, and user foregrounds are
  darker. One contrast regression test requires 4.5:1 for normal semantic text
  roles on the default content surfaces, and user text on its tinted surface.
  Dark themes, custom themes, and frontend layouts are unchanged.
- Nested instruction discovery previously loaded only the deepest instruction
  directory. It now includes all applicable ancestor directories below the root,
  parent-first, retaining duplicate suppression. The existing test checks this
  hierarchy, root exclusion, and lexical workspace escape rejection.

## Verification

`cargo test --lib`: 491 passed after these changes (490 passed before changes).
This exercises real tool registry reads/edits, externalized read continuation,
concurrent edit sessions, shell cwd persistence, long-command handoff, partial
output, retained job output, PTY input/resize/interruption, and MCP contracts.
It also covers transcript selection/context menus, original Markdown copy,
Unicode composer editing, root/global instruction loading, and nested overlays.

`cargo test --bin yeet` also builds successfully (no binary-local tests).
`cargo test --test source_layout`: five passed, one failed because
`Harness/tools/shell_jobs.rs` is 1,241 lines against a 1,200-line target. This
failure predates the audit: that file is unchanged from starting commit
`a08073a`. It needs responsibility extraction, not an increased limit.

These results are not a claim of production reliability across all platforms:
no visual evaluation in the user's terminal, live provider evaluation, or
Windows/Linux desktop clipboard round trip was performed. Tool availability
search did not expose Foundation Memory in this session, so durable findings
are preserved here and in Git instead.

## Remaining issues, in priority order

1. **Nested instructions arrive after the tool round.** Root/global instructions
   are injected during turn setup, but deeper instructions are discovered by
   `finish_tool_round`. An agent that edits an unfamiliar subtree before reading
   it can mutate it before receiving its rules. Agents should read relevant
   instruction files before editing; the runtime should eventually preflight
   scoped instructions before mutation. Shell commands and workspace searches
   do not currently trigger nested discovery. Instruction files are model
   guidance, not enforced filesystem permissions.
2. **Selection is viewport-relative.** Dragging clamps to the visible transcript;
   it does not provide document-style selection across offscreen history.
   Use right-click Copy message for a complete original response. More complete
   keyboard/composer selection and drag autoscroll need dedicated UX work.
3. **Clipboard capability is terminal-dependent.** macOS copy tries pbcopy and
   falls back to OSC52; other platforms currently copy through OSC52. Terminals
   can reject OSC52 without acknowledging failure. Paste uses pbpaste,
   PowerShell, wl-paste, or xclip. Missing helpers and remote-local clipboard
   differences remain. Clipboard subprocess I/O is synchronous on the UI loop.
   Terminal-native paste remains the most portable fallback.
4. **Non-default light/custom palettes are not contrast-guaranteed.** The new
   regression protects the default Adwaita roles, not every theme, syntax color,
   border decoration, or foreground/background combination. A terminal visual
   pass is still warranted.

Related tool lifecycle contracts and their deliberate limits are documented in
`HARNESS_TOOL_CONTRACTS.md`; restart reattachment is not guaranteed.

## Next TUI goal (2026-12-27) — review a change end to end

The offline Korean scenario on `8fc1edb6` exercised a long conversation, a real
working-tree diff, approval and denial, Settings, Sessions, and failed tools at
60×20, 100×40, and 160×45. Relay captures are in `evidence-u14/`.

- **Read the whole patch.** The added line in `src/price.py` ends with
  `and item.quantity > 0)`. No tested width showed that condition. At 160
  columns the row still ended at `and item`. The patch reader returns the
  complete line (porting spec Ch01 §12.2), but `DiffScreen.drawPatch` clips
  each segment and the screen has vertical navigation only.
- **Identify the file and the size of the change.** At 100 columns the
  16-column file rail displayed both Korean fixture names as `정산_합` and
  dropped the digit from the removed-line total in `6 files  +30  -`.
  At 60 columns the rail had neither visible nested file labels nor line totals.
  `GitSnapshot` already supplies full paths and counts, as in the same spec.
- **Follow a file out of its patch.** At 160 columns the inspector displayed
  `Enter open`, but Enter and `o` left the patch on screen. At 100 columns the
  hint itself was clipped. The Rust handler in `Platforms/tui/app/diff.rs`
  located the selected file in Files for either key. Swift has a Files tab,
  but the diff dispatcher forwards both keys to a handler with no open action.
- **Keep navigation responsive while reading Git.** On the same Mac, three
  headless 100×40 runs with two changed source files took 3.30, 4.43, and
  6.70 seconds from Enter on `/diff a.py` to the first visible patch. Right
  to the second patch took 0.83, 1.00, and 1.69 seconds. Settings opened in
  0.31, 0.74, and 0.94 seconds in those runs. The suite was running on the
  same machine, so repeat in a quiet run before setting a latency target.
  Swift reads the snapshot and patch synchronously in the key handler.
  Ch01 §12.2 describes the Rust workbench's asynchronous Git refresh.

Settings still cuts the context-window description and Sessions cuts its
shortcut row at 60 columns. The approval command and the exit-1 outcome were
readable. Diff review takes priority because the missing condition changes
what the owner can conclude about the patch. Restore access to the patch
content first, followed by the file rail, the handoff to Files, and responsive
navigation.
