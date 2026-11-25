# Edit tool: why edits fail and what to change

Date: November 25, 2026
Repository: /Users/kyooni18/Code/Yeet (HEAD 4af65fc)
Follows: HARNESS_TOOLS_RESEARCH_2026-11-02.md (section 3)

## Summary

The local session history holds 3,517 `apply_file_edits` calls from 1,100 sessions. Of those calls, 409 (11.6%) failed. Most failures come from Yeet's own gates and schema, not from models copying text badly:

| Failure class | Share of failures | Cause |
|---|---|---|
| Read-coverage gate | 43% | Harness policy |
| Argument shape (path placement, stringified `changes`, same file twice, other) | 26% | Schema |
| Overlap and no-op | 11% | Harness policy |
| Text not found or ambiguous | 6% | Model copied text wrongly |
| Stale file, line range, create-exists, lock, other | 14% | Mixed |

The read-coverage gate looks like a regression. It rejected no calls before November. In the first half of November it rejected 12.3% of all edit calls, and since November 16 it has rejected 25.1%. Failures from every other cause stayed near 4% in late October and the first half of November.

The timing matches commit a08073a, which kept the coverage checks on in Unlimited mode. Before that commit, Unlimited mode bypassed them (recommendation E2 in the November 2 research). The second half of November is mostly Haiku, so part of that rise comes from the change in models. The rise from 0% to 12.3% happened with the same models as before.

The external evidence agrees. Most harnesses do not fail because one diff format is better. They fail when the edit contract asks the model to do something it was not trained to do, such as copying text exactly, using an unfamiliar diff dialect, filling a deep JSON schema, or meeting a policy it cannot see.

## 1. How the major harnesses edit

| Harness | Model-facing shape | Anchor | Staleness rule | Recovery |
|---|---|---|---|---|
| Claude Code | `Edit(file_path, old_string, new_string, replace_all)`, `Write` | Exact text, must be unique | The file must have been Read in this session. Rejects if the file's mtime changed since that Read. **File-level**, not per line | Error string, model retries |
| Codex CLI | `apply_patch` V4A envelope, sent as a **freeform tool with a Lark grammar**, so the sampler cannot emit a malformed envelope | Context lines plus `@@` scope headers, no line numbers | Patch context must match the current file | Parser error, retry |
| Aider | Format chosen per model: SEARCH/REPLACE `diff`, `diff-fenced` (Gemini), `udiff` (GPT-4 Turbo), `whole`, architect/editor split | Text | None beyond matching | "Flexible patching": relative indentation, sub-hunk splitting, varying context. Turning it off gives **9× more edit errors** |
| Gemini CLI | `replace(old_string, new_string, expected_replacements)` | Exact match, then flexible match, then **an LLM call that corrects** old_string (escaping, whitespace) | Not file-level | Fixes many mismatches without a retry, but adds latency |
| opencode | `edit(old,new)` | A chain of matchers: exact, line-trimmed, block-anchor (Levenshtein on middle lines), whitespace-normalized, indent-flexible, and others | Not file-level | Fuzzy matching. Has known bugs from it picking the wrong match |
| Cline / Roo | SEARCH/REPLACE blocks (`replace_in_file` / `apply_diff`) with a fuzzy threshold and line hints | Text plus an optional line hint | None | Fuzzy matching |
| Cursor | The frontier model writes a sketch (`// ... existing code ...`). A small "fast-apply" model merges it with speculative decoding | No anchor; a second model merges | n/a | Avoids text anchoring entirely. Cursor reports a full rewrite beats aider-style diffs for files under about 400 lines |
| oh-my-pi (hashline) | Read output tags each line `LINE:HASH\|content`. Edits refer to `2:f1`, a range `1:a3..3:0e`, or "insert after" | **Line number plus content hash**, no copied text | A hash mismatch means the file is stale, so the edit is rejected | Over 16 models it averaged **+15 points vs patch**. Weak models gained most (Grok Code Fast 6.7% → 68.3%). It beat replace by a smaller margin, and lost to it on DeepSeek V3.2 |

What these harnesses share:
1. **Training priors dominate.** Codex models do best with apply_patch and other models do badly with it. Claude models are tuned on str_replace with Read before Edit. Aider and the hashline benchmark both find that the best format depends on the model.
2. **Every format that copies text fails the same way.** The model must reproduce whitespace, escapes and indentation exactly. Harnesses respond with fuzzy matching (Aider, opencode, Roo), LLM correction (Gemini), or by dropping copied text in favor of line-plus-hash anchors (hashline).
3. **Staleness checks are file-level and cheap** (mtime or hash). No major harness enforces line-level read coverage the way Yeet does.
4. **A failed edit costs a round trip, not the task.** Harnesses that return what they need in the error (nearest match, current content) save a turn. Edits that apply silently in the wrong place are worse than rejected ones, which is the risk of aggressive fuzzy matching.

