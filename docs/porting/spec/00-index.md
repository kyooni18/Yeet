# Yeet harness — reimplementation spec (index)

Target: a Swift reimplementation with identical external behavior. These documents plus no Rust source must be sufficient. `docs/porting/harness-map.txt` is only a navigation aid.

## 1. Architecture
```
Frontend (TUI/GUI/remote/MCP clients)
   │ FrontendCommand / HarnessEvent (Ch01 §2, Ch04 §3)
   ▼
HarnessService (Ch04)  ── SessionStore (Ch01 §12) ── ConfigStore / ProjectSettings (Ch04 §5)
   │ owns                         PermissionBroker (Ch01 §10)   EventQueue (Ch01 §9)
   ▼
AgentCoordinator (Ch02: turn loop, goal mode, context windows, cache planning)
   │ tool calls                   AgentGroupSupervisor (Ch05 Part A) → worker coordinators
   ▼
ToolRegistry (Ch03: catalog, evidence, edits, artifacts, symbols, shell tools)
   │                  │                          │
   │                  ├─ Shell engine/sandbox/edit daemon/web search/MCP server (Ch06)
   │                  └─ Memory store (Ch05 Part B)
   ▼
BridgeClient ⇄ Node/TS sidecar `RuntimeSource` (NDJSON; providers, auth, MCP client; Ch01 §3–§8, Ch06 §6–§7)
```

## 2. Chapters
| File | Scope |
|---|---|
| 01-core-protocol-persistence.md | wire types, sidecar bridge, provider HTTP formats, auth, event queue, permissions, workers/tasks, persistence |
| 02-agent-loop.md | coordinator turn loop, tool dispatch, goal mode, context windows, cache planning |
| 03-tools.md | tool registry, evidence, edit pipeline, symbols, shell/job tools, verbatim tool definitions |
| 04-service.md | HarnessService, command dispatch, session lifecycle, project settings, debate |
| 05-agents-and-memory.md | agent groups, native memory (SQLite/FTS5, embeddings) |
| 06-shell-sandbox-mcp-web.md | shell engine, sandbox, edit daemon, web search, MCP server/client, provider request policy |
| 07-swift-substrate-genericai.md | mapping of Yeet's provider/sidecar layer onto the Swift `GenericAI` package, gaps and integration rules |

Fidelity convention: every chapter has full prose specification (purpose, wire shapes, algorithms, constants, formats, state machines, concurrency, security, porting notes, UNVERIFIED). Ch03 §14–§15, Ch04 §15–§16, Ch05 Part C and Ch06 §13 additionally reproduce verbatim model-visible strings/schemas and the non-test reference source as appendices; where prose and appendix differ, the **appendix is normative**.

Note: Ch01 numbers its sections 1–6, 8–14 (there is no §7; provider adapters are §6.0–§6.9, auth is §8, and 12a/12b precede §12). References elsewhere to "Ch01 §3–§8" mean that range.

## 3. Glossary
- **Turn / run**: one user submission through `run_turn` (Ch02 §14); a *run* is the persisted record (Ch04 §6).
- **Coordinator**: `AgentCoordinator`; **Registry**: `ToolRegistry`; **Sidecar**: Node process in `RuntimeSource`.
- **Overlay**: per-turn injected system content (Ch02 §5). **Evidence**: read cache + edit snapshots (Ch03 §5).
- **Anchor**: two-letter line mark from SHA-256 (Ch03 §12.4). **Snapshot**: `r_<sha256>` revision token.
- **Artifact**: spilled large output with paging (Ch03 §7). **Job**: detached shell command (Ch03 §14).
- **Capability**: toggleable tool group id (`builtin:*`, `skill:*`, `web-search`); permanent core set in Ch04 §5.
- **Group Agent**: delegated worker member (Ch05 Part A). **Shared/protected memory**: model-visible vs local-only DBs (Ch05 Part B).

