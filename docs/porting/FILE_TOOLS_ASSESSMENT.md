# Yeet File Tools Assessment & Swift Rewrite Guidance

Date: 2026-11-27  
Branch: `yeet-swift-rewrite` (`f1fd286d`)  
Follows: `docs/EDIT_TOOL_RESEARCH_2026-11-25.md`, `docs/porting/spec/03-tools.md`, `docs/porting/spec/06-shell-sandbox-mcp-web.md`, `yeet-swift/docs/PARITY_MATRIX.md`

---

## 1. Executive Summary

Yeet’s November 2026 file-tool redesign (`983e47d5` → `fa82a86a`) is a **strong, empirically driven model-facing contract**. Consolidating the always-on file surface to three tools (`read_file`, `search_workspace`, `apply_file_edits`), introducing a single-source-of-truth tool spec table (`Harness/tools/spec.rs`), adopting two-letter line anchors (`57qk|code`), allowing self-anchored edits to bypass the legacy read-coverage gate, and self-healing read-evidence rejections all directly fix the highest-frequency edit failures measured in session history.

However, the implementation is **architecturally mid-transition**: ~70% of the logic now runs in-process in Rust (`Harness/tools/`), while transactional file commits, snapshot storage, seen-line checks, rebasing, and post-edit `anchors` generation still cross an NDJSON stdio pipe into the legacy Node/Bun TypeScript edit daemon (`RuntimeSource/src/edit-backend/`).

For the ongoing **Swift rewrite (`yeet-swift/`)**, blindly porting `src/edit.rs` + `Harness/tools/editing.rs` 1:1 would:
1. Re-introduce a Node/Bun runtime dependency solely to run ~400–500 lines of transactional write/diff/rebase code (conflicting with `PARITY_MATRIX.md` D1’s goal of removing `RuntimeSource` from runtime).
2. Replicate 4 IPC round-trips and 3 full-file disk reads per self-anchored edit.
3. Carry forward concrete bugs and format drift (`57qk|code` vs `57:a1b2|code` anchors, `57|if` parser ambiguity, missing `nearest_hint` on exact `replaceText` misses, unbounded batch read output, `patch` compaction loss, and `editing.rs` exceeding D11’s 1,200-line module limit).

**Core recommendation for the Swift rewrite:** Preserve the **model-facing contracts** (schemas, two-letter anchors, self-anchored snapshot binding, self-healing coverage errors, request-shape repair, transactional safety), but **eliminate the out-of-process TypeScript edit daemon** in Phase 3 by implementing the transactional commit, rebase, compact diff, and snapshot store **in-process in Swift**, while fixing the behavioral bugs cataloged below (and documenting intentional fixture deltas in Phase 7).

---

## 2. Current Architecture (Rust + TS Daemon)

| Layer | Responsibility | Source Files |
|---|---|---|
| **Catalog & Policy** | Single authoritative table (`ToolKind`, `ToolAccess`, basic prefix order, capabilities, UI labels); JSON schemas in `definitions.rs`. | `Harness/tools/spec.rs`, `Harness/tools/definitions.rs` |
| **Read & Search (In-Process Rust)** | `read_file` (single + up to 8-item `requests` batch), `search_workspace` (`.gitignore`-aware via `ignore::WalkBuilder`, source-first directory priority), hidden legacy dispatch (`read_files`, `list_files`), local snapshot handles (`r_<sha256>`). | `Harness/tools/io.rs`, `Harness/tools/evidence.rs`, `Harness/tools/paths.rs`, `Harness/tools/context.rs` |
| **On-Demand Symbols (In-Process Rust)** | `outline` and `find_symbol` (tree-sitter, Rust/TS/JS only, attached via `search_tools`). | `Harness/tools/symbols.rs`, `Harness/tools/symbol_tools.rs` |
| **Edit Frontend & Lowering (In-Process Rust)** | Request-shape repair, two-letter line anchor resolution, self-anchored snapshot binding, `replaceText` (exact/relaxed/chained), `*** Begin Patch` parsing, tree-sitter semantic edits, cross-session edit lock, self-healing read-evidence errors. | `Harness/tools/editing.rs`, `Harness/tools/text_edit.rs`, `Harness/tools/syntax_edit.rs`, `Harness/tools/edit_lock.rs` |
| **Edit Backend (Out-of-Process TS Daemon)** | Snapshot store, seen-line interval tracking, concrete splice engine, stale-snapshot rebasing, journaled atomic commits, compact diffs, `freshAnchors`, unused `search`/`listFiles`/dialects. | `src/edit.rs`, `RuntimeSource/src/edit-backend/{backend,apply,transaction,rebase,text,diff,snapshot,ranges}.ts` |

