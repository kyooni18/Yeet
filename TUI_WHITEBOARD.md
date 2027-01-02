# TUI tool-call presentation

Tool usage reads top-to-bottom in backend order. When no mid-work model
narration precedes calls, there is no aggregate header, action count or group
disclosure: every call remains visible, its own disclosure opens details
without hiding neighboring calls, and sibling icons align at the same column.
When a provider emits mid-work narration or progress updates before tool calls,
that narration text serves as the collapsed dropdown row with its own toggle,
expanding to reveal the tool call list inside (and auto-expanding when a tool
requires approval). The header shows its first line as readable inline Markdown
with block and emphasis markers stripped, wrapped in full and never cut with an
ellipsis (the status and chevron follow its last words), its other lines follow
muted and readable, and a settled collapsed row names its call count. A narration group
starts collapsed once its calls settle and stays open while one of its calls
runs or waits for approval or an answer. Detail bodies use a quiet inset rail and vertical breathing
room; routine rows stay compact. Navigation and pointer hit rows follow visible
disclosures, including narration toggles and raw inspection toggles. Preserve
lifecycle/exception labels and bounded live previews. Do not echo the latest
tool in the mutable run-activity row beneath the user's message, including
failed tools. The real chronological call owns its status and error. Keep
standalone progress before calls arrive and suppression notices for calls whose
own records are hidden.

# TUI scheduled tasks

`/tasks` opens the terminal Tasks manager without sending a chat message.
Tasks list their schedule, enabled/running state, next due time, last result
and session ID. n creates, e edits, p pauses/resumes, d requests typed deletion,
r refreshes; arrows/j/k select and Esc closes. The editor uses Tab to cycle
literal fields, Ctrl+S to save, and Ctrl+B on Folder to browse directories
(Enter descends, Backspace goes up, Ctrl+S chooses the current directory).
Schedules are timestamps with explicit timezone, intervals in seconds, or
the next provider-reported 5h quota reset (one-shot, not a guessed timer).
Folder, prompt and model are captured per task.

Rust Harness owns validation, durable storage, claims, execution and a typed
command/state API. Only the TUI has a new UI. The background daemon keeps a
single scheduler owner alive while enabled jobs exist; no OS wake/startup
integration is installed. Overdue jobs run once on restart, intervals skip
missed ticks, and interrupted claimed runs are not automatically replayed.
Each run creates an independent saved session with existing sandbox policy;
unattended permission/question prompts fail rather than silently approving.
Up to four jobs execute concurrently, never overlapping the same task. Mutations
have correlated backend acknowledgements so stale refreshes cannot discard an
edit. The header reports scheduler availability. See docs/SCHEDULED_TASKS.md.

# TUI pointer and trail

Direction: modern, plain and clean, with one thing that is Yeet's own. Keep the
existing layout and keys; do not turn the TUI into a niche or themed interface.

Anything a click does lights up under the pointer (`?1003` motion, repainted only
when the target changes): tabs, `+ New session` and sidebar sessions, tool and
reasoning rows, the composer's `→` (`■` stops a run this TUI owns while the draft
is empty), the model label and, when scrolled back, the status row (jumps to the
latest). Command palette and Sessions entries open on click.
`SessionScreen.pointerTarget` is the one hit map for both hover and click.

The trail is the transcript's scrollbar drawn as a map of the conversation: a `●`
marks each prompt. Hovering a mark shows that prompt's first line, clicking it
goes there, and dragging the trail scrubs. It appears only when the transcript
overflows.

Dialogs are mouse-ready too. While one is open, the row under the pointer lights
with a quiet raised surface, distinct from the keyboard selection; clicking a
list row selects it (`Settings`, `Model`, `Memories`, `Permissions`,
`Capabilities`, `Reasoning`, `Goal`, `Authentication`, the session manager and
`Sessions` all share the same hit geometry with hover), and menu-like entries
(`Commands`, `Sessions`, `Model`, `Permissions`, `Capabilities`, `Reasoning`,
`Goal`, `Settings`) then activate through the key path so a click and Enter
cannot differ. The question prompt's options and the permission prompt's answer
hint on the frame take clicks as their keys do. A click outside the topmost
dialog is swallowed, never reaching a dialog behind it or the tab underneath.
Clicking the conversation itself moves keys to the transcript, as Esc does.

The wheel moves every list dialog like ↑/↓ and scrolls the Files and Diff panes
like the arrow keys, in addition to the transcript.

# TUI response selection and context menu