## 2. What Yeet's data shows

Method: a scan of `~/.yeet/sessions/*/conversation.json` for every `apply_file_edits` and `read_file` call, with errors grouped by message. The scripts are in /tmp/editstudy and are not committed. Caveats: the model is taken from session metadata (the last model used), so a session that switched models is attributed to one of them. Detecting reads and writes done through the shell uses regexes.

### 2.1 Failure rate by model (models with at least 50 calls)

| Model | Calls | Failed | Main failure class |
|---|---|---|---|
| gpt-6.1-sol (codex-cli) | 1155 | 11.1% | Read coverage (90 of 128) |
| gpt-6-luna (codex-cli) | 899 | 12.0% | Shape: path placement, same file twice, no-op, overlap |
| gpt-6.1-terra (codex-cli) | 765 | 5.2% | Read coverage |
| deepseek-v4.1-flash-1017 | 175 | 5.7% | Mixed |
| claude-haiku-5-5 (API) | 136 | 35.3% | Read coverage (32), stringified `changes` (8) |
| mimo-v2.6-pro | 116 | 14.7% | Stringified `changes` (11) |
| kimi-k3.1-pro | 59 | 10.2% | n/a |

With fewer calls: claude-sonnet-5-5 failed 8 of 15 (53%), mostly on coverage, and k-exaone failed 14 of 21 (67%), on path placement and coverage.

### 2.2 The read-coverage gate (176 failures)

| Situation before the rejected edit | Count |
|---|---|
| The model edited lines it had not shown with `read_file` (`did not display required lines`) | 67 |
| Read with `read_file`, then some shell command ran | 33 |
| The target was never read with `read_file` | 30 |
| Read, then a shell command that named the file | 25 |
| Read, and nothing obvious changed (possible bug or path-root mismatch) | 16 |
| Only the model's own earlier edit touched the file | 5 |

- **In 70 of the 97 "never read" and "partial range" cases, the model had already seen the file through `sed -n`, `cat`, `rg`, or `head` in `run_shell`.** The gate does not credit reads done through the shell. Models call `run_shell` 16,892 times and `read_file` 7,411 times, and the Codex models in particular read through `sed`. The gate punishes their normal behavior.
- 148 of the 176 rejections were followed directly by `read_file`. So the gate mostly adds a round trip. It rarely catches a real mistake, because the retry usually passes unchanged.
- One "nothing obvious" case is a real bug. The model read `/abs/misutgaru/packages/frontend/package.json` and then edited the relative path `packages/frontend/package.json`. That path resolved against the Yeet workspace, not misutgaru, so the coverage lookup missed. The error message showed the wrong absolute path, and the model could not have known why.

### 2.3 Schema and shape failures (106, about 26%)

- `change requires path` / `Each change needs its own path` (56): `path` was placed at the top level, next to `edits`, or inside the edit. Three levels of nesting (`changes[].edits[].range{}`) are hard to fill reliably. gpt-6-luna and exaone account for most of these.
- `changes` sent as a JSON-encoded **string** (28 calls, **100% failed**), mostly from mimo, Haiku, and DeepSeek. The harness can parse the string itself.
- `Multiple changes target the same source file` (24): the harness can merge these changes itself.
- No-op (21) and overlap (24): the request was valid, but the harness rejected how it was split into edits.

### 2.4 Failure rate by edit kind

| Kind | Calls | Failed |
|---|---|---|
| patch | 1125 | 8.8% |
| fileOp | 275 | 7.6% |
| replace (line range) | 844 | 11.0% |
| insert | 577 | 11.4% |
| delete | 222 | 12.2% |
| replaceText | 775 | 15.9% |
| replaceNode | 61 | 32.8% |
| replaceBody | 28 | 60.7% |

Only 22 failures were "oldText not found" and 3 were "ambiguous". The fallback added in 7466f33 (relaxed matching plus nearest-line hints) is doing its job. Copying text is **not** Yeet's main problem today.

### 2.5 Edits made through the shell

In sessions that also used the edit tool, `run_shell` wrote source files about 1,100 times: 729 Python `write_text`/`open(...,'w')`, 299 `cat >`, 45 `sed -i`, and 34 `git apply`. The edit tool made 3,517 edits. 33 shell writes came right after a failed edit, where the model gave up on the tool. These writes skip snapshots and transactions, and they make the coverage gate fail on later edits (§2.2).