---

## 3. Strengths to Preserve in the Swift Rewrite

1. **Consolidated, prompt-cache-stable tool surface (`Harness/tools/spec.rs`, `Harness/tools/definitions.rs`)**
   - Always-on basic file tools are only `read_file`, `search_workspace`, `apply_file_edits`.
   - `list_files` is omitted from the model-visible catalog (delegated to `run_shell`) while retained as hidden compatibility dispatch (`Harness/tools.rs:643-651`); `read_files` is absorbed into `read_file.requests`.
   - Append-only ordering of basic specs preserves provider prompt-cache prefixes.

2. **Two-letter line anchors (`57qk|code`) (`Harness/tools/io.rs:90-122`, `Harness/tools/editing.rs:777-906`)**
   - 24-letter lowercase alphabet excluding `l` and `o` (`abcdefghijkmnpqrstuvwxyz`) derived from the first two SHA-256 bytes of each line.
   - Achieved 50/50 copy fidelity across a 5-model, 250-edit evaluation at ~1.1–1.9 tokens/line.
   - Lenient parser accepts `57qk`, `57qk|code`, `57:qk`, `57|qk`, `57|code`, and unique `qk|code` while verifying all present parts agree on exactly one line.

3. **Self-anchored edit verification (`Harness/tools/editing.rs:216-322, 724-775`)**
   - `replaceText`, `patchHunk`, tree-sitter declaration edits, `insert` at `start`/`end`, `delete`/`move` fileOps, and range edits with verified line anchors bind a fresh snapshot directly without requiring prior `read_file` coverage.
   - Plain integer line numbers retain strict read-coverage and staleness checks.
   - Post-binding coverage is narrowed via `limit_snapshot_coverage` so a small edit never silently promotes to full-file read coverage.

4. **Self-healing error & request-repair pipeline (`Harness/tools/editing.rs:26-110, 935-1106`; `Harness/tools/text_edit.rs:443-487`)**
   - Read-evidence rejections read the targeted lines (+2 lines context, bounded to 160 lines) via `read_file` and attach them to the error as valid read evidence, saving a full retry turn.
   - Unambiguous malformed call shapes (stringified `changes`, top-level `path`/`edits`, bare edits inside `changes`, duplicate same-path change entries, legacy flat `start`/`end` range fields) are normalized before validation.
   - Overlapping or chained `replaceText` edits within one file apply sequentially and lower to a minimal line edit.

5. **Security, scope & concurrency guarantees (`Harness/tools/context.rs`, `Harness/tools/edit_lock.rs`, `Harness/tools/io.rs`)**
   - `ToolExecutionContext` centralizes session cwd resolution, context-root approvals, MCP `hard_access_root`, and `protected_write_paths`.
   - `WorkspaceEditLock` serializes only the commit phase across sessions—never across approval prompts or edit preparation.
   - Externalized `read_file` previews trim `read_cache` strictly to complete, unmodified source lines visible in the preview (`io.rs:520-566`).
   - `search_workspace` respects `.gitignore`, refuses symlinks, ignores internal/generated directories, and sorts source directories first.

---

## 4. Concrete Findings: Bugs, Drift & Structural Debt

### High Priority