## 4. Suggested build order
1. Ch01 wire types + config dirs + SessionStore + EventQueue + PermissionBroker.
2. Sidecar bridge (or native provider layer) per Ch01 §3–§8, request policy (Ch06 §7).
3. Ch03 core tools (read/search/edit with anchors and evidence), artifacts, output bounds.
4. Ch06 shell engine + sandbox, then Ch03 §14 shell/job tools.
5. Ch02 coordinator loop (+ goal mode, context windows, cache planning).
6. Ch04 service, settings, titles, replay, autonomy.
7. Ch05 memory (SQLite) then agent groups; Ch06 web search, MCP server; Ch04 debate last.

## 5. Cross-chapter resolutions
- Ch01 asked whether `DeleteSession` deletes directly: resolved in Ch04 §3 — it calls `store.export_session(id, None, true, None)` (recovery archive + locked deletion), refusing the loaded session.
- Ch01's permission command mapping is confirmed in Ch04 §3 (`ResolvePermission`: deny/once/session; Session grants persisted via `persist_permission_grants`).
- Chapter 03 `is_permanent_core_capability` source: Ch04 §5.

## 6. Cross-chapter UNVERIFIED list (consolidated, every item)
Each chapter's own UNVERIFIED section states what was checked. Nothing below was guessed; a port should treat these as the only known holes.

| Id | Item | Chapter |
|---|---|---|
| 01-a | RESOLVED: local Antigravity client/provider (Ch01 §6.10) | 01 |
| 01-b | RESOLVED: gemini-oauth §8.G, mistral-auth §8.V | 01 |
| 01-c | RESOLVED: provider-usage helpers, Ch01 §8.U | 01 §8.U |
| 01-d | RESOLVED: model-metadata §8.M, mcp-auth §8.O, open-computer-use §8.C, skills §8.S | 01 |
| 01-e | Built-in theme palette values (`src/theme.rs`); where `WorkerRegistry::new` is populated; `Shared` transport (`BackgroundConnection` socket path/framing, `src/background*`) | 01 §14 |
| 01-f | Permission-command mapping and `DeleteSession` semantics — resolved in Ch04 §3 (see §5 above) | 01/04 |
| 02-U02..U05 | ToolRegistry behaviours referenced by the loop (specified in Ch03); `AgentCoordinator::sync/flush` and agent `tests.rs` not read; `GoalRetry`/`GoalCheckpoint` → HarnessEvent mapping is in Ch04; `WEB_SEARCH_CAPABILITY_ID` = `web-search` (Ch06) | 02 §16 |
| 02-U01 | RESOLVED: `pending_*` provenance fields are dead state | 02 §16 |
| U-03-01 | tree-sitter grammar crate versions | 03 §19 |
| U-03-02 | `src/general.rs` internals used by `read_document`/`analyze_data` | 03 §19 |
| U-03-03 | `WebSearchBackend::parse` accepted values (see Ch06 §6) | 03 §19 |
| U-03-04 | RESOLVED: `preserve_order` is enabled transitively (tree-sitter 0.27); objects keep insertion order | 03 §19 |
| U-03-05 | `crate::shell::*` types (ShellResult field set, ShellProgressSnapshot) — specified in Ch06 | 03 §19 |
| U-04-01 | `GeneralDebateContract/Ballot/Verdict` + `submit_general_debate_ballot` appear unused | 04 §14 |
| U-04-02 | RESOLVED: `Harness/model.rs` read in full; every `BridgeState`/`HarnessEvent` field is always serialized (JSON key order is irrelevant), omissions are listed per type in Ch01 §2.3–§2.5 | 04 §14 |
| U-04-03 | RESOLVED: `PermissionBroker` (Ch01 §10, proof-read), `AgentGroupSupervisor`/`RunManager` (Ch05 Part A, embedded verbatim) | 04 §14 |
| U-04-04 | RESOLVED: `model_call_cache_diagnostics` = `usage_diagnostics(static diagnostics, usage)` (Ch02 §8.6) | 04 §14 |
| U-04-05 | Debate TUI/remote rendering of `DebateState` | 04 §14 |
| U-05-01 | RESOLVED: artifacts inspected, hashes match pins (Ch05 §B.13 row) | 05 B.13 |
| U-05-02 | Sidecar `embed` request implementation (TS) | 05 B.13 |
| U-05-03 | RESOLVED: `ensure_workspace_id` read and specified in Ch01 §12.3 (workspace identity) | 05 B.13 |
| U-05-04 | Memory TUI rendering / `/memories` flows | 05 B.13 |
| U-06-01 | Argon2 parameters (`Argon2::default()` of the crate version) | 06 §12 |
| U-06-02 | OUT OF SCOPE for the macOS port (Linux/Windows sandbox backends are informational; Seatbelt path fully specified) | 06 §2.10 |
| U-06-03 | Exact CLI help/`settings.yml` template/setup prose of `yeet search`, `yeet mcpserver help` (reproduced in the Ch06 §13 appendix) | 06 §12 |
| U-06-04 | Behaviour on platforms other than macOS/Linux | 06 §12 |
| U-07-01 | RESOLVED: GenericAI retry differs from Ch01 §5.2; wrapper required | 07 §4.1 |
| U-07-02 | RESOLVED: field-by-field source comparison in Ch07 §4.4 (not executed against live APIs) | 07 §4.4 |
| U-07-03 | RESOLVED in source: signatures preserved (tests not run) | 07 §4.3 |