### 2.6 Hashline is built but not reachable

`RuntimeSource/src/edit-backend/dialects/hashline.ts` and `sloppy.ts` are registered in `backend.ts`. `ModelDialectSelector` and `edit-backend.json` support choosing a dialect per model. However, the Rust tool only sends `patch` or `changes`, and `read_file` prints `N|content` with no hash. No model can use hashline today.

## 3. Recommendations, in order

### R1. Replace line coverage with a file-level freshness check plus anchor checks (about 43% of failures)

- For **text-anchored** edits (`replaceText`, `patch`), the anchor is the proof: the old text or context must match the current file. Do not also require that `read_file` showed those lines. Reject only when the file's content hash differs from the last version the model saw *and* the anchor no longer matches.
- For **line-addressed** edits (`replace`, `insert`, `delete`), keep a freshness check, but make it file-level (Claude Code's model), or switch to hash anchors (R4).
- Keep stale-write protection under Unlimited mode (the goal of E2). Only the line-coverage requirement goes.
- When a rejection is still needed, **put the current content of the target region in the error** and register it as read. The retry then needs no separate `read_file` call (this saves 148 round trips in this dataset).
- Fix path-root resolution: resolve relative edit paths the same way as the matching read, or reject an ambiguous relative path with both candidate absolute paths in the message.

Expected effect: removes most of the 176 coverage failures, and the overall failure rate drops toward the 4–5% it was before November.

### R2. Make the schema flat and accept common mistakes (about 26%)

- Parse a JSON-string `changes` (or `edits`) value.
- Accept `path` at the top level for single-file calls, and `path` placed next to `edits`.
- Merge several changes that target the same file, in order, instead of rejecting them.
- Return a no-op as success with `changed: false` and a note, not an error.
- Apply edits in one file **in order**, each against the result of the previous one (Claude MultiEdit semantics), instead of failing on overlap. Keep the overlap error only for line-addressed edits within one batch.
- Take `replaceNode`, `replaceBody`, and `deleteNode` off the default surface (33–61% failure) and offer them only through discovery.

### R3. Choose the dialect per model family; Yeet already has the selector

The Codex and GPT families keep `patch`. They were trained on it, and its 8.8% failure rate is the lowest. Where the provider supports custom or freeform tools, send apply_patch as a grammar-constrained freeform tool, as Codex does, so the envelope cannot be malformed.

Claude gets a **flat, str_replace-shaped tool** (`path`, `old_string`, `new_string`, `replace_all`), the same shape as its training. Claude's Yeet failures were almost all from the coverage gate and nesting.

Weaker open models (deepseek-flash, mimo, exaone, kimi) get hashline, once it is wired in (R4). Those are the models where the hashline benchmark found the largest gains.

Every dialect lowers to the same `ApplyRequest`. Path checks, transactions, and outcome reporting stay shared, as planned in E6.

### R4. Make hashline reachable

Have `read_file` emit `N:hhhh|content` when the active dialect is hashline. Make a hash mismatch a stale-file rejection that returns the fresh lines. Line plus hash makes the anchor check itself the freshness check, so R1's coverage tracking is not needed for these edits.

### R5. Keep matching truthful; do not add a fuzzy matcher

Only 25 failures were not-found or ambiguous. The opencode and Gemini experience shows that more aggressive fuzzy matching causes silent wrong-place edits. Small additions are still worth it:
- Strip line-number prefixes such as `470|` from `oldText` and patch context.
- Normalize curly and straight quotes and other look-alike Unicode only when the match is still unique.
- Report which match mode was used.

### R6. Track shell writes instead of fighting them

After each `run_shell`, re-hash the files the session holds snapshots for. That way a shell write shows up as an observed change, not as a surprise rejection later. Optionally, mark files printed by `sed -n` or `cat` as seen at file level. The fixes in R1–R3 also lower the friction that pushes models to write through the shell.

### R7. Measure with replay, not opinion

Turn these 3,517 real calls into a replay set: arguments plus the file state at the time of the call, where it can be rebuilt from snapshots. Run R1 and R2 offline and count how many of the 409 failures pass, and confirm that none apply to the wrong place. Add `model`, `dialect`, and `failureClass` to the edit telemetry so the next audit does not need regexes.

## Sources

- Can Bölük, "The Harness Problem" (Feb 2026): https://blog.can.ac/2026/02/12/the-harness-problem (redirects to https://stencil.so/blog/the-harness-problem)
- Aider edit formats: https://aider.chat/docs/more/edit-formats.html
- Aider, "Unified diffs make GPT-4 Turbo 3X less lazy": https://aider.chat/docs/unified-diffs.html
- OpenAI apply_patch guide: https://developers.openai.com/api/docs/guides/tools-apply-patch
- V4A format write-up: https://codex.danielvaughan.com/2026/03/31/codex-cli-apply-patch-v4a-diff-format/
- Gemini CLI file-system tools (mirror): https://ithub.global.ssl.fastly.net/BlocksOrg/gemini-cli/blob/main/docs/tools/file-system.md
- opencode edit strategies (secondary): https://lzwjava.github.io/opencode-nine-strategy-edits-en, https://gist.github.com/SamSaffron/d8b891a7a9d549bc78f19de2d4b98855
- Hashline vs replace replication attempt: https://dev.to/nwyin/hashline-vs-replace-does-the-edit-format-matter-15n2
- "Physics of Coding Agents" preprint (could not be fetched, HTTP 403): https://www.preprints.org/manuscript/202610.1889

## Implemented (November 25, 2026)

| Commit | Change | Historical failures addressed |
|---|---|---|
| 4a8e853 | Text, patch, and declaration edits (and file delete/move) bind a fresh snapshot of current contents; the anchor match is the freshness check. Coverage stays narrow: prior reads of identical contents plus lines the anchors proved. Line-range edits keep coverage and staleness checks. | 146 of 176 coverage rejections |
| 042757e | Repair unambiguous shapes: valid JSON-string `changes`, a top-level `path`, top-level `edits`, bare edits inside `changes`. | 30 path-placement failures |
| e5ae399 | Coverage/stale rejections of line-range edits append the targeted lines (±2 context) read through read_file, so they count as read and the retry needs no extra turn. | Remaining 30 coverage rejections become one-turn retries |
| 6c5ff60 | Malformed JSON-string `changes` (all 28 historical cases had broken double escaping) get a precise error pointing to `patch`. | Better recovery, not prevention |
| bfc2286 | All-replaceText changes whose edits overlap or chain (a later oldText exists only after an earlier edit) apply in order, lowered to one edit over the changed lines. | Most text-overlap rejections |
| 13a400d | Missing-file errors name the directory relative paths resolve from. | Wrong-project relative paths |

Projected from the session replay: 176 of 409 historical failures (43%) would not occur, taking the failure rate from 11.6% to about 6.6% before counting overlap and retry improvements. This is an estimate from argument shapes; anchors that would not have matched current contents are not modeled.

Not done, needs a decision: exposing line hashes in read output (hashline-style self-verifying range edits) costs tokens on every read; `tool_protocol.rs` strips them deliberately. Per-model dialect routing (R3) and shell-write snapshot refresh (R6) remain open, and R7 telemetry (`failureClass`, dialect) would make the next audit cheaper.

## Line anchors (fa82a86)

read_file now shows `57qk|code`: the line number, a two-letter content mark (sha256 of the line, letters `a-z` without `l`/`o`), then `|`. Range and insert edits may cite anchors; a verified anchor makes the edit self-verifying (no read coverage, fresh snapshot, daemon re-checks the line hash). Anchors resolve leniently (`57qk`, `57qk|code`, `57|qk`, `57|code`, `qk|code`) but every part present must agree on exactly one line.

Evaluation (scripts in /tmp/hashstudy, not committed): a 665-line Rust file, 10 single-call edit tasks, scored with the lenient resolver. Claude Sonnet 5.5 and Gemma 4 runs excluded (Sonnet by request; Gemma rate-limited).

| Marker | Correct edits, 5 models × 10 | Extra tokens/line, Claude | Extra tokens/line, GPT/DeepSeek/Qwen |
|---|---|---|---|
| none (numbers only) | 50/50 | 0 | 0 |
| two letters `57qk` | 50/50 | 1.9 | ~1.1 |
| common CJK `57地` | 46/50 | 1.0 | ~1.4 (rare-block CJK on DeepSeek) |
| common Hangul `57발` | 46/50 | 1.0 | not measured |
| 4 hex `57:af16` | 41/50 | 4.0 | 3.4 |

Models: Claude Haiku 5.5, Gemini 3.8 Flash, gpt-6.1-sol, gpt-6-luna, gpt-6.1-terra. All failures were miscopied marks that the resolver rejects safely. Full-range Hangul syllables (13 bits) cost 2.35 tokens/line and jamo pairs 8.0; only common syllables are single tokens. Baseline is about 17 tokens per code line on Claude.