#### F1. Split-Brain Rust ↔ TS Edit Daemon (IPC/Disk Churn & Sidecar Coupling)
- **Where:** `Harness/tools/editing.rs:223-358, 607-683`, `src/edit.rs`, `RuntimeSource/src/edit-backend/backend.ts`
- **Problem:** A single self-anchored `replaceText` or `patch` edit currently performs **3 full-file disk reads, 4 IPC round-trips, and 2 full-file JSON serializations over stdio**:
  1. `local_snapshot_for_path` reads the file in Rust (`editing.rs:613`).
  2. `bind_anchor_snapshot` calls `edit.read(path, Some(1), Some(lines), ...)` (`editing.rs:624-625`) — the TS daemon reads the file from disk, computes `content`, `numbered`, and `anchored` for the entire file, and sends all three over JSON stdout; Rust discards everything except `read.snapshot`.
  3. `concretize_text_edits`/`concretize_semantic_edits` calls `edit.snapshot_text(&snapshot)` (`editing.rs:281`) — sending the entire file text over JSON stdout a second time.
  4. `limit_snapshot_coverage` (`editing.rs:313`) makes a 3rd IPC call.
  5. `edit.apply` (`editing.rs:332`) makes a 4th IPC call, where `backend.ts:509` reads the file from disk a 3rd time to verify digests and commit.
  6. `record_post_edit_snapshots` reads the file in Rust (`editing.rs:656`) to confirm the revision.
- Additionally, `RuntimeSource/src/edit-backend/` carries ~2,000 lines of TypeScript, including unused `search`, `listFiles`, and edit dialects (`ApplyPatchDialect`, `HashlineDialect`, `SloppyDialect`).
- **Swift Rewrite Impact:** `PARITY_MATRIX.md` currently classifies `src/edit.rs` as `PORT` without a decision item for `RuntimeSource/src/edit-backend/`. Porting the ~400–500 lines of real backend mechanics (`transaction.ts` journaled atomic writes + recovery, `rebase.ts`, `diff.ts`, `apply.ts` splices, CRLF/BOM `text.ts`, `snapshot.ts`) directly into Swift eliminates the Node/Bun dependency, removes all IPC overhead, and guarantees format unity.

#### F2. Anchor Format Drift Between `read_file` and `apply_file_edits`
- **Where:** `Harness/tools/io.rs:104-122`, `Harness/tools/editing.rs:351-358`, `RuntimeSource/src/edit-backend/backend.ts:87-102, 485, 563, 595`, `RuntimeSource/src/edit-backend/text.ts:48-56`, `RuntimeSource/src/edit-backend/apply.ts:39`, `Harness/tools/definitions.rs:412`
- **Problem:**
  - `read_file` renders two-letter marks: `57qk|code`.
  - `apply_file_edits` returns `file.anchors` built by `freshAnchors()` → `formatAnchored()` in the TS daemon, which **still emits the legacy 4-hex `57:a1b2|code` format**. `editing.rs:351-358` rewrites `file.snapshot` to `r_<revision>` but never rewrites `file.anchors`.
  - Daemon anchor-mismatch errors (`apply.ts:39`) and `mcp_read_file_tool_definition` (`definitions.rs:412`) still use the old `line:hex` format/wording.
- **Fix:** Emit `57qk|code` uniformly across `read_file`, post-edit `file.anchors`, error messages, and MCP tool descriptions (while keeping `legacy_hex` parsing only as an optional backwards-compat fallback if needed).

---

### Medium Priority

#### F3. Anchor Parser Misclassifies Two-Letter Code Lines in `57|<code>` Form
- **Where:** `Harness/tools/editing.rs:844-850`
- **Problem:**
  ```rust
  if mark.is_empty()
      && let Some(after) = content
      && is_line_mark(after.trim())
  {
      mark = after.trim();
      content = None;
  }
  ```
  When a model uses the supported `line|code` form on a line whose trimmed text is two lowercase ASCII letters without `l` or `o` (e.g. `57|if`, `57|fn`, `57|in`, `57|id`, `57|as`, `57|at`, `57|ui`), the parser treats `after` as a two-letter line mark instead of line content and falsely rejects the anchor.
- **Fix:** When `head` had only a number and `|` is followed by a 2-letter mark candidate, accept the line if *either* `line_mark(line) == token` *or* `line.trim() == token` (and for line-less `|token`, keep exact content semantics since there is no leading mark).

#### F4. Missing `nearest_hint` on Default Exact `replaceText` Misses
- **Where:** `Harness/tools/text_edit.rs:121-126` vs `175-180, 424-429`
- **Problem:** Default `replaceText` (`matchPolicy: "exact"`) returns a generic "not found" error with **no** `nearest_hint`. `nearest_hint` is only computed in `replace_text_fallback` (`matchPolicy: "relaxed"`) and `hunk_span`.
- **Fix:** Append `nearest_hint` on exact-match `replaceText` failures too so models can self-correct typos/whitespace drift on the next attempt without an extra `read_file` turn.