Dragging from the transcript selects conversation text across the scrollback.
Holding the pointer at either edge scrolls in that direction, and the wheel
moves the view during a drag while keeping the starting cell anchored. The
sidebar, scrollbar and composer stay outside the selection. Releasing the
mouse or pressing Ctrl+C copies the selected text and stops the drag.
Right-clicking inside a selection keeps it, while right-clicking elsewhere
clears it. The menu
puts exact-message copying first: assistant responses copy their original
Markdown rather than rendered/wrapped terminal text. Selection copying, paste,
and clear have explicit enabled states, and pointer movement highlights the
active menu item. Message edit/regenerate controls remain available below the
clipboard actions.

Resizing clears the mouse highlight, cancels any drag in progress and
closes the pointer menu. A live update that changes the laid-out transcript
also clears a transcript selection. A cancelled drag's release does not click
through to the new layout. Ctrl+C then follows its usual interrupt behavior.

From transcript focus, press `y` to pick a whole message. Yeet marks the
latest visible message when following the transcript and the first visible
message when scrolled back. Up/Down or j/k move between messages and scroll them
into view. Enter copies the original source, and Esc leaves message picking.
The highlight spans the message's visible rows and leaves their selectable
text intact.

Ctrl+Shift+C/V and Cmd+C/V handle copy/paste when forwarded by the terminal.
Paste uses the same path as the context menu; terminal bracketed paste remains
supported. Plain Ctrl+V is not bound. Ctrl+C copies an active
transcript selection. Otherwise it stops a run owned by this TUI in place,
including a run waiting for approval, preserving the current draft and focus.
The partial reply and the latest preview lines from a cancelled command are
kept in the transcript. With no run and no selection, Ctrl+C closes an open
dialog or menu, else clears the composer draft (saved to prompt history, so
Up brings it back), else shows "Press Ctrl+C again to quit" and quits on a
second press while that notice is up. A press within one second of a stop
request is ignored, so mashing the key on a run does not quit. Ctrl and Alt
shortcuts also work with the Korean two-set input source, which kitty-protocol
terminals report as jamo. Single-letter commands work from the same 두벌식 keys
wherever no text field is under the key (prompts, transcript focus, diff, list
dialogs), through `KeyboardLayout.command`; composers, searches, edits and form
fields keep the Hangul typed. `yeet agent` cancels its run on Ctrl+C, stops its
shell jobs and exits 130.
Ctrl+D detaches an active run or exits when idle. During a run, the
transcript's q key opens a compact, opaque quit confirmation. It names both
outcomes: y/Enter stops the run, saves partial output and exits. n/Esc returns
to the same view while the run continues.
The default light palette uses dark semantic text colors (including success,
warning, and user labels), not bright icon colors on near-white surfaces.

Tool calls use the existing compact transcript rows, not raw JSON as their
primary presentation. Each call shows its authoritative lifecycle status:
Preparing, running, Awaiting approval, Not approved (not run), Completed, Failed,
Timed out, Cancelled, or Interrupted. Suppressed calls remain hidden. Status
takes priority when terminal width is limited; normal states must not use error styling.

Existing disclosures retain full arguments and output, with named detail
sections (Input, Output/Result, Error, etc.) and duration when available.
Grouped calls retain individual statuses in their expanded child rows.
The turn summary counts unapproved and cancelled calls separately. Failed and
timed-out calls count as errors.
No new screens or native frontend layouts are introduced.