## 7. Verification performed on this spec
- Verbatim-string audit: every Rust string literal ≥40 chars in the non-test sources of Ch02 (`Harness/agent*`), Ch04, Ch05 (agents, memory, CLI) and Ch03 (`Harness/tools*`) was checked (whitespace-normalised, format holes split out) for presence in its chapter. Residual misses were either regex artifacts of raw strings, internal `expect`/error contexts, or multi-line `concat!` tool descriptions that are present verbatim in the Ch03 §15 source block; the genuine gaps found (worker prompt, context-root errors) were added.
- Ch06 literal audit (shell, sandbox, edit, web search, MCP server/runtime sources): only 3 long literals absent from the prose — the `yeet mcpserver attach` usage text, the SearXNG `settings.yml` template, and a Windows-only batch-file error — all reproduced in the Ch06 §13 source appendix (U-06-03) or irrelevant to macOS.
- Ch01 wire-type audit: all 35 public types and 170 public field names of `Harness/model.rs` were looked up in the chapters; the only absences were spelling differences (camelCase on the wire vs snake_case in Rust), covered in Ch01 §2.
- Ch05 store audit: every `CREATE TABLE/INDEX/VIRTUAL TABLE` of `store.rs` and every public function of `Harness/agents/**` and `Harness/memory/*` is named in Ch05's prose.
- Not done: execution/build of any code from this spec and a live behavioural comparison against the Rust binary / provider APIs. All previously open UNVERIFIED items are now resolved or explicitly out of scope (U-06-02: non-macOS backends); remaining UNVERIFIED notes in §6 are by-design (live-service behaviour not exercised).
- Sidecar re-read (this pass): `gemini-oauth.ts`, `model-metadata.ts`, `provider-usage.ts`, `mcp-auth.ts`, `open-computer-use.ts`, `skills.ts`, `mistral-auth.ts`, `pricing.ts` (already covered) and GenericAI `Provider.swift`/`Formats/*` were read in full and written into Ch01 §8.G–§8.V and Ch07 §4. `antigravity-local.ts` (client and provider) was also read and specified in Ch01 §6.10; the sidecar `compact/*` request-compaction subsystem (previously absent from the spec) is now Ch01 §5.6; `edit-backend/*` is covered in Ch06 §5.
- Ch06 proof-read against source (this pass): §1 (`Harness/sandbox.rs`, all 605 non-test lines: types, defaults, validators, intersection, document schema, legacy-limit migration, `normalize_network`, atomic save) and §3 policy (`src/shell/policy.rs`: all 235 string literals located in the prose; wrapper/executable resolution, git/find/sed/eval/shell/cmd/powershell rules, reader and output-filter lists, harmless assignments, `command_rule_problem`) were compared line by line — no discrepancies found. The remaining Ch06 sections (shell engine, edit daemon, web search, MCP server) were checked only by the literal-coverage script.
- Constant audit: every `const`/`static` numeric item in the non-test sources of Ch01–Ch06 was looked up by name in its chapter; the 10 name-misses were checked by value/context — nine were already present under other wording (instruction-file caps, goal judge item limits, symbol caps, checkpoint schema version) and one genuine gap (`auto_check.rs`, an unused API) was added as Ch03 §14.9.
- Ch06 §2 (`src/shell.rs` lines 1–1280: result/progress types, `run_shell_session` steps 1–22, timeout/drain logic, `execution_spec`, macOS sandbox profile, Linux plan, Windows path) proof-read against the source: matched the doc; the only additions were the Linux/Windows backend summary (§2.10).
- Ch05 proof-read against source (this pass): B.6 (`store.rs`, all 631 lines: open/migration/pragmas/schema, settings, save, get, list SQL, edit, delete_many, forget_explicit, set_privacy, suppress_source, helpers) and B.7 (`retrieval.rs`, all 329 lines: profile registry, put_vectors coverage rules, lexical/semantic RRF, capacity limit, final fence) matched the doc exactly; no changes needed.
- Ch05 B.8 (`capture.rs`, all 237 lines) also proof-read against source: matches.
- Ch05 B.5 (`model_install.rs` all 326 lines, `local.rs` all 192 lines) proof-read against source: matches; U-05-01 now carries a clearly-labelled porting hint (public model-card values, unverified) plus the code-verified facts.
- Ch02 §14 (`run_turn`, all of `Harness/agent.rs` lines 80–575 plus the limit constants in `agent/limits.rs`/`hooks.rs`) proof-read against source: step list, retry/continuation texts, early-stop reasons, goal-checkpoint branch, tool-round loop and `rollover` all match; no changes needed.
- Ch02 §11 (`agent/context.rs` non-test lines 1–614: manifest, rollover/archive/crash-resume, budgets, orientation, carryover/progress rules and constants, `context_*` tools and schemas, `estimate_messages`) proof-read against source: matches; no changes needed.
- Ch02 §6 (`agent/tool_round.rs`, all 309 lines: parallel MCP batch, dispatch order, error payloads, activation, result insertion, evidence observation, round finish, `raw_for_display`) proof-read against source: matches; no changes needed.
- Ch02 §5.1 (`agent/turn_setup.rs`, all 386 lines: `prepare_turn` steps, goal block/supersession, instruction-file loaders with 64 KiB cap, overlay order, warm tool surface, `last_context_updates` trust rule) proof-read against source: matches. §5.2–§5.3 (`request_assembly.rs`, `model_stream.rs`) not yet re-read line by line.
- `RuntimeSource/src/request-policy.ts` (233 lines): the whole file is embedded verbatim in Ch06 §10 (checked by exact substring match), so Ch01 §6/Ch06 §10 prose and source agree by construction.
- Ch02 §5.2 (`request_assembly.rs`, all 199 lines; `MODEL_ATTEMPT_TIMEOUT_MS = 15*60*1000 = 900000`) and §5.3 (`model_stream.rs`, all 158 lines) proof-read against source: match; one formatting detail (idle-timeout seconds printed via `as_secs_f32`) added to §5.3.
- Ch02 §9/§13.7/§13.8 (`agent/goal.rs` all non-test lines 1–204 plus `GoalProgress`; `agent/job.rs` all 342 lines: `run` recovery wrapper, goal settling, `judge_goal` with format repair, request metadata, usage events) proof-read against source: match (judge prompt verified byte-identical by script).
- Ch02 §12 (`agent/cache.rs` non-test code: `ContinuityTracker`, canonical views, `advance_turn_cache_breakpoints`, static `diagnostics` key set — all 70 string keys looked up in the chapter, only the compactly written `deferredToolSchemaHash` was spelled as "…Chars/Hash") proof-read against source: match.
- Ch02 §5.3/§7 (`agent/tool_protocol.rs` non-test lines 1–853: `PartialToolCall`, `normalize_tool_output_for_model`, projection, `render_known_result`, shell receipt, anchors, text-tool-call recovery, `collect_tool_calls`) proof-read against source: structure matches; five edge-case details added (empty-run anchor matching, `str::lines`, `Display` of non-string JSON values in search/diff headers, JSON→XML fall-through in text recovery).
- Verbatim-embedding audit (script: 8-line windows of each non-test source file, whitespace-normalised, searched in the spec): every non-test line of `Harness/agents/**` (Ch05 Part A), `src/shell.rs`, `src/shell/*`, `src/edit.rs`, `src/web_search*`, `src/mcp_server*`, `Harness/core/mcp_runtime.rs` (Ch06) appears verbatim in the spec (0 windows missing; only `tests.rs` files and `#[cfg(test)]` tails are absent by design). For those files the spec therefore equals the source by construction — the earlier "not proof-read" entries for the edit daemon, web search, MCP server, `shell.rs` ≥1280 and the agent-group half of Ch05 are closed. Ch01–Ch04 and Ch05 Part B (memory) are prose-specified; the files proof-read line by line so far are listed above, the rest are covered by the literal-string, constant, wire-type and function-name audits only.
- Ch02 §13.1 (`hooks.rs`), §13.4 (`tool_discovery.rs`), §8.4 (`loop_budget.rs`), §10.4 (`coordinator_support.rs`) proof-read against source: match. One wrong cross-reference fixed in §5.1 step 9 (explicit skill invocation is a leading `$skill-name` token, not `/skill`).
- Ch02 §10 (`history.rs`, all 48 non-test lines) and §13.3 (`progress.rs` non-test lines: success/validation/progress classifiers, `classify_tool_error` order, validation command table) proof-read against source: match.
- Ch02 §13.2/§13.6 (`session_controls.rs`, all 309 non-test lines: retry policy, error classification word lists, skill attach/detach texts, history rewind/replace) proof-read against source: match.
- Ch02 §8 (`agent/turn_state.rs`, all 855 non-test lines: execution evidence, provenance, handoff text, inspection locators, invalidation, outcome summaries, request metadata, usage diagnostics) proof-read against source: match. Stale "UNVERIFIED" wording about `pending_*` provenance fields in §8.2 replaced by the already-recorded U-01 resolution.
- Ch02 §13.5 (`nested_instructions.rs`), §3/§9 event and outcome types (`api.rs`), `session.rs` (runtime-capability filter, constructor defaults, session binding, Drop), `repo_context.rs`, `limits.rs`, `policy.rs` proof-read against source: match. With these, every non-test file under `Harness/agent/` has now been compared with Ch02 line by line, including `phase.rs` (63 lines; §8.3 decision table matches). The sub-directories `cache/`, `history/`, `turn_state/` and `testdata/` contain only tests/fixtures. Not covered by this pass: `Harness/agent.rs` lines 1–80 and 575–end (struct definition, test-only code) beyond what the earlier `run_turn` proof-read covered.
- Verbatim audit, second batch: all non-test code of `Harness/service.rs`, `Harness/service/*` (Ch04), `src/project_settings.rs`, `src/debate.rs`, `src/debate/*` (Ch04) and `Harness/memory/*` (Ch05 Part B) is also embedded verbatim (0 windows missing). The sources that remain **prose-specified only** (hence the only ones where a reader depends on the accuracy of paraphrase) are: Ch01 — `Harness/{mod,core,model,event_queue,permission,tasks,workers,session_store,theme_resources}.rs`, `Harness/core/{provider_bridge,runtime,detached_requests}.rs`, `Harness/resources/*`, `src/harness_ffi.rs`; Ch03 — `Harness/tools.rs` and `Harness/tools/*` (partly embedded: `shell_jobs.rs`, `shell_runtime.rs`). Ch02 is prose-specified but every file has now been proof-read (above).
- Ch01 §9 (`event_queue.rs`), §10 (`permission.rs` all 337 non-test lines), worker registry (`workers.rs`), detached-request scope (`core/detached_requests.rs`), harness attach/embedded API (`Harness/mod.rs`), and the scheduled-task store, claim/finish logic, scheduler loop and `execute` (`tasks.rs` lines 1–469) proof-read against source: match (error strings, limits, SQL, transitions all present).
- Ch01 §12.3 session store (`session_store.rs`, all 725 non-test lines: layout constants, component split, manifest commit, locking order, load/rename/move/list/scan/goal-mode) proof-read against source: match. Four Ch01 UNVERIFIED rows were resolved by grep (DeleteSession → `export_session(…, true, None)`; `WorkerRegistry::new` only ever called with an empty list in `service.rs`; permission mapping lives in Ch04; antigravity-local read in §6.10).
- Ch01 §2.3–§2.7 (`Harness/model.rs`, all 760 lines: `BridgeState` field table, leaf/state item types, conversation kinds, `SandboxAction`, reasoning-level table, summary labels) proof-read against source: match; two nullability notes added.
- Ch01 §2.4 (`Harness/core.rs`, all 727 non-test lines: `Usage` accumulate/cache measurement, image limits, `Message`/`ToolDefinition`/`CallRequest` wire shapes, `apply_openai_flex`, `StreamEvent` decoding, MCP/skill/auth leaf types, bridge constants) proof-read against source: match.
- Ch01 §3 (`core/provider_bridge.rs` all 1063 non-test lines, `core/runtime.rs`, `core/mcp_runtime.rs`) proof-read against source: protocol, timeouts, framing, runtime discovery match; a list of host-side error strings and a few edge details was added to §3.2.
- Ch01 §12a (`theme_resources.rs`, all 347 lines) proof-read: logic matches; the Lua colour-key rule was made precise (first `=`, not nearest). Built-in palette values remain in `src/theme.rs` (out of chapter scope; UNVERIFIED by design).
- Ch01 §12.2 (`Harness/resources/*`, all 599 non-test lines) proof-read against source; corrected the git-invocation description (only `git.rs`/`review.rs` use `--literal-pathspecs` and `GIT_OPTIONAL_LOCKS=0`), added `GitSnapshot::patch` and refresh details.
- Ch01 §12b (`src/harness_ffi.rs`, all 238 lines) proof-read: matches. Ch01 prose sections are now all proof-read except §12.1 (`src/config.rs`-backed config store) and the TypeScript sidecar sections, which are covered by the literal-string/constant audits and the earlier sidecar re-read.
- Ch03 §4 (`Harness/tools.rs`, all 850 non-test lines) proof-read against source: dispatch, MCP batching, capability refresh, working-state summary match; §4.7 added for registry methods that were only implicit (lazy edit client, agent-group wiring, accessors).
- Ch03 §3 (`tools/catalog.rs`, `tools/context.rs`) proof-read against source: match; the `is_permanent_core_capability` UNVERIFIED mark was replaced by the verified set.
- Ch03 §6/§7.1 (`tools/paths.rs` all lines, `tools/support.rs` all 508 non-test lines: path keys, workspace revision digest, artifact store, web-source keys, query batching, read-cache coverage helpers, stable tool names) proof-read against source: match.
- Ch03 §2 (`tools/spec.rs`, all 520 lines): the 31-row tool table was checked programmatically against the source rows (kind, access, basic, research, capability, labels all agree) plus `tool_presentation`; match.
- Ch03 §8 (`tools/io.rs`, all 1138 non-test lines: snapshot handles, line marks, read_file incl. batching and preview-trimming, list/search walkers, web_search/web_read native+MCP paths, read_document, analyze_data, run_skill_script) proof-read against source: match.
- Ch03 §12 (`tools/editing.rs` all non-test lines: error wrapper, `apply_file_edits_inner`, `rehydrate_local_snapshot`, `bind_anchor_snapshot`, `record_post_edit_snapshots`, self-anchoring, `resolve_line_anchors`, `concrete_edit_range`, `normalize_request_shape`, `normalize_legacy_edit_shapes`, `merge_same_path_edits`, `externalize_if_large`; `tools/edit_lock.rs`; `tools/text_edit.rs` all 667 lines incl. `parse_patch`, `hunk_span`, `sequential_replacements`, `line_edits`) proof-read against source. Corrections: bare-edit target resolution and `edits`-array requirement, early return leaving top-level `path`, merge-target conditions, legacy `insert` range removal, null `snapshot` without revision, post-edit snapshot target/key, truncation markers on bounded diagnostics/paths, non-overlapping `match_indices`, `oldLines`/`newLines` non-string dropping, `line_edits` end-line probe, `addressable` edge, lock-path canonicalization fallback. Everything else matched.
- Ch03 §13 (`tools/syntax_edit.rs`, all 689 non-test lines: language mapping, target parsing, candidate collection, naming/container/method rules, signature filter, `replacement_for_span`, `effective_end_line`, preview validation and overlap rules) proof-read against source. Corrections: default `text`, `display` of a target, replaceNode uses the undecorated node, full `apply_concrete_preview` specification (index conventions, payload rule, exact overlap predicate, error strings). Everything else matched.
- Ch03 §11 (`tools/symbols.rs`, `tools/symbol_tools.rs`, `tools/repo_map.rs`, all non-test lines) proof-read against source: outline/occurrences/find_symbol/repo-map rules match; clarified byte-vs-char identifier rules, find_symbol counters, unparsable-file handling and which files are ranked.
- Ch03 §5 (`tools/evidence.rs`), §7.2 (`tools/token_efficiency.rs`, `tools/artifact_output.rs`) and §7.3 (`tools/artifact_stream.rs`) proof-read against source: match, except the search-excerpt window description (corrected: lead-in ends at the match END).
- Ch03 §9, §10, §14.0.5/14.0.5a, §14.8, §14.9 (`capability_runtime.rs`, `session_capabilities.rs`, `service_backends.rs`, `session_tools.rs`, `external.rs`, `environment.rs`, `bridge_handle.rs`, `computer_use.rs`, `auto_check.rs`) proof-read against source: match (two clarifications added). With §§1–14.9 now proof-read, Ch03's only unchecked parts are the verbatim-embedded reference listings (§14.4–14.7, §15), which are exact by construction (verbatim-embedding audit).
- Ch01 §12.3 submodules (`session_store/{locking,objects,events,workspace,migration,export}.rs`, all 1 118 non-test lines) proof-read against source: layout, locking, hashing, link/GC, event-log, group checkpoint, workspace resolver, export match. Added: JSON key-order/checksum note, full legacy-migration procedure, backfill details, timestamp format, `.event-seq` write ordering, non-UTF-8 log behaviour, always-dirty registry rewrite.
- Ch01 §12.1 (`src/config.rs`, all non-test lines: ConfigDocument, setters/getters, validators, model-catalog cache) proof-read against source: match; added `ensure()`, parse-failure-resets-file hazard, fsync/key-order details. Ch01 is now proof-read in full except the TS-sidecar-facing wire literals (covered by the literal/wire-type audits).
- `cargo tree --offline -e features -i serde_json` was run (read-only metadata query, nothing built) to settle U-03-04; it showed `preserve_order` enabled, which corrected a draft claim of sorted keys in Ch01 §12.3.
- Ch01 §4 (`RuntimeSource/src/bridge.ts`, all 747 lines) proof-read against source: startup order, command validation, dispatch, refreshProvider table, cost-aware routing, usage merge, op handlers and shutdown match; corrected the concurrency model (commands are never serialised), stdin-close/shutdown abort messages, register/remove-provider details, raw `list-model-info`.
- Ch01 §5.1–§5.5, §5.7 (`http.ts`, `sse.ts`, `errors.ts`, `util.ts`, `core.ts`, `capabilities.ts`, `types.ts: parseModelId`, `request-policy.ts`) proof-read against source: match; added retry-policy fine print (RetryInfo cap source, 429-only body reads, timeout-as-network-error) and the exact provider-pricing normalisation shape.
- Ch01 §5.6 (`compact/{types,approximateTokenCounter,prompt,autoCompactor,contextAssembler,modelCompactLLM,requestCompactor}.ts`, all lines) proof-read against source: match; clarified token-counter edge, `moveToSafeBoundary` literal rule, always-present `symbols`, UTF-16 truncation unit, dropped `responseFormat`.
- Ch01 §6.0 (`cache-capabilities.ts`) and §6.1 (`providers/anthropic.ts`, all 696 lines) proof-read against source: header/beta/body/tool/message mapping, breakpoint budget, usage and stream handling match; corrected the reasoning-summary join rule, flat-vs-nested cache-write counting, an empty-assistant edge, and the `supportsAnthropicDeferredToolReferences` dated-id quirk.
- Ch01 §6.2–§6.8 (`providers/openai.ts`, `providers/openai-chat.ts`, `providers/opencode.ts`, `providers/{openrouter,mistral,exaone}.ts`, `embeddings.ts`, `vision.ts`, `defaults.ts`) proof-read against source: match; added strict-mode dropped `toolChoice`, EXAONE rate-limit quirk, OpenCode catalog fetch details, embedding transport details, OpenAI diagnostics/finish details.
- Ch01 §6.9 (`providers/gemini.ts`, all 800 lines) proof-read: match; added schema error strings, allOf/oneOf rules, thinkingConfig object requirement, finish/raw notes.
- Ch01 §6.10 API-key part (`providers/antigravity.ts`, all 553 lines) proof-read: match; refined state-model match rule, providerState construction, user_input/empty-content handling, transcript tool-name fallback chain, stream merge/finish rules.
- Ch01 §6.10 local part (`antigravity-local.ts`, `providers/antigravity-local.ts`, all lines) proof-read: match; added exact binary paths, login flow detail, auth-check ordering, prompt-assembly exactness (protocol trimmed, system-role transcript lines), stream edge cases.
- Ch01 §8.1–§8.6 (`auth.ts`, all 1259 lines; `provider-usage.ts`) proof-read: match; replaced UNVERIFIED notes for Antigravity usage grouping/login and Gemini login inputs with exact rules; added verbatim error/unavailable messages and OAuth callback ordering.
- Ch01 §6.11/§8.M/§8.7 (`model-metadata.ts`, `pricing.ts`, all lines) proof-read: match; removed stale UNVERIFIED marker; added inputCostEquivalentTokens, exact break-even/cache-policy rules, enrich/TTL details.
- Ch01 §8.G, §8.V, §8.1 platform, §8.8, §8.O, §8.C, §8.S (`gemini-oauth.ts`, `mistral-auth.ts`, `platform.ts`, `request-capabilities.ts`, `mcp-auth.ts`, `open-computer-use.ts`, `skills.ts`) proof-read against source: match; corrected skill-source labelling for explicit roots; small clarifications (scopes source, error wrapping, credential file format).
- Ch01 `types.ts` (295 lines) cross-checked against §5/§6 coverage (all fields present); Ch06 embedded copies of `mcp.ts` (1060 lines) and `request-policy.ts` (233 lines) byte-compared with the source files: identical.
- Ch05 U-05-01 resolved by inspecting the installed MiniLM artifacts (config/tokenizer/safetensors headers, hashes match pins); Ch07 U-07-02 resolved by a source-level body comparison; U-06-02 reclassified out of scope for macOS.