#### F5. Missing-File Error Ordering Skips Cwd Guidance for String Anchors
- **Where:** `Harness/tools/editing.rs:220-222, 615-618, 797-798`
- **Problem:** `resolve_line_anchors` runs before `bind_anchor_snapshot` and calls raw `std::fs::read(path)`. If a model supplies a string anchor (`"57qk"`) for a nonexistent relative path, it hits `read <path> to resolve line anchors: No such file or directory` instead of the cwd-naming error (`{path} does not exist. Relative paths resolve from the session directory ...`).
- **Fix:** Centralize the missing-file check (with session `working_directory` context and `fileOp:{kind:"create"}` hint) before anchor resolution and snapshot binding.

#### F6. `apply_file_edits` Schema Size & Complexity
- **Where:** `Harness/tools/definitions.rs:189-225, 332-348`, `Harness/tools/syntax_edit.rs:160-186`
- **Problem:** One always-on tool schema embeds 10 edit variants (`replaceText`, `replace`, `delete`, `insert`, plus 5 tree-sitter node kinds `replaceNode`/`replaceBody`/`deleteNode`/`insertBefore`/`insertAfter`) alongside `patch` and 3 `fileOp` kinds. The 5 syntax variants only support 7 languages (`rs`, `ts/tsx`, `js/jsx`, `py`, `c`, `cpp`, `swift`) and add substantial per-turn prompt-token and `oneOf` schema complexity—plus a hard dependency on 7 tree-sitter C grammars (`PARITY_MATRIX.md` D5).
- **Swift Rewrite Impact:** Decide explicitly (alongside D5) whether the 5 declaration-edit variants stay in the always-on schema, move behind a capability/separate tool, or are kept for strict parity.

#### F7. Unbounded Aggregate Output in `read_file` Batches
- **Where:** `Harness/tools/io.rs:572-605`
- **Problem:** Each request in `read_file.requests` (up to 8) independently externalizes at 12–16 KB, but `read_file_batch` joins all 8 JSON objects directly without an aggregate budget check—allowing up to ~100–128 KB inline in a single tool result.
- **Fix:** Enforce an aggregate inline byte budget (e.g., 32–48 KB) on `read_file_batch`, externalizing or tightening per-entry preview budgets when the batch exceeds it.

#### F8. Self-Healing & Boundary-Anchor Edge Cases
- **Where:** `Harness/tools/editing.rs:98-104, 305-321`
- **Externalized target reads silently dropped:** `read_range_edit_targets` looks only for `value.get("lines")`. If a rejected edit targets long/minified lines that exceed `EXPLICIT_INLINE_BYTES` (16 KB) and externalize, `lines` is missing (`preview` is present instead) and no snippet is appended.
- **Boundary-only verification on multi-line ranges:** A `replace` from `"10ab"` to `"200cd"` verifies only lines 10 and 200, yet credits `10..=200` as verified/covered. This is a reasonable ergonomic tradeoff, but should be explicitly documented in the spec as boundary-anchor verification (not interior-line hashing).

#### F9. Module Size Violation (`editing.rs`) vs `PARITY_MATRIX.md` D11
- **Where:** `Harness/tools/editing.rs` (1,212 lines; D11 caps focused tool modules at 1,200 lines including tests).
- **Swift Rewrite Impact:** Split the Swift implementation cleanly by responsibility from day one (see Section 5) so every file stays well under the 1,200-line cap.

---

### Low Priority / Ecosystem Drift

#### F10. Request Compactor Drift for `patch` and `read_file`
- **Where:** `RuntimeSource/src/compact/requestCompactor.ts:259-333`
- **Problem:**
  - `compactToolArguments` summarizes `apply_file_edits` only when `Array.isArray(value.changes)`. Calls using `patch` (now explicitly recommended for large edits) fall through to 240-char truncation, losing the list of edited file paths in compacted history.
  - `compactToolResult` for `read_file` preserves legacy `duplicate`/`hasMore` keys and up to 4 KB `preview` payloads while omitting `firstUnreadLine`.
- **Fix:** In the Swift context compactor (Phase 2), parse `*** (Add|Update|Delete) File:` / `*** Move to:` headers when compacting `patch` arguments, preserve `firstUnreadLine`, and bound/omit redundant `preview` text in historical `read_file` results.