An opened row shows what happened, and the JSON stays behind "Raw input and
output": an edit draws a numbered diff per file, a search `path:line  text`, a
command its output and then `exit N · duration` (`$ command` only when the row
title cut it). The diff comes from a screen-only record the edit tool reports
(`EditRecord`, saved as the call's `rawResult`), so the model never pays for it.

Shell output shown in the existing tool disclosure interprets carriage returns
as a move to the beginning of the row rather than deleting the remaining text.
This static preview is not a terminal emulator or an interactive shell UI; ANSI
control sequences are still stripped for safety, and overwrites use character
positions rather than terminal cells (so wide/combining glyphs can differ).

A shell call that has run for more than a second (`run_shell`, or a `shell_job`
wait) shows its elapsed time beside `running` and up to four of its latest
non-blank output lines under its row, one row each. The block grows as lines
arrive rather than reserving blank rows, rows above it never move, and it goes
when the call ends. It is screen-only: not stored in the session, not sent to
the model, and not shown by the web client. It is laid out on top of the cached
transcript rows so that new output does not rebuild them.

A shell call that finished with a failure (a non-zero exit or a signal) or timed
out keeps the last two non-blank lines it printed under its collapsed row, in the
same muted style, so the reason is on screen without opening the row. A call that
printed nothing shows the first line of its error instead, which names the cause.
Convention answers (`No matches`, `Differs`, `False`) and successes show no lines.
Opening the row shows the same text in its body, so the lines are not drawn twice.

A file edit (`apply_file_edits`) that failed keeps the first two non-blank lines of
its error under its collapsed row, in the same muted style, because the error is
the only account of why the edit did not happen (a missing file, a patch that does
not match). A successful edit shows no lines. The expanded details are unchanged.

A collapsed command too long for its row is not cut: the row reads `Command` with
its status, and the whole command is wrapped under it, because the end of a command
can be the part that deletes something. It takes at most eight rows; a longer one
keeps its start and end around a count of the lines left out. Running output
follows the command. Short commands, other tools and opened rows stay as before.

# TUI attachments

When a terminal delivers a file drop as a bracketed paste, a complete list of
existing absolute paths is queued in the focused chat composer. Pasting such
paths behaves identically because terminals do not distinguish paste from drop.
The existing composer shows attachment names above the prompt, or a count when
only one row is available; Ctrl+X removes the last one. PNG/JPEG/WebP/GIF are
sent as image inputs; other files are referenced by their local paths for the
agent's filesystem tools. Queue up to
eight files, with a combined 20 MiB limit. Ordinary text paste is unchanged.
Slash commands leave the queue intact; a submitted message consumes it, and
changing composer workspace/session discards it.

# TUI session management

Sessions opens with `s` from unfocused chat or the `/sessions` command (no
function keys). In normal mode hjkl are Left/Down/Up/Right aliases.
The picker shortens long unselected titles in the middle so their suffixes
remain visible. The highlighted title wraps above its workspace line and
keeps its current and running marks on the first row. When the title alone
needs more than the list's height, the heading shows its page and Left/Right
move through it without changing the selection. The picker uses g/G to jump,
Ctrl+U/D to page, Enter to open, n to create, and q/Esc to close. `/` enters search;
Left/Right move by grapheme and Home/End go to the ends of the query. Typing,
paste and Backspace edit at the caret, and Ctrl+U clears the whole query.
Long queries scroll within the search row to keep the caret and match count
visible. Up/Down select among matching sessions while editing, including
matches below or above the visible list. Navigation letters still type into
the query. The picker shows `+ New session` in normal mode. Enter/Esc returns
to normal mode with the selected match still highlighted, then Enter opens it.
`e` opens management for the selected stable session ID. The nested panel
offers rename (r), move workspace (m), and delete (d); j/k selects, Enter
continues, and q/Esc returns without changing data. Editing fields keep
literal text input, so navigation letters never steal names or paths.
Rename and workspace path fields support paste and Ctrl+U; Tab cycles known
workspace paths. Deletion requires typing `delete`, and creates a recovery
archive using the existing export facility before removing the session.
Loaded sessions cannot be moved or deleted; running sessions cannot be renamed.
Rust Harness commands and SessionStore own validation and persistence. Both
portrait and landscape pickers advertise the same management shortcut. The
panel is as tall as the stage it shows (the choices, one form, or a form with
its error line), counted in wrapped rows within its 72 percent cap, so its
hint sits directly above the bottom border and a long Korean title wraps
whole inside it.

When saved results extend beyond the visible rows, Sessions shows the
visible range below Search, with arrows toward the hidden results. The
search counter still compares all matches to all saved sessions. The
`+ New session` action is outside both counts.

# TUI memory management

User approved building a functional terminal manager using existing TUI patterns while leaving the OpenPencil-controlled app blank. `/memories` and the Memories entry in `/settings` open one local overlay, never a model prompt or conversation entry. Protected text stays exclusively in the local manager and is never placed in shared Harness/Remote replay state.

Use existing modal surfaces: j/k or arrows select; Enter inspects source/text; `/` edits search; kind/privacy filters and page controls are explicit. Add/edit uses a literal multiline draft with paste, Ctrl+U clear and Ctrl+S save. Delete and declassification require typed confirmation for captured IDs/revisions, including bulk selections. Escape cancels without saving. Local-only agent defaults stay unavailable until local provenance/egress guards are ready; administrative protection of stored text remains safe. Settings expose independent system enablement and validated embedding-profile selection. Model preparation must be an explicit confirmed background task, never a render-time download. Backend memory code owns storage, validation and policy; the TUI owns only input and rendering.

# TUI terminal, keys and theming

The TUI draws through its own VT backend (`Sources/YeetTerminal`): alternate
screen, synchronized output, cell diffs, truecolor downsampled to 256 or 16
colours, kitty keyboard protocol with modifyOtherKeys as the fallback, SGR
mouse, bracketed paste and focus events. The terminal is restored on exit,
signals and Ctrl+Z. `YEET_TUI_BACKEND=pdcurses` keeps the old renderer for now.

All icons are ordinary Unicode symbols from the screen's shared vocabulary
(`● ○ ◆ ◇ ▸ ▾ ▤ ◈ ≡ ± ◐ ⚙`), not Nerd Font private-use glyphs, so the interface
renders the same in any monospace font. Lists that carry labels and details
(Commands, Model) align their detail column once per list rather than per row,
and the Model picker right-aligns its compact context window (`200K tokens`,
`1M tokens`); section headings in Settings use the same quiet uppercase rule as
the read-only windows and the Files inspector.

Keys and run updates are applied in queue order. They request a shared repaint
behind events already waiting, so a burst of typing does not draw every
intermediate character before Enter can send. Mouse hit testing flushes any
pending paint first. Workspace file discovery and the scheduler start after
the welcome frame.

The session list stays quick however many sessions the store holds. The store
keeps each session's listing record (title, model, updated time, message count)
until that session's manifest changes (inode, size or modification time), reads
only the changed sessions, in parallel, and keeps an in-memory stamp cache.
The TUI asks whether a batch of sessions is running with one store call rather
than one per row, so `/sessions` and the sidebar do not walk hundreds of locks
on the key loop. A listing with several hundred sessions is a few tens of
milliseconds at startup and around ten when warm, rather than a full re-read on
every open.

New and reopened sessions focus the composer. Sending a prompt, streaming a
reply and completing a run leave the current focus in place, so follow-ups only
need typing and Enter. The line under the composer shows which area takes keys.
Esc dismisses an editor popup first, then moves focus to the transcript for
navigation keys like j/k and q. Press i or Tab to return to the draft, which
keeps its text while the transcript has focus.

During a TUI process, each conversation keeps its own unsent draft and caret
when you switch sessions. Renaming the current conversation in Sessions updates
the picker and session heading while keeping the same draft and caret.

Up and Down move the caret through the draft's visual rows and stop at its
boundaries. Up from empty recalls the latest prompt. Ctrl+R searches history
even with a draft present. Enter takes the match into the composer. While a
recalled prompt is untouched, Up and Down past its visual rows browse history,
and Down past the newest entry restores the previous draft and caret. Editing
the recalled text makes it the live draft. The composer shows at most eight
rows; when the draft has more visual rows than fit, `▲` in the column left of
the send arrow on its first row means rows are hidden above, and `▼` on its
last row means rows are hidden below. The cues follow the caret and the wrap,
vanish when the whole draft fits, and take no row of their own.

The welcome wordmark shows the default model or one line pointing to
`/login` and `/model`. While a sent message is still the last visible entry,
the first reply row shows a spinner and waiting text. Reply text or visible
work takes over that row, and a settled run leaves no waiting text behind.

During a conversation the session shows the model on the hint row under the
composer, right-aligned to the arrow as `model (auto)`, at every size. It takes
no row of its own, so the transcript keeps the space a separate chip row used.
A long model name is cut before the ` (auto)` mode, and the hint's text keeps
priority when the row is narrow.

While a run writes the session, that same line under the composer says
`Running` and names the keys that act on it (`Ctrl+C stop`, `Ctrl+D detach`,
and the focus key), with the spinner in the column of the composer's `+`. A
narrow row shortens them to `^C` and `^D` and then drops words from the end,
keeping room for the model. A run in another process reads `Running elsewhere`
and offers no stop or detach key, since this process has neither. The line is
always there, so no row moves when a run starts or ends. The status row keeps
the location and the clock.

While a permission prompt is open, the composer says `Awaiting approval`
and keeps the stop key in view at 60 columns. Every outstanding request marks
its own tool row and narration group `Awaiting approval`. Answering the
request or stopping the run clears that live status.

A declined shell approval shows `Not approved (not run)` on the command and
its narration, including when the stored conversation is reopened.

Scrolled back, the status row also shows how many lines lie below and the key
to the latest (`10 lines below · Ctrl+End latest`), between the location and
the clock; the location gives way first, and a narrow row shortens the wording
but keeps the key. Only the status row counts the lines, so the task row does
not repeat them. Scrolling never changes the number of rows the transcript
keeps: only a failed or interrupted turn takes two task rows, scrolled or not.
Ctrl+End returns to the latest line from either focus; End does so only while
the transcript has focus, where the composer uses it for its own caret.
From transcript focus, Up and Down scroll three rows even through expanded
tool output. Like wheel and page scrolling, they clear the tool selection.
j/k select tool rows and their raw disclosures. The hint under the composer
shows the selection keys when tools are available and the Enter and Esc
actions while a row is selected. Esc clears the highlight and keeps both the
open details and the reading position. In message-copy mode the arrows move
between messages.

Keys are listed in one table, `KeyReference` in `YeetTUIScreens`; F1 and
`/help` show it above the slash commands, so a changed binding is changed
there too. Ctrl+P opens the command palette: one fuzzy search over the slash
commands, the saved sessions, the models and (once something is typed) the
workspace files. The palette is as tall as its matches with its top fixed,
shows `selected/total`, spells out a cut entry under a rule, and keeps the
terminal cursor on the query line for input methods. A first word shaped like a command that no
command answers (`/typo`, but not a path) shows a warning and keeps the draft
instead of going to the model.

The slash-command list and the `@` file list above the composer share one size
(`SuggestionPopup`): up to eight rows, a third of the screen at most, and never
over the composer. Its hint row starts with the position (`3 of 29`) so a
long list says that more is below, then drops keys from the end when narrow.
A cut description or path ends in an ellipsis.

Typing `@` at the start of the composer or after whitespace opens a list of
workspace files (from `git ls-files`, or a folder walk outside a repository),
ranked by fuzzy match on the file name first. Tab or Enter replaces the word
with `@path ` and does not send; Esc hides the list until the word changes.
The mention goes to the model as plain text.

Notices are toasts on the status row with a tone dot (accent, warning, error)
and expire after 4–15 seconds, twice as long for failures. The window title
shows the session and its state (`● ` running, `? ` waiting on you) and is
restored on exit. While the terminal is unfocused, a finished or failed run,
a permission request and a question send a desktop notification (OSC 99 on
kitty, OSC 777 on urxvt/foot/VTE, OSC 9 elsewhere) followed by BEL.
`YEET_NOTIFY=always` notifies while focused too; `off` or `0` turns it off.

Themes: see `docs/THEME_ARCHITECTURE.md`. `NO_COLOR` draws attributes only,
and `YEET_REDUCED_MOTION` holds the spinner still.

# TUI approval prompt

The user answers for the whole command or path, so the prompt never cuts it off.
The box is as tall as its content, up to the window. The command wraps with its
spacing and line breaks kept (`▍` starts a line, `┊` continues a wrapped one).
When it does not fit, the reason stays put, the command scrolls (↑↓, j/k,
PgUp/PgDn, Home/End, wheel) and a row says how many rows are above and below.
The answer keys stay on the frame at every size.

# TUI dialog surface

Every modal (help, settings, the permissions and sandbox dialogs, the command palette, pickers and their editors) paints
its frame with `SessionsDialog.modalSurface`, an opaque background. A plain fill keeps the background of the cell under it,
so a code block or table behind a dialog showed through as grey blocks. The Permissions dialog opens on the preset in force,
wraps each description under its name and grows to its content, so all three presets fit a 60x20 window. Dialog titles and
hints are cut to the frame with an ellipsis, never drawn over its right edge.

Footers drop hints, not the close key: `SessionsDialog.hint` keeps the optional hints in priority order and drops them from
the end until the rest fits, so `q close` or `Esc close` is always shown (Sessions, Model, Help, Settings). A list dialog
(Help, Settings, Model) says where it is: Help puts `1–7 of 71` in its heading when its body scrolls, Settings puts `3/12`
(the highlighted control among all controls) there, and Model's status row keeps its count first. Help labels and
descriptions wrap onto the rows below their column, and a label keeps its spacing (`Alt+B  Alt+F`) when it fits. Settings
shows a control's description inline only when the whole sentence fits the row; the highlighted control's description is on
the status row in full, wrapped onto a second status row when any description is wider than the box, so the list keeps the
same height as the highlight moves.

The list pickers (Sessions, Model, Memories, Tasks in its browse view) are as tall as their rows need, within the same
percentage cap, and never shorter than a few rows (`SessionsDialog.Box.modal(rows:)`). They are sized by every item, not the
filtered ones, so the box holds still while a search narrows the rows. A list longer than its box scrolls to the highlight
(Memories too). Each key is listed once: a picker's footer names its keys and its frame does not repeat the close key. The
Tasks form and delete prompt are sized to their fields the same way, with the hints directly under them; the focused
single-line field keeps its caret and newest text when it is too wide, and a focused Prompt shows its last rows (up to 8)
below the fields. On a short window the schedule syntax line yields to the Prompt.

Settings is sized the same way, to its list rows and status rows, within the 72 percent cap. A list that scrolls marks the
edge it hides in the padding column beside its border: `▲` when rows are above, `▼` when rows are below.

Authentication marks the selected provider with `▸` beside its sign-in status dot. Its heading shows the selected
position when the list scrolls. The footer fits the five action labels on one line at 60 columns by dropping the
navigation hint and tightening the separators.

The read-only section windows (Help, Status, Workspace, Custom providers, Files keys) are as tall as their wrapped
rows need within the 80 percent cap, counted in physical rows so a value that wraps at 60 columns grows the box. Their
first line sits directly under the frame, with no blank row, and a fitted box keeps the capped box's top (as the
command palette does), so the once-a-second Status and Workspace rebuilds do not move the line being read. Longer
bodies scroll as before, and the heading counts the logical lines on screen.