#### F11. Language-Support Divergence Between `syntax_edit.rs` and `symbols.rs`
- **Where:** `Harness/tools/syntax_edit.rs:166-176` (7 languages) vs `Harness/tools/symbols.rs:35-44` (Rust/TS/JS only).
- **Fix:** If Swift vendors tree-sitter grammars under D5, keep language support consistent between `outline`/`find_symbol` and declaration edits (or share a single grammar registry).

---

## 5. Target File-Tools Architecture for Swift Phase 3 (`YeetCore`)

To preserve external parity while eliminating the split-brain daemon and respecting D11 (< 1,200 lines/file):

```text
Sources/YeetCore/Tools/Files/
├── FileToolSpecs.swift         // ToolSpec rows & JSON schemas (read_file, search_workspace, apply_file_edits, outline, find_symbol)
├── LineAnchors.swift           // 24-letter two-letter mark (`57qk|code`), lenient parser (with F3 fix), uniform post-edit formatter (F2 fix)
├── FileReadSearch.swift        // read_file (single + bounded batch F7), search_workspace (.gitignore walker), hidden compat aliases
├── EditEvidence.swift          // ReadCacheEntry, EditReadCoverage, local r_<sha256> snapshots, invalidation rules
├── EditRequestNormalizer.swift // Request-shape repair, legacy flat range folding, same-path merge, missing-file cwd diagnostics (F5)
├── TextEditLowering.swift      // replaceText (exact + nearest_hint F4, relaxed, chained sequential), *** Begin Patch parser
├── SyntaxEditLowering.swift    // Optional tree-sitter declaration edits (gated on D5 decision)
├── EditTransaction.swift       // In-process transactional engine (replaces TS edit-backend): CRLF/BOM envelope, concrete splices,
│                               // seen-line enforcement, stale-snapshot rebase, compact diff, journaled atomic commits + recovery
└── WorkspaceEditLock.swift     // Cross-session file lock (flock / LockFileEx) acquired only around commit
```

### Key Properties of This Target Layout
- **Zero IPC, 1 disk read + 1 atomic write per edited file:** Replaces 4 IPC round-trips and 3 full-file reads with direct in-process snapshot/commit execution.
- **Single anchor format end-to-end:** `LineAnchors.swift` powers `read_file`, `apply_file_edits` resolution, post-edit `file.anchors`, and mismatch errors.
- **Crash-safe parity with `RuntimeSource/src/edit-backend/transaction.ts`:** Retains backup/journal crash recovery, `expectedDigest` TOCTOU re-verification, permission-mode preservation, and CRLF/BOM preservation.
- **Clean Phase 7 fixture strategy:** Mark F2 (uniform `57qk|code` `file.anchors`), F3 (`57|if`), F4 (`nearest_hint` on exact misses), F5 (cwd missing-file error), and F7 (batch size cap) as **documented intentional improvements** over the frozen Rust binary (or backport them to Rust first if strict byte-identical fixtures are required before Phase 7).

---

## 6. Action Checklist

- [ ] **Decision (add D19 to `yeet-swift/docs/PARITY_MATRIX.md`):** Approve replacing `src/edit.rs` + `RuntimeSource/src/edit-backend/` with an in-process Swift `EditTransaction` module instead of porting the Node/Bun edit daemon client.
- [ ] **Decision (tie into D5):** Decide whether the 5 tree-sitter declaration-edit variants stay in the always-on `apply_file_edits` schema or are trimmed/gated.
- [ ] **Spec updates (`docs/porting/spec/03-tools.md`, `06-shell-sandbox-mcp-web.md`):** Document findings F1–F11, unify post-edit `anchors` on `57qk|code`, specify the in-process transaction contract, and record intentional deltas vs the frozen Rust oracle.
- [ ] **Swift Phase 2 (Compactor):** Compact `apply_file_edits.patch` arguments by extracting touched paths and preserve `firstUnreadLine` on `read_file` results (F10).
- [ ] **Swift Phase 3 (File Tools):** Implement the modular layout in Section 5, incorporating fixes F2–F8, keeping every Swift file under 1,200 lines (D11), and adding targeted behavior tests for anchor parsing (`57|if`), self-anchored vs plain-line coverage, chained `replaceText`, crash-recovery rollback, and batch read caps.