Status and Workspace compose Hangul in displayed paths and use `~` for the home directory, like the workbench.
A path that outgrows its value column continues below the label at full width and wraps between folder names.
Status also moves a session ID or title below its label when a word would split in the value column.

The question prompt (`ask_user`) is as tall as its question and answers need, up to 80% of the window, so three options
do not open a box of empty rows. When the question and choices exceed the box, they scroll together with the arrows,
Page Up/Down, Home/End or the wheel. The bottom row shows which rows are visible and how many there are. The custom input
and answer shortcuts stay below the scrolling content, and the frame hint keeps `Esc skip` as the box narrows. A long
custom answer shows its tail with a leading ellipsis and the caret after the last character. The box clears a one-column
gutter on each side, so the transcript's rail beside it does not show through as a stray bar.

# TUI diff review

The rail is a fifth of a 100-column or wider screen (22 to 34 columns) and at least 14 columns from 60 columns. Names are cut
in the middle, so a paired name such as `정산_합계_검증_discount.py` and `…_total.py` keeps both its start and its end. The
rail's last two rows hold the file count and the totals of all changed files (`+N -M`), so they stay whole at every width.
Below 60 columns there is no rail, and the totals are not on screen.

Under the heading, the selected file's name is bold and, when the file sits in a folder, its full path from the repository
root is muted on the next row. A changed line wider than the patch pane wraps onto the rows below it (see U15).
Up/Down and j/k move through those rendered rows. Page Up/Down move by the patch viewport height, Home and End show
the first and last pages, and n/p jump between hunks. Resizing rewraps around the same source position within a line.
Enter or `o` on a changed file opens the Files tab in that file's folder with the file under the cursor (U17). The diff keeps
its file, hunk and scroll; the tab cycle returns to it unchanged. A file deleted from the working tree has nothing to open, so
the summary row says "Deleted: no file to open in Files" until the next key. The inspector's keys are one per row, so they fit
its 14 columns at 100. Below 60 columns the inspector is not drawn and so does not show these keys. Paths the process reports
are composed before they are drawn, so a Korean folder name shows as syllables in the footer, the Files rail and the location line.

Git is never read on the key loop. A tab, a file step, `f` and `r` queue a `DiffLoad`; the loop runs it on a background queue
and hands the result back to the tab, which drops it if a later key asked for something else. While there is nothing to show,
the patch area says "Reading changes…" or "Reading diff…"; rows of another file are never left under the new name. `f` and
`r` keep the rows of the same file up and the summary row says "Refreshing…". Enter opens Files with the diff's own snapshot.
`/files` still reads git on the key loop.

Files shortens names in the middle so similar names keep their distinguishing endings. At 100 columns and above, the
inspector wraps the full selected name above its metadata. In the narrow layout, a shortened selection gets its full name
below the list when it fits alongside at least one list row. Both wrap at character boundaries and count terminal columns.

The Files status row shows `? hints` in both layouts. The shortcut opens the shared read-only key dialog over Files, with
the keys for selection, opening folders, moving to the parent and returning to the session. Enter on a file keeps it
selected. Closing the help with Esc, Enter or q returns to the same directory and selection.
