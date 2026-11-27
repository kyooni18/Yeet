# Yeet to Swift core: Phase 0 parity matrix

- Status: Phase 0 (inventory) complete. Stop point: awaiting scope approval. No Phase 1 work has started.
- Column rules (computed by the generator from each file): lines = lines in the file; pub_items = lines starting with a `pub` visibility modifier at any indent (includes `pub use`, fields and variants); tests = `#[test]` and `#[tokio::test]`; crates = a textual `name::` match, `extern crate name`, or (serde only) `#[serde(`. The crate rule can miss macro-only uses and can match a local module with the same name, so crate counts are approximate.
- Date: 2026-11-27
- Rust source: branch `yeet-swift-rewrite` at `3b02402a`. Rust tree changed since HEAD: yes (7 paths).
- Generator: `yeet-swift/tools/gen_parity_matrix.py`. Inputs: `yeet-swift/docs/parity/inventory.tsv` and `files.txt`. Every count below is computed by the generator. Re-run after the Rust tree or the inventory changes.

## 1. Legend

| Class | Meaning |
|---|---|
| PORT | Behavior re-implemented in Swift (YeetCore or YeetTUI state). Must be fixture-verified against the Rust binary. |
| REPLACE | Feature kept but implemented differently: C TUI core, Swift layout feeding C drawing, or a C shim over an OS API. |
| DROP | Not ported. Re-export shims only; the generator checks each one is a shim. |
| DECIDE | Blocked on a decision D# (section 3). Needs user approval before the row can be scheduled. |

Phases:

- **P1**: Core foundation: CLI, config, paths, platform, JSON, sandbox policy
- **P2**: Harness: agent loop, providers, session store, memory, tasks
- **P3**: Built-in tools: files/edit, shell, web, symbols, documents
- **P4**: C TUI core and bridge
- **P5**: Swift TUI state and views
- **P6**: Remote, MCP, daemon, scheduler, agent groups, debate
- **P7**: Parity fixtures diffed against the Rust binary

## 2. Scope summary

- In-scope Rust files: **324** (`src/` 70, `Harness/` 148, `UI/` 43, `Platforms/` 63). Per-file list in section 13.
- In-scope lines (total, including tests): **121,748**. Rust `#[test]` functions in scope: **607**.
- Row classes: PORT 242, REPLACE 43, DROP 6, DECIDE 33. Unclassified rows: 0 (the generator aborts otherwise).
- Rows blocked on a decision (DECIDE): **33**. These resolve when D1 to D19 are answered.
- Files over 1,200 total lines: 17. Files without a `//!` module doc in their first 80 lines: 67. `docs/CODEBASE.md` requires one on every module.
- `Platforms/mod.rs` was missing from the first listing. `src/lib.rs` compiles it through `#[path]`, so it was added to `inventory.tsv` and `files.txt` in this phase. The generator checks that every `#[path]` module is in the inventory.

### 2.1 By area

| Area | Files | Lines | #[test] | PORT | REPLACE | DROP | DECIDE |
|---|---:|---:|---:|---:|---:|---:|---:|
| src | 25 | 17,370 | 76 | 9 | 5 | 3 | 8 |
| src/remote | 10 | 4,918 | 17 | 3 | 1 | 0 | 6 |
| src/mcp_server | 8 | 4,852 | 10 | 4 | 0 | 0 | 4 |
| src/shell | 5 | 2,440 | 23 | 0 | 0 | 0 | 5 |
| src/background | 8 | 2,023 | 15 | 8 | 0 | 0 | 0 |
| src/cli | 2 | 1,306 | 0 | 2 | 0 | 0 | 0 |
| src/web_search | 3 | 971 | 1 | 1 | 0 | 0 | 2 |
| src/debate | 5 | 2,240 | 9 | 5 | 0 | 0 | 0 |
| src/workbench | 4 | 207 | 2 | 1 | 0 | 3 | 0 |
| Harness/(top level) | 13 | 7,560 | 29 | 13 | 0 | 0 | 0 |
| Harness/agent | 29 | 10,120 | 102 | 29 | 0 | 0 | 0 |
| Harness/agents | 27 | 4,112 | 20 | 27 | 0 | 0 | 0 |
| Harness/core | 4 | 1,301 | 1 | 1 | 0 | 0 | 3 |
| Harness/memory | 12 | 2,934 | 9 | 10 | 0 | 0 | 2 |
| Harness/resources | 5 | 619 | 1 | 5 | 0 | 0 | 0 |
| Harness/service | 21 | 6,960 | 18 | 21 | 0 | 0 | 0 |
| Harness/session_store | 6 | 1,118 | 0 | 6 | 0 | 0 | 0 |
| Harness/tools | 31 | 12,517 | 58 | 28 | 0 | 0 | 3 |
| UI | 43 | 12,212 | 58 | 43 | 0 | 0 | 0 |
| Platforms/(top level) | 1 | 2 | 0 | 0 | 1 | 0 | 0 |
| Platforms/tui | 62 | 25,966 | 158 | 26 | 36 | 0 | 0 |
| **Total** | **324** | **121,748** | **607** | 242 | 43 | 6 | 33 |

### 2.2 By phase

| Phase | Files | Lines | Scope |
|---|---:|---:|---|
| P1 | 7 | 3,697 | Core foundation: CLI, config, paths, platform, JSON, sandbox policy |
| P2 | 98 | 33,327 | Harness: agent loop, providers, session store, memory, tasks |
| P3 | 32 | 17,839 | Built-in tools: files/edit, shell, web, symbols, documents |
| P4 | 5 | 1,155 | C TUI core and bridge |
| P5 | 105 | 38,086 | Swift TUI state and views |
| P6 | 66 | 25,723 | Remote, MCP, daemon, scheduler, agent groups, debate |
| P7 | 0 | 0 | Parity fixtures diffed against the Rust binary |

Files classed DECIDE or DROP are not counted in a phase. Phase P7 is fixture work, not a file set.

## 3. Decisions needing sign-off

Each decision lists the context (computed from the inventory and the repository) and a recommendation. Approval status is recorded under each decision. Phase 1 starts only after the scope is approved.

### D1. Provider layer: keep the Node sidecar or port providers to Swift

- Context: `Harness/core/provider_bridge.rs` bridges to `RuntimeSource/` (TypeScript: 115 files, 16,414 lines, excluding dist and node_modules). `RuntimeSource/yeet-runtime` is the bundled binary (Mach-O 64-bit arm64). `YEET_RUNTIME=node` forces Node through `node_executable()` in `Harness/core/runtime.rs`.
- Recommendation: Port providers to Swift on top of GenericAI. Keep `RuntimeSource` as a fixture oracle only. Ask for the list of sidecar-only behaviors to drop explicitly.

### D2. HTTP and WebSocket stack for remote server, MCP HTTP and embedded web assets

- Context: Crates in scope: axum `src/remote.rs`, `src/remote/embedded.rs`, `src/remote/server.rs`, `src/remote/websocket.rs`; tokio `src/remote/embedded.rs`, `src/remote/server.rs`, `src/remote/ui_host.rs`, `src/remote/websocket.rs`, `src/remote/websocket/socket.rs` (+1 more); socket2 `src/mcp_server/http.rs`. `build.rs` (out of scope) embeds the web dist only when `YEET_EXPERIMENTAL_WEBUI` is `1` and has no HTTP crate. Swift has no stock equivalent of axum.
- Recommendation: SwiftNIO with NIO WebSocket on all three OSes. Verify a Windows build in Phase 1 before depending on it.

### D3. Local embeddings and model download

- Context: candle: `Harness/memory/local.rs`; tokenizers: `Harness/memory/local.rs`. `Harness/memory/model_install.rs` downloads model files (ureq: `Harness/memory/model_install.rs`, `src/mcp_server/auth.rs`, `src/update.rs`, `src/web_search.rs`).
- Recommendation: Ship cloud embeddings only in Phase 2. Defer local embeddings. Any model download needs per-download user approval.

### D4. Document readers and archive formats

- Context: calamine: `src/general.rs`; pdf_extract: `src/general.rs`; csv: `src/general.rs`; quick_xml: `src/general.rs`; zip: `src/general.rs`, `src/update.rs`; tar: `Harness/session_store/export.rs`, `src/update.rs`; flate2: `src/update.rs`. Calamine and pdf-extract have no Swift library identified (section 4).
- Recommendation: Defer until Phase 3 tool-level parity requires them. Then pick: C libraries or drop the format. Needs approval.

### D5. tree-sitter: where it is used and whether it returns

- Context: tree-sitter grammars in Cargo.toml: 8 (bash, c, cpp, javascript, python, rust, swift, typescript). Importers: tree_sitter `Harness/tools/symbols.rs`, `Harness/tools/syntax_edit.rs`, `src/shell/parse.rs`; tree_sitter_bash `src/shell/parse.rs`. `ShellPolicy.swift`'s header says it replaces tree-sitter-bash with a hand-written tokenizer. `Symbols.swift`'s header says Yeet uses tree-sitter for Rust, TypeScript and JavaScript only; YeetCore uses a language-table lexer. Those are not equivalent.
- Recommendation: Vendor the tree-sitter C runtime and C grammars in a SwiftPM C target. Exclude tree-sitter-cpp unless the locked version stays C-only (section 6). Keep the hand shell tokenizer only if fixtures show identical allow and deny results on the Rust corpus. Signed off on 2026-11-27 with the recommended defaults for the two file-tools sub-decisions. F6: keep the five tree-sitter declaration edit kinds in the always-on tool schema (adopted for Phase 3 parity, with schema tokens measured in Phase 7); the alternative was to move them behind a capability. F11: share one language table between semantic edits and outline/find_symbol (adopted; it adds py, c, cpp and swift to symbol lookup as a Phase 7 fixture delta); the alternative was to keep semantic edits limited to Rust, TypeScript and JavaScript.

### D6. Per-OS sandbox enforcement

- Context: Seatbelt (`sandbox-exec`) call sites in Rust: `src/shell.rs`. In YeetCore: `Sources/YeetCore/Platform.swift`, `Sources/YeetCore/ShellJobs.swift`. Linux nono: `src/cli.rs`, `src/shell.rs`. Windows io_harness: `src/shell.rs`. YeetCore's `Tools.swift` defaults `sandboxShell` to true, and `sandboxShell = false` runs shell commands with no isolation (the error text in `ShellJobs.swift` says so). `Platform.swift` says Seatbelt is the only shell sandbox YeetCore implements.
- Recommendation: C shims for Landlock and AppContainer. Fail closed on every OS: when a sandbox cannot be applied, refuse the command. Decide whether the `sandboxShell = false` opt-out survives in the Swift port; check its Rust behavior by fixture before keeping it. Re-verify the Seatbelt profile on each macOS version in CI.

### D7. Windows shell jobs and process control

- Context: `ShellProcess.swift` refuses shell jobs on Windows. Rust files using the windows crate: none; using libc: `Harness/tools/shell_jobs.rs`, `Platforms/tui/runtime.rs`, `src/mcp_server.rs`, `src/platform.rs`, `src/remote/lifecycle_tests.rs` (+3 more).
- Recommendation: Phase 3 ships Windows with shell tools refused and an explicit error. Add Job Object support later as its own approved change.

### D8. native/ host and harness_ffi.rs

- Context: `native/` is a Tauri 2 host (`native/src-tauri/Cargo.toml` exists). `src/harness_ffi.rs` first //! line: "C ABI for embedding the frontend-neutral Yeet harness in native hosts.".
- Recommendation: Out of scope. Drop `src/harness_ffi.rs` and `native/` from the Swift core unless you say otherwise.

### D9. GenericAI vendoring and the Swift toolchain

- Context: YeetCore's `Package.swift` declares swift-tools-version 6.0 and depends on `../GenericAI`. GenericAI declares swift-tools-version 6.4. `yeet-swift/` must be self-contained.
- Recommendation: Vendor GenericAI under yeet-swift/Packages/ (planned; not yet created) at a pinned commit. Require Swift 6.4 on every CI runner. Record the pin in this document.

### D10. Authority conflict in AGENTS.md and docs/CODEBASE.md

- Context: AGENTS.md line 9 reads "Primary frontend: `frontend/react-native` (React Native / Expo). The native desktop app lives in `native/` (Tauri 2 host embedding the Yeet gateway in-process). It is separate from Remote: its own Mün UI source in `native/src` (forked from `web/src`, which stays the Remote client), no port, HTTP or login; it shares the `.yeet` directory with the TUI. See `native/README.md`. Keep `web` as the work…". The rewrite makes Swift the core.
- Recommendation: Keep Rust authoritative until Phase 7 sign-off. Then update AGENTS.md and docs/CODEBASE.md in the same change as the switch. No doc edit before sign-off.

### D11. File-size policy for the Rust sources and the Swift port

- Context: `tests/source_layout.rs` enforces: production lines (cfg(test) items excluded) at most 1,700 over `src/`, `Harness/`, `Platforms/`; total lines at most 3,000 over the same trees; total lines at most 1,200 for `Harness/agent`, `agents`, `service` and `tools`; coordinators at most 1,250 production lines; RuntimeSource TypeScript at most 1,200 lines. Computed here: Production lines (tests excluded, as source_layout counts): over 1,700: `src/shell.rs (1771)`. Total lines over 3,000: none. Focused modules (Harness/agent, agents, service, tools) over 1,200 total lines: `Harness/tools/editing.rs (1212)`, `Harness/tools/shell_jobs.rs (1241)`, `Harness/tools/shell_runtime.rs (1234)`. Coordinators over 1,250 production lines (Harness/agent.rs, service.rs, tools.rs): none. RuntimeSource TypeScript over 1,200 lines (RuntimeSource/src): `RuntimeSource/src/auth.ts (1259)`. UI/ is not covered by source_layout. In-scope UI files over 1,700 total lines: none.
- Recommendation: Record each violation as a known exception; the Rust code is frozen, so do not split it. For the Swift port, apply the same limits from the first file: 1,700 production lines, and new modules at most 1,200 lines including tests.

### D12. WebAuthn and remote auth scope

- Context: webauthn-rs (crate `webauthn_rs`) is used only by `src/remote.rs`. argon2 is used by `src/mcp_server/auth.rs`, `src/remote.rs`. Swift has no server-side WebAuthn library identified.
- Recommendation: Defer WebAuthn. Port argon2 password auth first. WebAuthn needs its own security review before any port.

### D13. Self-update, installers and distribution

- Context: `src/update.rs` first //! line: "(no module doc)"; `src/install.rs`: "(no module doc)". Top-level `install.sh`, `install.ps1` and `Scripts/` handle distribution.
- Recommendation: Drop from the Swift core. Distribution stays outside the rewrite until a separate decision.

### D14. Computer use and third_party/open-computer-use

- Context: `src/computer_use.rs` (142 lines) and `Harness/tools/computer_use.rs` (thin dispatcher to the provider bridge, 40 lines). `third_party/open-computer-use` is vendored.
- Recommendation: Defer and drop from the Phase 1 to 7 scope. Revisit only if you name it.

### D15. Extensions, skyline, jobs

- Context: `src/extensions.rs` first //! line: "(no module doc)". Top-level `Extensions/` holds 1 file(s); `skyline/` has 0 files and `docs/shared-runtime.md` calls Skyline a separate deployment/service capability; `jobs/` holds dated directories (for example 2026-09-19__13-21-25).
- Recommendation: Out of scope. Confirm what `jobs/` is before anyone reads it as source.

### D16. Parity oracle: fixtures, not 1:1 unit tests

- Context: In-scope Rust `#[test]` functions: 607. Rust tests under `tests/`: 6. RuntimeSource Node test cases (regex estimate): 250 in 21 files. YeetCore Swift test functions: 24. The working rule in the global CLAUDE.md asks for few, necessary tests.
- Recommendation: Capture fixtures from the Rust binary (session store files, config and credentials files, tool JSON outputs, remote frames, TUI golden frames). Port only the behavior-critical unit tests. Phase 7 diffs fixtures.

### D17. Verification environments

- Context: CI runner labels in `.github/workflows`: `macos-15`, `macos-latest`, `ubuntu-24.04`, `ubuntu-latest`, `windows-11`, `windows-latest`. No macOS Intel label appears. Local Docker 29.10.1. `Scripts/test-linux-container.sh` exists.
- Recommendation: Accept CI as the verification for Windows and mark each platform claim as unverified until its run is green. Or provision a Windows VM (needs your decision).

### D18. Optional features: debate, web search installer and setup

- Context: `src/debate.rs`, `src/debate/`, `Harness/service/debate_context.rs`, `Harness/service/debate_runtime.rs`; `src/web_search/install.rs` and `src/web_search/setup.rs`.
- Recommendation: Keep debate in Phase 6 as a PORT. Treat the web search installer and setup as DECIDE until you confirm they are wanted.

### D19. File edit engine: replace the TypeScript edit daemon with in-process Swift

- Context: `src/edit.rs` (REPLACE, not PORT) and `RuntimeSource/src/edit-backend/` (14 TypeScript files, 2,111 lines) run the edit daemon over NDJSON on stdio. A self-anchored replaceText today costs 3 full-file reads and 4 IPC round trips (FILE_TOOLS_ASSESSMENT.md F1). The daemon's `s_` snapshot handles are internal and are not part of the public contract. Its `57:a1b2|code` anchors (F2) use a different mark format from the 2-letter `57qk|code` form that the Rust front end uses.
- Recommendation: Adopt an in-process Swift `EditTransaction` (Sources/YeetCore/Tools/Files/). Keep the snapshot store limits, journal format and recovery in spec section 5.13. Keep the model-facing contracts: public `r_` handles, 2-letter line marks, and the existing error texts. Phase 7 fixtures must record the intentional deltas listed in spec section 12.8. Status: signed off on 2026-11-27 (scope F1–F11, spec section 12.8).

Also needing a decision but not a numbered item: the canonical JSON writer. Swift `Encodable` does not preserve field order and Rust `serde_json` does. Byte-level compatibility of session files and remote frames needs an ordered writer in Phase 1. See section 8.

## 4. Crate to Swift/C mapping

HARD crates need a decision or a shim before scheduling. Counts are in-scope files where the textual crate rule matches (column rules: top of this document).

| Crate | Files | Hardness | Swift/C mapping | Decision |
|---|---:|---|---|---|
| `anyhow` | 111 | EASY | Swift Error enums carrying messages |  |
| `argon2` | 2 | MED | Port argon2 in Swift or vendor a C implementation; locked source checked in section 6 | D12 |
| `axum` | 4 | HARD | SwiftNIO HTTP server; no equivalent router in Swift | D2 |
| `base64` | 6 | EASY | Foundation base64; check for URL-safe variants |  |
| `calamine` | 1 | HARD | No Swift or C library planned; xlsx/xls reader needed | D4 |
| `candle_core` | 1 | HARD | No Swift ML runtime | D3 |
| `candle_nn` | 1 | HARD | No Swift ML runtime | D3 |
| `candle_transformers` | 1 | HARD | No Swift ML runtime | D3 |
| `chrono` | 22 | MED | Foundation Date with explicit ISO-8601 formatter; fraction and offset formats must match |  |
| `crossterm` | 16 | REPLACE | C termios and Windows console API |  |
| `csv` | 1 | EASY | Own CSV parser | D4 |
| `dark_light` | 1 | REPLACE | Per-OS C query |  |
| `dirs` | 11 | MED | Own resolver; must reproduce Rust dirs paths for .yeet compatibility |  |
| `dotenvy` | 0 | EASY | No mapping needed while no in-scope file uses it; see section 4.1 |  |
| `flate2` | 1 | MED | Deflate via a zlib binding or vendored C zlib; confirm the backend feature in Cargo.toml | D4 |
| `fs2` | 6 | MED | flock via Glibc/Darwin; LockFileEx through a C shim on Windows |  |
| `ignore` | 1 | MED | Port gitignore matching with fixtures |  |
| `io_harness` | 1 | HARD | C shim over Win32 AppContainer APIs | D6 |
| `libc` | 8 | MED | Glibc/Darwin imports plus C shim |  |
| `nono` | 2 | HARD | C shim over Landlock (and seccomp if kept); fail closed | D6 |
| `openssl` | 0 | MED | Reached only through a dependency path (section 4.1); map or drop with that dependency |  |
| `pdf_extract` | 1 | HARD | No portable Swift or C equivalent identified; PDFKit is Apple-only | D4 |
| `quick_xml` | 1 | MED | Own XML pull parser or libxml2 (C) | D4 |
| `ratatui` | 39 | REPLACE | C TUI core plus Swift layout; widget library is not ported |  |
| `regex` | 1 | MED | NSRegularExpression (ICU) or own matcher; Rust regex syntax and semantics differ |  |
| `rpassword` | 3 | EASY | termios no-echo read via C shim |  |
| `rusqlite` | 4 | MED | Vendored sqlite3 amalgamation in a C target (not system sqlite) |  |
| `semver` | 1 | EASY | Small own parser |  |
| `serde` | 68 | EASY | Codable structs; field order must match Rust output |  |
| `serde_json` | 133 | MED | Ordered JSON writer plus Foundation parsing; key order, number and escape formatting must match |  |
| `sha2` | 19 | EASY | CryptoKit (Apple) / swift-crypto (Linux, Windows); YeetCore Hashing.swift exists |  |
| `socket2` | 1 | MED | POSIX sockets; Winsock through a C shim | D2 |
| `tar` | 2 | MED | Own tar reader and writer | D4 |
| `tempfile` | 52 | EASY | FileManager temp directories plus atomic rename |  |
| `tokenizers` | 1 | HARD | No Swift tokenizer runtime | D3 |
| `tokio` | 6 | MED | Swift concurrency plus SwiftNIO EventLoopGroup | D2 |
| `tree_sitter` | 3 | HARD | Vendored tree-sitter C runtime in a SwiftPM C target | D5 |
| `tree_sitter_bash` | 1 | HARD | C grammar; fixtures decide whether it replaces the hand tokenizer | D5 |
| `tree_sitter_c` | 1 | HARD | C grammar | D5 |
| `tree_sitter_cpp` | 1 | HARD | C grammar in the locked version (section 6); still a grammar decision | D5 |
| `tree_sitter_javascript` | 2 | HARD | C grammar | D5 |
| `tree_sitter_python` | 1 | HARD | C grammar | D5 |
| `tree_sitter_rust` | 2 | HARD | C grammar | D5 |
| `tree_sitter_swift` | 1 | HARD | C grammar | D5 |
| `tree_sitter_typescript` | 2 | HARD | C grammar | D5 |
| `unicode_segmentation` | 1 | MED | Swift Character grapheme clusters; check Unicode version parity |  |
| `ureq` | 4 | MED | URLSession / FoundationNetworking or NIO client; Windows path unverified | D2 |
| `url` | 10 | MED | Own parser for compatibility; Foundation URL percent-encoding differs |  |
| `uuid` | 35 | EASY | Foundation UUID; Rust emits lowercase, Swift uuidString is uppercase, so use a custom formatter |  |
| `webauthn_rs` | 1 | HARD | No Swift server-side WebAuthn library identified | D12 |
| `zip` | 2 | MED | Own zip reader; deflate via zlib | D4 |

Cargo.toml dependency names are normalized from `-` to `_`. Crates used only outside the in-scope directories are not counted.

### 4.1 Dependency reachability (from Cargo.lock)

- Root package: `yeet`. Direct dependency on `dotenvy`: yes. Path from the root: `yeet` -> `dotenvy`. Packages that depend on it in Cargo.lock: `yeet`. References in repository code outside Cargo.toml and Cargo.lock: none.
- Root package: `yeet`. Direct dependency on `openssl`: yes. Path from the root: `yeet` -> `openssl`. Packages that depend on it in Cargo.lock: `webauthn-attestation-ca`, `webauthn-rs-core`, `yeet`. References in repository code outside Cargo.toml and Cargo.lock: none.

## 5. Hard crates and shims

| Crate | Why it is hard | Plan |
|---|---|---|
| `axum` | SwiftNIO HTTP server; no equivalent router in Swift | D2 |
| `calamine` | No Swift or C library planned; xlsx/xls reader needed | D4 |
| `pdf_extract` | No portable Swift or C equivalent identified; PDFKit is Apple-only | D4 |
| `webauthn_rs` | No Swift server-side WebAuthn library identified | D12 |
| `io_harness` | C shim over Win32 AppContainer APIs | D6 |
| `nono` | C shim over Landlock (and seccomp if kept); fail closed | D6 |
| `candle_core` | No Swift ML runtime | D3 |
| `candle_nn` | No Swift ML runtime | D3 |
| `candle_transformers` | No Swift ML runtime | D3 |
| `tokenizers` | No Swift tokenizer runtime | D3 |
| `tree_sitter` | Vendored tree-sitter C runtime in a SwiftPM C target | D5 |
| `tree_sitter_*` (8 grammars: bash, c, cpp, javascript, python, rust, swift, typescript) | C grammars; the locked tree-sitter-cpp is C-only (section 6) | D5 |

Other crates with platform-specific behavior: `dirs` (path compatibility), `windows` (Win32 calls), `libc` (POSIX process and fs calls), `fs2` (locks).

## 6. Platform and grammar facts checked in Phase 0

- Locked tree-sitter packages and their local registry sources:
  - `tree-sitter 0.27.0`: scanner none; C sources 43; C++ sources none
  - `tree-sitter-bash 0.25.1`: scanner scanner.c; C sources 2; C++ sources none
  - `tree-sitter-c 0.24.2`: scanner none; C sources 1; C++ sources none
  - `tree-sitter-cpp 0.23.4`: scanner scanner.c; C sources 2; C++ sources none
  - `tree-sitter-javascript 0.25.0`: scanner scanner.c; C sources 2; C++ sources none
  - `tree-sitter-language 0.1.8`: scanner none; C sources 3; C++ sources none
  - `tree-sitter-python 0.25.0`: scanner scanner.c; C sources 2; C++ sources none
  - `tree-sitter-rust 0.24.2`: scanner scanner.c; C sources 2; C++ sources none
  - `tree-sitter-swift 0.7.3`: scanner scanner.c; C sources 2; C++ sources none
  - `tree-sitter-typescript 0.23.2`: scanner none; C sources 4; C++ sources none
- C++ sources in the locked tree-sitter packages: none (checked in the local registry). This resolves the open cpp question for the locked version only.
- Locked crate source: `argon2 0.5.3`: C sources 0, C++ sources 0
- Locked crate source: `rusqlite 0.40.2`: C sources 0, C++ sources 0
- Locked crate source: `flate2 1.1.10`: C sources 0, C++ sources 0
- Locked crate source: `openssl-sys 0.9.117`: C sources 1, C++ sources 0
- C++ source files in the whole repository (excluding build output): 0.
- Seatbelt (`sandbox-exec`) appears in these repository code files: `src/shell.rs`.
- CI runner labels in `.github/workflows` (all workflows): `macos-15`, `macos-latest`, `ubuntu-24.04`, `ubuntu-latest`, `windows-11`, `windows-latest`. No macOS Intel label.

## 7. Out-of-scope inventory

Not classified as Rust-to-Swift work in Phases 1 to 7 unless a decision moves it in. Counts exclude `node_modules`, `dist` and `.build`. `target`, `.yeet`, `.yeet-session-inspect` and `.pi` are local or generated and are not measured.

| Path | Files | Code files | Code lines | Disposition |
|---|---:|---:|---:|---|
| `RuntimeSource` | 113 | 104 | 22,979 | Node provider sidecar (TypeScript) and yeet-runtime binary; the TypeScript edit daemon in edit-backend/ is replaced in-process (D19); D1, fixture oracle |
| `web` | 132 | 104 | 10,572 | Web client and Playwright specs; D2 (remote UI); oracle for remote behavior |
| `native` | 64 | 33 | 3,516 | Tauri 2 host (native/src-tauri); D8 |
| `frontend` | 23 | 11 | 2,185 | Frontend workspace; AGENTS.md names frontend/react-native as the primary frontend; D10 |
| `Scripts` | 10 | 10 | 1,244 | Install, release and lifecycle scripts, Linux container test; D13, D17 |
| `examples` | 9 | 9 | 937 | Rust examples; ui_*_fixture examples are golden-frame sources for P5 (D16) |
| `benchmarks` | 14 | 10 | 486 | Terminal-bench scripts and Python; not ported |
| `install.sh` | 1 | 1 | 377 | Installer; D13 |
| `install.ps1` | 1 | 1 | 199 | Installer; D13 |
| `build.rs` | 1 | 1 | 171 | Embeds the web dist when YEET_EXPERIMENTAL_WEBUI is 1 (dist from YEET_FRONTEND_DIST, default web/dist); D2 |
| `docs` | 36 | 1 | 142 | Architecture and contract docs; D10 |
| `Platforms/web` | 1 | 1 | 134 |  |
| `vune-native-site` | 9 | 3 | 125 | Vune UI demo site and tarball; not Yeet code |
| `.claude` | 0 | 0 | 0 | Local agent settings; not product code |
| `.dockerignore` | 1 | 0 | 0 | Docker ignore list (tracked); not ported; the Linux image is D17 |
| `.doctor-process-output.txt` | 1 | 0 | 0 | Stray tracked text file at the repo root; not source; not ported |
| `.env` | 1 | 0 | 0 | Git-ignored local environment file; contents deliberately not read; not ported |
| `.env.example` | 1 | 0 | 0 | Tracked environment variable template; not ported |
| `.github` | 4 | 0 | 0 | CI, native and release workflows; D17 |
| `.gitignore` | 1 | 0 | 0 | Ignore rules |
| `.pi` | not measured | not measured | not measured | Untracked local directory; not measured; not ported |
| `.tracked-child-check.txt` | 1 | 0 | 0 | Stray text file at the repo root; not source; not ported; the owner should decide whether to delete it |
| `.tracked-child-check2.txt` | 1 | 0 | 0 | Stray text file at the repo root; not source; not ported; the owner should decide whether to delete it |
| `.tracked-child-check3.txt` | 1 | 0 | 0 | Stray text file at the repo root; not source; not ported; the owner should decide whether to delete it |
| `.tracked-child-check4.txt` | 1 | 0 | 0 | Stray text file at the repo root; not source; not ported; the owner should decide whether to delete it |
| `.tracked-child-check5.txt` | 1 | 0 | 0 | Stray text file at the repo root; not source; not ported; the owner should decide whether to delete it |
| `.tracked-child-precheck.txt` | 1 | 0 | 0 | Stray text file at the repo root; not source; not ported; the owner should decide whether to delete it |
| `.tracked-child-test.txt` | 1 | 0 | 0 | Stray text file at the repo root; not source; not ported; the owner should decide whether to delete it |
| `.vscode` | 2 | 0 | 0 | Tracked editor settings; not ported |
| `.yeet` | not measured | not measured | not measured | Git-ignored local runtime state (logs and run output); not measured; runtime files named in the spec are never read |
| `.yeet-session-inspect` | not measured | not measured | not measured | Git-ignored local session inspection output; not measured |
| `AGENTS.md` | 1 | 0 | 0 | Agent rules; D10 |
| `CHANGELOG.md` | 1 | 0 | 0 | Changelog |
| `Cargo.lock` | 1 | 0 | 0 | Locked dependency graph; sections 4.1 and 6 |
| `Cargo.toml` | 1 | 0 | 0 | Dependency manifest; crate map in section 4 |
| `Dockerfile` | 1 | 0 | 0 | Linux verification image; D17 |
| `Extensions` | 1 | 0 | 0 | Extension sample tree; D15 |
| `LICENSE.txt` | 1 | 0 | 0 | License |
| `MCP` | 0 | 0 | 0 | MCP directory; no source files (only .DS_Store) |
| `README.md` | 1 | 0 | 0 | Project readme |
| `Sources` | 0 | 0 | 0 | Placeholder directory (only .DS_Store); no code |
| `TUI_WHITEBOARD.md` | 1 | 0 | 0 | TUI behavior notes; source for section 12 |
| `YEET.md` | 1 | 0 | 0 | Project memo for agents; not ported |
| `app` | 3 | 0 | 0 | UI design placeholder (app/ui/README.md says the UI is not yet designed); no code |
| `home-mockup.png` | 1 | 0 | 0 | Reference image for the Home view; P5 reference |
| `home-preview.png` | 1 | 0 | 0 | Reference image for the Home view; P5 reference |
| `jobs` | 2028 | 0 | 0 | Dated directories of run output, not source; D15 |
| `skyline` | 0 | 0 | 0 | Skyline runtime data and config; separate per docs/shared-runtime.md; D15 |
| `target` | not measured | not measured | not measured | Git-ignored Cargo build output; not measured |
| `tests` | 0 | 0 | 0 | Rust integration tests; fixture source for D16 |
| `third_party` | 0 | 0 | 0 | Vendored open-computer-use; D14 |

Plus the in-scope trees `src/`, `Harness/`, `UI/` and `Platforms/tui/` (section 2). `Platforms/mod.rs` is in scope (section 2).

## 8. YeetCore coverage and known divergences

Existing package: sibling checkout `../YeetCore` (outside this repository; `swift-tools 6.0`). The macOS `swift build` passed in this phase (exit 0). Linux and Windows builds were not run.

| YeetCore file | Lines | Rust counterpart | Status |
|---|---:|---|---|
| `Compaction.swift` | 54 | Harness/agent compaction; simplified single-summary form | partial |
| `FileEdit.swift` | 435 | src/edit.rs (replaced in-process, D19); Harness/tools/editing.rs without semantic or tree-sitter edits | partial |
| `FileTools.swift` | 165 | Harness/tools/io.rs subset | partial |
| `Harness.swift` | 355 | Harness/agent/* engine | partial |
| `Hashing.swift` | 13 | sha2 usage | partial; CryptoKit / swift-crypto |
| `PathRules.swift` | 82 | Harness/tools/paths.rs (lexical checks) | partial |
| `Platform.swift` | 36 | platform facts; Seatbelt is the only shell sandbox | partial |
| `Reasoning.swift` | 77 | RuntimeSource request-policy.ts reasoning rules | partial |
| `ShellJobs.swift` | 212 | Harness/tools/shell_jobs.rs; sandbox-exec wrapper on macOS; refuses without a sandbox | partial; sandboxShell = false is an unsandboxed opt-out (D6) |
| `ShellPolicy.swift` | 367 | src/shell/parse.rs and policy.rs; hand tokenizer instead of tree-sitter-bash | DIVERGENT, security-sensitive (D5) |
| `ShellProcess.swift` | 84 | process groups and signals for shell jobs; Windows refused | partial |
| `ShellTools.swift` | 186 | Harness/tools/shell_runtime.rs | partial |
| `Symbols.swift` | 214 | Harness/tools/symbols.rs; language-table lexer, no tree-sitter | DIVERGENT (D5) |
| `Tools.swift` | 164 | Harness/tools/spec.rs and definitions.rs subset; sandbox gating | partial |
| `Usage.swift` | 19 | per-million-token pricing table; Rust counterpart to confirm | partial |
| `WebTools.swift` | 447 | web_read and web_search (src/web_search.rs and Harness tools) | partial; imports guarded by canImport |

YeetCore test files: `HarnessTests.swift` (8), `PathRulesTests.swift` (2), `SymbolsTests.swift` (2), `ToolsTests.swift` (10), `WebToolsTests.swift` (2). Counts are `func test` plus `@Test` matches.

Known divergences the port must address (not yet verified by fixtures):

- Shell policy: `ShellPolicy.swift` uses a hand tokenizer where Rust uses tree-sitter-bash. Allow and deny results on the Rust corpus must match before this stays (D5). Fail closed on parse errors.
- Symbols: `Symbols.swift` is a language-table lexer. Rust symbol output comes from tree-sitter for the languages it covers. Output shape and ordering must match fixtures or the difference is documented (D5).
- Sandbox opt-out: `Tools.swift` sets `sandboxShell` to true by default, but `sandboxShell = false` runs shell commands with no isolation. The Rust fail-closed rule (D6) does not allow an unsandboxed default. Decide the opt-out before Phase 3.
- JSON: Swift `Encodable` does not preserve declaration order. `serde_json` does. Session files, config and remote frames need a writer that keeps Rust's field order and escaping. Phase 1 requirement.
- UUID text: Rust `uuid` prints lowercase, Swift `UUID.uuidString` prints uppercase. Use a lowercase formatter everywhere persisted or sent.
- Timestamps: `chrono` RFC 3339 output versus Foundation ISO-8601 defaults (fractional seconds and offset style). Match with fixtures.
- Paths: `dirs` resolves config and data directories differently on each OS. `.yeet` and credential locations must resolve to the same places the Rust binary uses. Verify on each OS.
- Regex: Rust `regex` and ICU differ in syntax and semantics. Any Rust regex used in tool behavior needs an explicit mapping and fixtures.
- Windows: `ShellProcess.swift` refuses shell jobs on Windows. Phase 3 keeps that until D7 is approved.
- Linux Foundation: `URLSession` needs `FoundationNetworking`. `WebTools.swift` guards imports with `canImport`. Linux and Windows builds have not been run.
- Tool coverage: `Harness.swift` is an engine without the full built-in tool set. Many tools in `Harness/tools/spec.rs` have no YeetCore implementation yet; the per-tool mapping is a Phase 3 deliverable.
- GenericAI requires swift-tools 6.4 while YeetCore declares 6.0 (D9).

## 9. Platform verification matrix

Nothing below is verified on a platform unless its row says so. Build and run on the platform before claiming it works (spec working rule).

| Platform | Rust (yeet) | YeetCore | YeetTUI | How it runs | Status now |
|---|---|---|---|---|---|
| macOS arm64 (local) | build and test possible; not run this phase | `swift build` exit 0 this phase | not started | local | YeetCore build only |
| macOS (CI `macos-15`) | CI only | CI only | CI only | GitHub runner | not verified |
| macOS (CI `macos-latest`) | CI only | CI only | CI only | GitHub runner | not verified |
| macOS Intel | no runner label in `.github/workflows` | not covered | not covered | none | not verified |
| Linux x86_64 (local Docker) | `Scripts/test-linux-container.sh` exists | not run | not run | Docker 29.10.1 installed | not verified |
| Linux (CI `ubuntu-24.04`) | CI only | CI only | CI only | GitHub runner | not verified |
| Linux (CI `ubuntu-latest`) | CI only | CI only | CI only | GitHub runner | not verified |
| Windows (CI `windows-11`) | CI only | CI only | CI only | GitHub runner | not verified; no local Windows |
| Windows (CI `windows-latest`) | CI only | CI only | CI only | GitHub runner | not verified; no local Windows |

## 10. Test and fixture inventory

| Source | Count | Notes |
|---|---:|---|
| Rust `#[test]` in src/ | 153 | counted from inventory.tsv |
| Rust `#[test]` in Harness/ | 238 | counted from inventory.tsv |
| Rust `#[test]` in UI/ | 58 | counted from inventory.tsv |
| Rust `#[test]` in Platforms/tui/ | 158 | counted from inventory.tsv |
| Rust `#[test]` in `tests/` | 6 | regex count of `#[test]` |
| RuntimeSource Node test files | 21 | `*.test.*` files, excluding dist and node_modules |
| RuntimeSource Node test cases | 250 | regex estimate of `test(` and `it(` calls |
| `web/` Playwright specs | 66 | `*.spec.*` files |
| YeetCore Swift tests | 24 | `func test` and `@Test` matches |

Fixture sources to capture (D16): Rust-created session store files; `.yeet/config.json` and credentials files (format only, no secrets); built-in tool JSON inputs and outputs from `docs/HARNESS_TOOL_CONTRACTS.md`; remote protocol frames from `docs/REMOTE_PROTOCOL.md`; TUI golden frames from `Platforms/tui/ui/render_tests.rs` and related files; shell policy allow and deny corpus from `docs/SHELL_EXECUTION.md`; the `ui_*_fixture` examples in `examples/`.

## 11. Doc conflicts and policy notes

- AGENTS.md line 9: "Primary frontend: `frontend/react-native` (React Native / Expo). The native desktop app lives in `native/` (Tauri 2 host embedding the Yeet gateway in-process). It is separate from Remote: its own Mün UI source in `native/src` (forked from `web/src`, which stays the Remote client), no port, HTTP or login; it shares the `.yeet` directory with the TUI. See `native/README.md`. Keep `web` as the work…". Conflicts with the rewrite. See D10.
- docs/CODEBASE.md line 5: "New or extracted Rust modules should normally stay below 1,200 lines including focused tests. The central `Harness/agent.rs`, `Harness/service.rs`, and `Harness/tools.rs` coordinators are capped at 1,250 production lines; every Rust production module has a 1,700-line hard ceiling and every Rust source file has a 3,000-line absolute ceiling including tests. `RuntimeSource/src` TypeScript modules a…".
- docs/CODEBASE.md line 15: "Maintainability comments follow the same rule as the module split: every new module gets a `//!` responsibility note, and non-obvious structs and methods get a short `///` contract explaining what they own or guarantee. Comments should explain responsibility or invariants rather than restating synt…".
- Files over the production ceiling (1,700 production lines, computed): `src/shell.rs (1771)`. See D11.
- `docs/TUI_TOOL_AUDIT.md` records a `source_layout` failure on `Harness/tools/shell_jobs.rs` (1241 lines against the 1,200-line focused-module target). Keep it as a known violation (D11).
- `docs/TUI_TOOL_AUDIT.md` remaining issues to carry into Phase 5: nested instructions after a tool round; viewport-relative selection; clipboard depends on the terminal; non-default palettes not guaranteed to meet 4.5:1 contrast.

## 12. TUI behavior list for Phase 5

Drawn from `docs/TUI_TOOL_AUDIT.md` and `TUI_WHITEBOARD.md`, both read in full for Phase 0. Each item names its source; the Phase 5 port re-checks each one against the code.

- Tool-call presentation: how each tool call and result is shown in the conversation (`TUI_WHITEBOARD.md`).
- /tasks manager: keys and task actions (`TUI_WHITEBOARD.md`; `Platforms/tui/app/tasks.rs`, `Platforms/tui/ui/dialogs/tasks.rs`).
- Selection and context menu: `Platforms/tui/app/selection.rs`, `Platforms/tui/ui/dialogs/navigation.rs`. Selection is viewport-relative (audit issue 2).
- Clipboard shortcuts: Ctrl+Shift+C/V and Cmd+C/V (plain Ctrl+V is not bound), regression-covered per the audit. Clipboard depends on the terminal (audit issue 3).
- Attachments: `Platforms/tui/app/attachments.rs` (3 tests in the inventory).
- Session management: `Platforms/tui/app/session_management.rs`, `Platforms/tui/ui/dialogs/session_management.rs`, `Platforms/tui/ui/views/session_picker.rs`.
- Memory management: `Platforms/tui/app/memories.rs`, `Platforms/tui/ui/dialogs/memories.rs`.
- Palette contrast: test `default_light_text_roles_have_readable_contrast` is in `UI/theme.rs`. Non-default palettes are not guaranteed to meet 4.5:1 (audit issue 4).
- Nested instruction discovery: ancestor discovery is covered by an existing test (audit); instructions discovered after a tool round are an open issue (audit issue 1).
- Resize: `Event::Resize` is handled in `Platforms/tui/runtime.rs`, as is the remote `RemoteInput::Resize`. Phase 4 re-checks the exact path.
- Home, sidebar, diff, files, agents and settings views: `Platforms/tui/app/home.rs`, `Platforms/tui/app/sidebar.rs`, `Platforms/tui/app/diff.rs`, `Platforms/tui/app/files.rs`, `Platforms/tui/app/agents.rs`, `Platforms/tui/app/settings.rs`.
- Keymap: `Platforms/tui/app/keymap.rs` (16 public items in the inventory; terminal key codes replaced by a Swift key enum).

## 13. Per-file appendix

All 324 files from `files.txt`, grouped by area. `Prod` counts production lines (cfg(test) items excluded). `First //!` is the module doc's first line (blank means missing).

| Path | Lines | Prod | Pub | Tests | Class | Phase | Target | Decision | Crates | Notes | First //! |
|---|---:|---:|---:|---:|---|---|---|---|---|---|---|
| `src/actions.rs` | 6 | 6 | 2 | 0 | DROP | - | - |  |  | re-export shim | Compatibility exports for UI actions and Harness commands. |
| `src/backend.rs` | 4 | 4 | 1 | 0 | DROP | - | - |  |  | re-export shim | Compatibility names for hosts migrating to [`crate::harness`]. |
| `src/background.rs` | 1372 | 1175 | 5 | 7 | PORT | P6 | YeetCore/Background |  | anyhow, serde_json, tempfile | socket IPC over std::net; no module doc, purpose to confirm |  |
| `src/cli.rs` | 1189 | 1189 | 3 | 0 | PORT | P1 | YeetCore/CLI | D6 | anyhow, nono, rpassword, serde_json, url | sandbox detection and prompts; see crates column |  |
| `src/computer_use.rs` | 142 | 142 | 5 | 0 | DECIDE | - | - | D14 | anyhow, serde_json, tempfile, uuid | desktop control | Installation of the independent Open Computer Use runtime for the bui… |
| `src/config.rs` | 400 | 372 | 28 | 1 | PORT | P1 | YeetCore/Config |  | anyhow, serde, serde_json, tempfile |  |  |
| `src/debate.rs` | 1411 | 1409 | 114 | 0 | PORT | P6 | YeetCore/Debate | D18 | anyhow, serde, serde_json |  | Fixed-stage debate with isolated advocates and order-balanced jury ba… |
| `src/edit.rs` | 422 | 422 | 68 | 0 | REPLACE | P3 | YeetCore/Tools/Files (EditTransaction, LineAnchor… | D19 | anyhow, serde, serde_json, uuid | replaced by an in-process Swift edit engine; the TypeScript edit daemon is removed (FILE_TOOLS_ASSESSMENT.md … |  |
| `src/extensions.rs` | 935 | 935 | 59 | 0 | DECIDE | - | - | D15 | anyhow, chrono, dirs, serde, serde_json | extension loader |  |
| `src/general.rs` | 835 | 835 | 7 | 0 | DECIDE | P3 | YeetCore/Documents | D4 | anyhow, calamine, csv, pdf_extract, quick_xml, serde_json, … | document readers and archives; see crates column |  |
| `src/harness_ffi.rs` | 237 | 237 | 7 | 0 | DECIDE | - | (none) | D8 | serde_json | FFI surface for the native host; role in the First //! column | C ABI for embedding the frontend-neutral Yeet harness in native hosts. |
| `src/install.rs` | 286 | 286 | 2 | 0 | DECIDE | - | - | D13 | anyhow, dirs | installer logic |  |
| `src/lib.rs` | 53 | 53 | 34 | 0 | REPLACE | P1 | YeetCore library surface |  |  | crate root and module wiring; Swift module boundary |  |
| `src/main.rs` | 222 | 222 | 0 | 0 | REPLACE | P1 | YeetCore CLI entrypoint |  | anyhow, rpassword | argument handling in the CLI port |  |
| `src/mcp_server.rs` | 1824 | 1186 | 11 | 19 | PORT | P6 | YeetCore/MCP | D11 | anyhow, dirs, libc, serde_json, sha2, tempfile, uuid | MCP server core; file-size policy applies (D11) |  |
| `src/platform.rs` | 1228 | 1183 | 39 | 10 | REPLACE | P1 | YeetCore Platform.swift plus C shims | D6 | dirs, libc, tempfile, uuid | per-OS facts; see crates column |  |
| `src/project_settings.rs` | 445 | 335 | 35 | 5 | PORT | P1 | YeetCore/Config |  | anyhow, serde, serde_json, tempfile, uuid | .yeet/config.json compatibility |  |
| `src/remote.rs` | 1704 | 1616 | 40 | 2 | DECIDE | P6 | YeetCore/Remote | D2, D12 | anyhow, argon2, axum, crossterm, dirs, ratatui, serde, serd… | server, argon2 auth and webauthn-rs in one file |  |
| `src/sandbox.rs` | 2 | 2 | 1 | 0 | DROP | - | - |  |  | compat re-export of harness::sandbox; no behavior | Compatibility re-export for sandbox policy APIs now owned by Harness. |
| `src/sandbox_cli.rs` | 370 | 370 | 2 | 0 | PORT | P3 | YeetCore/Sandbox | D6 | anyhow |  |  |
| `src/shell.rs` | 2147 | 1771 | 55 | 14 | DECIDE | P3 | YeetCore/Shell | D6, D7 | anyhow, dirs, io_harness, libc, nono, serde, serde_json, te… | process spawning and sandbox enforcement; see crates column |  |
| `src/text_layout.rs` | 258 | 219 | 10 | 3 | REPLACE | P5 | Swift text layout; width measurement via C shim |  | ratatui, unicode_segmentation | display width and wrapping | Terminal-aware text layout helpers shared by the composer renderer an… |
| `src/theme.rs` | 266 | 68 | 8 | 9 | PORT | P5 | YeetTUI/Theme (Swift) |  | tempfile | palette tokens | Compatibility host adapter for theme resource loading and shared UI p… |
| `src/update.rs` | 293 | 293 | 1 | 0 | DECIDE | - | - | D13 | anyhow, flate2, semver, serde, serde_json, sha2, tar, tempf… | self-update and release download; see crates column |  |
| `src/web_search.rs` | 1319 | 1166 | 21 | 6 | PORT | P3 | YeetCore/Web |  | anyhow, libc, serde, serde_json, tempfile, ureq, url, uuid |  |  |
| `src/remote/assets.rs` | 73 | 52 | 4 | 1 | DECIDE | P6 | YeetCore/Remote | D2 |  | embedded asset table |  |
| `src/remote/embedded.rs` | 112 | 112 | 8 | 0 | DECIDE | P6 | YeetCore/Remote | D2 | anyhow, axum, serde_json, tokio | embedded web assets | The semantic gateway without a server: the same protocol, hub and per… |
| `src/remote/lifecycle_tests.rs` | 354 | 354 | 0 | 3 | PORT | P6 | YeetCore/Remote |  | dirs, libc, tempfile |  |  |
| `src/remote/protocol.rs` | 406 | 406 | 16 | 0 | PORT | P6 | YeetCore/Remote |  | serde, serde_json | wire format; fixtures from docs/REMOTE_PROTOCOL.md |  |
| `src/remote/render.rs` | 191 | 191 | 1 | 0 | REPLACE | P5 | Swift view model plus C draw |  | ratatui | remote view rendering | Render terminal buffers as escaped, styled HTML. |
| `src/remote/server.rs` | 653 | 622 | 1 | 1 | DECIDE | P6 | YeetCore/Remote | D2 | axum, serde, serde_json, tokio | server |  |
| `src/remote/ui_host.rs` | 215 | 215 | 8 | 0 | DECIDE | P6 | YeetCore/Remote | D2 | anyhow, tokio |  | Shared UI projection packaging and host capabilities for Remote clien… |
| `src/remote/websocket.rs` | 2130 | 1588 | 11 | 10 | DECIDE | P6 | YeetCore/Remote | D2 | anyhow, axum, dirs, serde_json, tempfile, tokio, uuid | websocket layer; file-size policy applies (D11) |  |
| `src/remote/websocket/socket.rs` | 458 | 458 | 2 | 0 | DECIDE | P6 | YeetCore/Remote | D2 | serde_json, tokio, uuid | socket layer | WebSocket handshake, message delivery, and reconnect handling. |
| `src/remote/workspace_views.rs` | 326 | 260 | 43 | 2 | PORT | P6 | YeetCore/Remote |  | anyhow, serde, tempfile |  | Read-only Files and Changes projections for Remote clients. |
| `src/mcp_server/attachments.rs` | 360 | 288 | 15 | 3 | PORT | P6 | YeetCore/MCP |  | anyhow, serde, serde_json, url |  |  |
| `src/mcp_server/auth.rs` | 933 | 729 | 34 | 4 | DECIDE | P6 | YeetCore/MCP | D12 | anyhow, argon2, base64, serde, serde_json, sha2, tempfile, … | argon2 password auth; WebAuthn lives in src/remote.rs, not here |  |
| `src/mcp_server/daemon.rs` | 1311 | 1311 | 2 | 0 | PORT | P6 | YeetCore/MCP |  | anyhow, fs2, rpassword, serde, serde_json, sha2, url | daemon control; see crates column |  |
| `src/mcp_server/http.rs` | 1660 | 1559 | 12 | 2 | DECIDE | P6 | YeetCore/MCP | D2 | anyhow, serde_json, socket2, tempfile, url, uuid | HTTP server; see crates column |  |
| `src/mcp_server/http/auth_support.rs` | 161 | 161 | 7 | 0 | DECIDE | P6 | YeetCore/MCP | D2 | anyhow, serde_json, url |  |  |
| `src/mcp_server/http/runtime_support.rs` | 110 | 91 | 8 | 1 | DECIDE | P6 | YeetCore/MCP | D2 | serde_json |  | Small, side-effect-free helpers for MCP runtime admission and error s… |
| `src/mcp_server/http/wire.rs` | 225 | 225 | 22 | 0 | PORT | P6 | YeetCore/MCP | D2 | serde_json | wire frames | HTTP endpoint URL normalization plus bounded HTTP/1 request/response … |
| `src/mcp_server/trace.rs` | 92 | 92 | 1 | 0 | PORT | P6 | YeetCore/MCP |  | serde_json |  | Compact, argument-free diagnostics for MCP runtime failures. |
| `src/shell/environment.rs` | 145 | 133 | 2 | 1 | DECIDE | P3 | YeetCore/Shell | D5, D6 | libc | shell parsing, policy and sandbox selection | Process environment for model-run commands: no pagers, prompts or |
| `src/shell/log.rs` | 696 | 523 | 54 | 8 | DECIDE | P3 | YeetCore/Shell | D5, D6 | anyhow, base64, serde, tempfile | shell parsing, policy and sandbox selection | Bounded disk-backed shell transcripts, shared by readers and job snap… |
| `src/shell/parse.rs` | 290 | 253 | 13 | 2 | DECIDE | P3 | YeetCore/Shell | D5, D6 | tree_sitter, tree_sitter_bash | shell parsing, policy and sandbox selection | Bash syntax tree for permission checks: every simple command in a scr… |
| `src/shell/policy.rs` | 586 | 485 | 4 | 4 | DECIDE | P3 | YeetCore/Shell | D5, D6 | base64 | shell parsing, policy and sandbox selection | Conservative shell command classification for permission checks. |
| `src/shell/selection.rs` | 723 | 650 | 15 | 8 | DECIDE | P3 | YeetCore/Shell | D5, D6 | anyhow, base64, dirs, serde, tempfile | shell parsing, policy and sandbox selection |  |
| `src/background/client_writer.rs` | 193 | 193 | 6 | 3 | PORT | P6 | YeetCore/Background |  | anyhow, serde_json | background helper modules | Isolate socket backpressure from the shared daemon event loop. |
| `src/background/connection.rs` | 562 | 422 | 6 | 3 | PORT | P6 | YeetCore/Background |  | anyhow, serde_json, tempfile | background helper modules | Frontend attachment lifecycle for a shared workspace daemon. |
| `src/background/daemon_lifecycle.rs` | 375 | 375 | 26 | 0 | PORT | P6 | YeetCore/Background |  | anyhow, fs2 | background helper modules | Owns background daemon path leases, stale recovery, spawning, and lea… |
| `src/background/protocol.rs` | 200 | 159 | 18 | 3 | PORT | P6 | YeetCore/Background |  | anyhow, serde, serde_json | background helper modules | Compatibility contract between a frontend client and the workspace |
| `src/background/routing.rs` | 145 | 145 | 9 | 0 | PORT | P6 | YeetCore/Background |  | anyhow | background helper modules | Client-to-runtime routing and state fan-out for the background daemon. |
| `src/background/runtime_process.rs` | 346 | 306 | 15 | 1 | PORT | P6 | YeetCore/Background |  | anyhow | background helper modules |  |
| `src/background/session_runtime.rs` | 127 | 88 | 15 | 2 | PORT | P6 | YeetCore/Background |  | anyhow | background helper modules | Session runtime ownership, retirement and interrupt/idle lifecycle po… |
| `src/background/wake.rs` | 75 | 39 | 4 | 3 | PORT | P6 | YeetCore/Background |  |  | background helper modules | Edge-triggered wakeup shared by event producers and one polling loop. |
| `src/cli/cache_report.rs` | 1058 | 1058 | 3 | 0 | PORT | P2 | YeetCore/CLI |  | serde_json | report output; golden fixtures | Cache telemetry aggregation and the `yeet cache` report command. |
| `src/cli/memory.rs` | 248 | 248 | 1 | 0 | PORT | P2 | YeetCore/CLI |  | anyhow, serde, serde_json |  | Local user-management commands for the native memory store. No model … |
| `src/web_search/install.rs` | 268 | 268 | 7 | 0 | DECIDE | P3 | YeetCore/Web | D18 | serde_json | search provider install |  |
| `src/web_search/normalize.rs` | 328 | 328 | 9 | 0 | PORT | P3 | YeetCore/Web |  | serde_json |  |  |
| `src/web_search/setup.rs` | 375 | 339 | 30 | 1 | DECIDE | P3 | YeetCore/Web | D18 | serde | search provider setup | Web Search health, setup planning, and provider connection tests. |
| `src/debate/general.rs` | 314 | 247 | 28 | 3 | PORT | P6 | YeetCore/Debate | D18 | anyhow, serde, serde_json |  | Open-ended questions answered by ranking candidate answers. |
| `src/debate/knowledge.rs` | 138 | 138 | 17 | 0 | PORT | P6 | YeetCore/Debate | D18 | anyhow, serde, serde_json |  | Evidence retained from a finished debate for reuse by later turns. |
| `src/debate/requests.rs` | 379 | 379 | 6 | 0 | PORT | P6 | YeetCore/Debate | D18 | serde_json, sha2 |  | Model requests for each debate stage. |
| `src/debate/research.rs` | 838 | 838 | 3 | 0 | PORT | P6 | YeetCore/Debate | D18 | anyhow, serde_json, sha2 |  | Multi-step read-only evidence collection using the normal agent tool … |
| `src/debate/tests.rs` | 571 | 571 | 11 | 6 | PORT | P6 | YeetCore/Debate | D18 | serde_json, sha2 |  | Deterministic prompt-cache replay for a representative debate. |
| `src/workbench/content.rs` | 2 | 2 | 1 | 0 | DROP | - | - |  |  | re-export of shared_ui::home types | Compatibility export; canonical resource presentation belongs to UI. |
| `src/workbench/mod.rs` | 12 | 10 | 3 | 0 | DROP | - | - |  |  | re-exports and test wiring; no behavior | Reusable workbench resources, independent of terminal layout and navi… |
| `src/workbench/recent.rs` | 2 | 2 | 1 | 0 | DROP | - | - |  |  | re-export of shared_ui::home types | Compatibility export for shared application history. |
| `src/workbench/tests.rs` | 191 | 191 | 0 | 2 | PORT | P2 | YeetCore/Tests (fixtures) |  | tempfile | git resource fixtures; the UI activity-history half moves to P5 |  |
| `Harness/agent.rs` | 575 | 571 | 5 | 0 | PORT | P2 | YeetCore/Harness |  | anyhow, serde_json |  |  |
| `Harness/core.rs` | 769 | 727 | 202 | 2 | PORT | P2 | YeetCore/Harness | D1 | anyhow, base64, serde, serde_json, uuid | wires the provider bridge | Provider-neutral runtime types and the persistent provider bridge pro… |
| `Harness/event_queue.rs` | 188 | 96 | 5 | 2 | PORT | P2 | YeetCore/Harness |  |  |  | Coalesce cumulative snapshots before retaining them. Discrete replies… |
| `Harness/mod.rs` | 227 | 203 | 32 | 2 | PORT | P2 | YeetCore/Harness |  | anyhow, tempfile, uuid |  | Reusable Yeet runtime attachment surface. |
| `Harness/model.rs` | 796 | 760 | 264 | 1 | PORT | P2 | YeetCore/Harness |  | chrono, serde, serde_json |  | Harness runtime state, event and capability schema. Root model remain… |
| `Harness/permission.rs` | 439 | 337 | 21 | 3 | PORT | P2 | YeetCore/Harness |  | uuid |  |  |
| `Harness/sandbox.rs` | 605 | 586 | 43 | 1 | PORT | P2 | YeetCore/Sandbox | D6 | anyhow, serde, serde_json, tempfile, uuid | policy types ported; OS enforcement per D6 |  |
| `Harness/service.rs` | 764 | 764 | 11 | 0 | PORT | P2 | YeetCore/Harness |  | anyhow, chrono, serde_json, uuid |  |  |
| `Harness/session_store.rs` | 1302 | 725 | 57 | 16 | PORT | P2 | YeetCore/Harness |  | anyhow, chrono, fs2, serde, serde_json, sha2, tempfile, uuid |  |  |
| `Harness/tasks.rs` | 610 | 470 | 29 | 2 | PORT | P2 | YeetCore/Tasks |  | anyhow, chrono, fs2, rusqlite, serde, serde_json, tempfile,… | see crates column | Platform-neutral scheduled agent jobs. SQLite transactions serialize … |
| `Harness/theme_resources.rs` | 346 | 346 | 43 | 0 | PORT | P5 | YeetTUI/Theme (Swift) |  | serde, serde_json | theme data | Filesystem theme resources and neutral imported colors; no applicatio… |
| `Harness/tools.rs` | 849 | 845 | 61 | 0 | PORT | P2 | YeetCore/Harness |  | anyhow, serde_json |  |  |
| `Harness/workers.rs` | 90 | 90 | 13 | 0 | PORT | P2 | YeetCore/Harness |  | anyhow, serde_json |  |  |
| `Harness/agent/api.rs` | 116 | 116 | 22 | 0 | PORT | P2 | YeetCore/Agent |  | serde_json |  | Public request, outcome, and event types for the root agent coordinat… |
| `Harness/agent/cache.rs` | 942 | 736 | 7 | 6 | PORT | P2 | YeetCore/Agent |  | serde_json, sha2 |  | Prompt-cache boundary placement and cache diagnostics. |
| `Harness/agent/cache/tests.rs` | 547 | 547 | 0 | 17 | PORT | P2 | YeetCore/Agent |  |  |  | Tests for the parent module. |
| `Harness/agent/cache/wire_tests.rs` | 76 | 76 | 0 | 2 | PORT | P2 | YeetCore/Agent |  |  |  | Wire-order cache continuity regressions for request-only guidance. |
| `Harness/agent/context.rs` | 941 | 648 | 25 | 8 | PORT | P2 | YeetCore/Agent |  | anyhow, serde, serde_json, tempfile, uuid |  | Recoverable session context. Window files retain exact model messages… |
| `Harness/agent/continuity_tests.rs` | 503 | 503 | 0 | 8 | PORT | P2 | YeetCore/Agent |  | serde_json, tempfile |  | End-to-end prompt-cache continuity invariants. |
| `Harness/agent/coordinator_support.rs` | 236 | 236 | 11 | 0 | PORT | P2 | YeetCore/Agent |  | anyhow, serde_json |  | Small coordinator helpers for turn scoping, cache/deferred capability… |
| `Harness/agent/goal.rs` | 467 | 337 | 42 | 8 | PORT | P2 | YeetCore/Agent |  | serde, serde_json |  | Strict completion judging for Goal mode. |
| `Harness/agent/history.rs` | 133 | 48 | 3 | 4 | PORT | P2 | YeetCore/Agent |  |  |  | Context assembly stays append-only within a context window so provide… |
| `Harness/agent/history/tests.rs` | 591 | 591 | 0 | 14 | PORT | P2 | YeetCore/Agent |  | serde_json |  | Focused tests for history compaction and retention behavior. |
| `Harness/agent/hooks.rs` | 258 | 206 | 6 | 2 | PORT | P2 | YeetCore/Agent |  | serde, serde_json, tempfile |  | User-configured command hooks. |
| `Harness/agent/job.rs` | 342 | 342 | 2 | 0 | PORT | P2 | YeetCore/Agent |  | serde_json, uuid |  | Durable Goal job lifecycle, API recovery, and strict completion judgi… |
| `Harness/agent/limits.rs` | 14 | 14 | 7 | 0 | PORT | P2 | YeetCore/Agent |  |  |  | Retry limits, timeouts, and Goal continuation constants. |
| `Harness/agent/loop_budget.rs` | 290 | 173 | 15 | 6 | PORT | P2 | YeetCore/Agent |  |  |  | Structural context-window lifecycle and turn telemetry. |
| `Harness/agent/model_stream.rs` | 158 | 158 | 9 | 0 | PORT | P2 | YeetCore/Agent |  | anyhow |  | Consumption of one provider stream into a model attempt. |
| `Harness/agent/nested_instructions.rs` | 224 | 165 | 1 | 1 | PORT | P2 | YeetCore/Agent |  | tempfile |  | Directory-scoped AGENT.md / AGENTS.md / YEET.md instructions. |
| `Harness/agent/phase.rs` | 93 | 63 | 9 | 1 | PORT | P2 | YeetCore/Agent |  |  |  | Passive execution-phase telemetry derived from coordinator-observed f… |
| `Harness/agent/policy.rs` | 4 | 4 | 1 | 0 | PORT | P2 | YeetCore/Agent |  |  |  | The agent's system prompt. |
| `Harness/agent/progress.rs` | 386 | 286 | 6 | 4 | PORT | P2 | YeetCore/Agent |  | serde_json |  | Tool-result success, validation, and progress classification. |
| `Harness/agent/repo_context.rs` | 48 | 36 | 2 | 1 | PORT | P2 | YeetCore/Agent |  |  |  | Once-per-session overlays: the repository map and detected project ch… |
| `Harness/agent/request_assembly.rs` | 199 | 199 | 44 | 0 | PORT | P2 | YeetCore/Agent |  | anyhow, serde_json |  | Per-attempt tool envelope selection and request assembly. |
| `Harness/agent/session.rs` | 110 | 110 | 7 | 0 | PORT | P2 | YeetCore/Agent |  | anyhow, uuid |  | Session-runtime binding and cache-continuity lifecycle. |
| `Harness/agent/session_controls.rs` | 362 | 309 | 25 | 3 | PORT | P2 | YeetCore/Agent |  | anyhow, serde_json, uuid |  | Session-scoped history, attachments, environment controls, and Goal r… |
| `Harness/agent/tool_discovery.rs` | 293 | 222 | 11 | 3 | PORT | P2 | YeetCore/Agent |  | serde_json |  | Which tool schemas are attached to a request. |
| `Harness/agent/tool_protocol.rs` | 1042 | 853 | 6 | 6 | PORT | P2 | YeetCore/Agent |  | serde_json, uuid |  | Normalization and recovery for model/tool protocol messages. |
| `Harness/agent/tool_round.rs` | 309 | 309 | 35 | 0 | PORT | P2 | YeetCore/Agent |  | anyhow, serde_json |  | Dispatch tool calls and append their results to the model history. |
| `Harness/agent/turn_setup.rs` | 386 | 307 | 19 | 3 | PORT | P2 | YeetCore/Agent |  | serde_json, tempfile |  | Per-turn setup: record the user message and assemble the stable conte… |
| `Harness/agent/turn_state.rs` | 1012 | 844 | 24 | 4 | PORT | P2 | YeetCore/Agent |  | serde_json |  | Cross-window execution truth for one agent turn. |
| `Harness/agent/turn_state/write_observation_tests.rs` | 38 | 38 | 0 | 1 | PORT | P2 | YeetCore/Agent |  | serde_json |  |  |
| `Harness/agents/actions.rs` | 227 | 208 | 1 | 1 | PORT | P6 | YeetCore/Agents |  | serde, serde_json | multi-agent groups, supervisor, scheduler | Harness commands shared by run hosts and frontends. |
| `Harness/agents/group/commands.rs` | 114 | 85 | 6 | 2 | PORT | P6 | YeetCore/Agents |  | anyhow, serde_json | multi-agent groups, supervisor, scheduler | The model-facing agent tools: schemas and argument parsing. |
| `Harness/agents/group/control_commands.rs` | 69 | 69 | 8 | 0 | PORT | P6 | YeetCore/Agents |  | serde_json | multi-agent groups, supervisor, scheduler | Main-Agent facing Group Agent lifecycle operations. |
| `Harness/agents/group/mod.rs` | 24 | 22 | 7 | 0 | PORT | P6 | YeetCore/Agents |  |  | multi-agent groups, supervisor, scheduler | Agent Group: the live set of delegated members, their tasks, and the |
| `Harness/agents/group/policy.rs` | 39 | 39 | 4 | 0 | PORT | P6 | YeetCore/Agents |  |  | multi-agent groups, supervisor, scheduler | User-configurable Agent Group behavior policy. |
| `Harness/agents/group/runtime.rs` | 725 | 721 | 37 | 0 | PORT | P6 | YeetCore/Agents |  | anyhow, chrono | multi-agent groups, supervisor, scheduler | The live Agent Group: launches members on dedicated threads, routes |
| `Harness/agents/group/scheduler.rs` | 78 | 42 | 2 | 1 | PORT | P6 | YeetCore/Agents |  | anyhow | multi-agent groups, supervisor, scheduler | Enforces workspace write-safety policy for Agent Group members. |
| `Harness/agents/group/snapshot.rs` | 83 | 83 | 3 | 0 | PORT | P6 | YeetCore/Agents |  | serde_json | multi-agent groups, supervisor, scheduler | Projections of group state for frontends, persistence, and tool resul… |
| `Harness/agents/group/state.rs` | 283 | 283 | 44 | 0 | PORT | P6 | YeetCore/Agents |  | chrono, serde, uuid | multi-agent groups, supervisor, scheduler | Agent Group state: serializable membership, tasks, and usage, kept ap… |
| `Harness/agents/group/tests.rs` | 454 | 454 | 0 | 10 | PORT | P6 | YeetCore/Agents |  | anyhow, serde_json | multi-agent groups, supervisor, scheduler | Group lifecycle tests with scripted runners in place of coordinators. |
| `Harness/agents/group/worker.rs` | 321 | 321 | 6 | 0 | PORT | P6 | YeetCore/Agents |  | anyhow | multi-agent groups, supervisor, scheduler | The member thread: owns one runner, executes inbox messages one at a |
| `Harness/agents/group/workspace.rs` | 14 | 14 | 1 | 0 | PORT | P6 | YeetCore/Agents |  | serde | multi-agent groups, supervisor, scheduler | Workspace write policy for group members. |
| `Harness/agents/handle.rs` | 581 | 581 | 14 | 0 | PORT | P6 | YeetCore/Agents |  | anyhow, serde_json | multi-agent groups, supervisor, scheduler | Narrow access to either Group Agent lifecycle controls or coordinator… |
| `Harness/agents/member/mod.rs` | 14 | 14 | 3 | 0 | PORT | P6 | YeetCore/Agents |  |  | multi-agent groups, supervisor, scheduler | Group member identity: roles, capabilities, role-specific prompting, … |
| `Harness/agents/member/model.rs` | 89 | 89 | 17 | 0 | PORT | P6 | YeetCore/Agents |  | anyhow, serde | multi-agent groups, supervisor, scheduler | Member identity and roles, plus the tool capabilities each role is de… |
| `Harness/agents/member/prompt.rs` | 31 | 21 | 2 | 1 | PORT | P6 | YeetCore/Agents |  |  | multi-agent groups, supervisor, scheduler | Prompt and reasoning defaults for delegated worker members. |
| `Harness/agents/member/runtime.rs` | 263 | 263 | 16 | 0 | PORT | P6 | YeetCore/Agents |  | anyhow | multi-agent groups, supervisor, scheduler | Live execution resources for one member: its coordinator and run loop. |
| `Harness/agents/mod.rs` | 21 | 19 | 9 | 0 | PORT | P6 | YeetCore/Agents |  |  | multi-agent groups, supervisor, scheduler | Process-wide runtime agent state, independent of providers and fronte… |
| `Harness/agents/registry.rs` | 172 | 172 | 10 | 0 | PORT | P6 | YeetCore/Agents |  | anyhow | multi-agent groups, supervisor, scheduler |  |
| `Harness/agents/runtime/factory.rs` | 94 | 94 | 4 | 0 | PORT | P6 | YeetCore/Agents |  | anyhow | multi-agent groups, supervisor, scheduler | Builds independent `AgentCoordinator` instances with fresh history and |
| `Harness/agents/runtime/mod.rs` | 8 | 8 | 2 | 0 | PORT | P6 | YeetCore/Agents |  |  | multi-agent groups, supervisor, scheduler | Execution resources shared by primary and delegated agents: coordinat… |
| `Harness/agents/runtime/run_manager.rs` | 103 | 72 | 6 | 2 | PORT | P6 | YeetCore/Agents |  |  | multi-agent groups, supervisor, scheduler | Run-keyed cancellation ownership. |
| `Harness/agents/state.rs` | 33 | 33 | 13 | 0 | PORT | P6 | YeetCore/Agents |  | serde, uuid | multi-agent groups, supervisor, scheduler |  |
| `Harness/agents/supervisor.rs` | 108 | 108 | 13 | 0 | PORT | P6 | YeetCore/Agents |  | anyhow | multi-agent groups, supervisor, scheduler | Backend-facing owner of Agent Group runtimes. |
| `Harness/agents/task/mod.rs` | 5 | 5 | 1 | 0 | PORT | P6 | YeetCore/Agents |  |  | multi-agent groups, supervisor, scheduler | Delegated work units, independent of the members that execute them. |
| `Harness/agents/task/model.rs` | 109 | 96 | 20 | 1 | PORT | P6 | YeetCore/Agents |  | serde, uuid | multi-agent groups, supervisor, scheduler | Task identity, lifecycle states, and requested (not yet admitted) wor… |
| `Harness/agents/tests.rs` | 50 | 50 | 0 | 2 | PORT | P6 | YeetCore/Agents |  | anyhow | multi-agent groups, supervisor, scheduler |  |
| `Harness/core/detached_requests.rs` | 75 | 58 | 4 | 1 | DECIDE | P2 | YeetCore/Providers | D1 |  |  | Bridge requests issued by detached (background) agent threads. |
| `Harness/core/mcp_runtime.rs` | 51 | 51 | 5 | 0 | PORT | P6 | YeetCore/MCP |  | anyhow, serde_json |  |  |
| `Harness/core/provider_bridge.rs` | 1062 | 1049 | 65 | 0 | DECIDE | P2 | YeetCore/Providers | D1 | anyhow, serde, serde_json | bridge to the RuntimeSource sidecar | ProviderBridge: the Rust side of the Rust <-> Node provider transport. |
| `Harness/core/runtime.rs` | 113 | 113 | 5 | 0 | DECIDE | P2 | YeetCore/Providers | D1 | anyhow | node_executable(), bundled yeet-runtime, YEET_RUNTIME=node | Locates the bundled JavaScript runtime and provider bridge executable… |
| `Harness/memory/capture.rs` | 237 | 237 | 2 | 0 | PORT | P2 | YeetCore/Memory |  | anyhow, chrono, rusqlite, serde_json, sha2, uuid |  | Deterministic post-commit capture. This ingests canonical text only; … |
| `Harness/memory/chunking.rs` | 54 | 54 | 5 | 0 | PORT | P2 | YeetCore/Memory |  | anyhow, serde |  | Deterministic UTF-8-safe source spans. Conservative character bounds … |
| `Harness/memory/cloud.rs` | 51 | 51 | 1 | 0 | PORT | P2 | YeetCore/Memory |  | anyhow, serde_json |  | Cloud profile validation sends only an explicit bundled non-sensitive… |
| `Harness/memory/embedding.rs` | 80 | 80 | 16 | 0 | PORT | P2 | YeetCore/Memory |  | anyhow, serde, serde_json, sha2 |  | Embedding identity and response validation. Privacy checks happen bef… |
| `Harness/memory/local.rs` | 192 | 153 | 5 | 1 | DECIDE | P2 | YeetCore/Memory | D3 | anyhow, candle_core, candle_nn, candle_transformers, serde_… | local embeddings; see crates column | CPU-native managed embeddings using pinned safetensors and tokenizer … |
| `Harness/memory/management.rs` | 316 | 316 | 18 | 0 | PORT | P2 | YeetCore/Memory |  | anyhow |  | Local-user management controller, separate from model tools and Remote |
| `Harness/memory/mod.rs` | 28 | 26 | 9 | 0 | PORT | P2 | YeetCore/Memory |  |  |  | Native memory persistence and policy. Model access is shared-only unt… |
| `Harness/memory/model_install.rs` | 326 | 301 | 28 | 1 | DECIDE | P2 | YeetCore/Memory | D3 | anyhow, fs2, serde, sha2, tempfile, ureq | downloads model files; each download needs approval | Pinned, checksum-verified local embedding artifacts. Downloads are ex… |
| `Harness/memory/retrieval.rs` | 329 | 329 | 8 | 0 | PORT | P2 | YeetCore/Memory |  | anyhow, rusqlite, serde, serde_json |  | Encoder-specific vector storage and bounded hybrid retrieval. No netw… |
| `Harness/memory/store.rs` | 631 | 631 | 19 | 0 | PORT | P2 | YeetCore/Memory |  | anyhow, chrono, rusqlite, serde_json, sha2, uuid |  | Canonical records and atomic lifecycle operations in private SQLite s… |
| `Harness/memory/tests.rs` | 496 | 496 | 0 | 7 | PORT | P2 | YeetCore/Memory |  | tempfile |  | Behavioral regression coverage for privacy, lifecycle and source inte… |
| `Harness/memory/types.rs` | 194 | 194 | 58 | 0 | PORT | P2 | YeetCore/Memory |  | anyhow, serde |  | Serializable memory contracts, validation and deliberately narrow aut… |
| `Harness/resources/files.rs` | 223 | 199 | 25 | 1 | PORT | P2 | YeetCore/Resources |  | serde, tempfile |  | Filesystem metadata and lightweight file inspection, independent of p… |
| `Harness/resources/git.rs` | 249 | 249 | 16 | 0 | PORT | P2 | YeetCore/Resources |  |  |  | Git resources with NUL-delimited paths and combined index/worktree ch… |
| `Harness/resources/mod.rs` | 16 | 16 | 4 | 0 | PORT | P2 | YeetCore/Resources |  |  |  | Harness-owned filesystem and Git resources. Application UI supplies s… |
| `Harness/resources/refresh.rs` | 64 | 64 | 4 | 0 | PORT | P2 | YeetCore/Resources |  |  |  | Nonblocking resource refresh. No application selection or presentatio… |
| `Harness/resources/review.rs` | 67 | 67 | 2 | 0 | PORT | P2 | YeetCore/Resources |  |  |  | Git review resource retrieval, including staged, untracked, renamed a… |
| `Harness/service/autonomy.rs` | 173 | 130 | 12 | 1 | PORT | P6 | YeetCore/Scheduler |  |  | verify against docs/SCHEDULED_TASKS.md | Autonomy and goal execution policy. |
| `Harness/service/bootstrap.rs` | 68 | 68 | 1 | 0 | PORT | P2 | YeetCore/Service |  |  |  | Initial live session state for a freshly spawned `HarnessService`. |
| `Harness/service/capabilities.rs` | 286 | 286 | 4 | 0 | PORT | P2 | YeetCore/Service |  |  |  | Harness capability discovery, toggling, and project-level persistence. |
| `Harness/service/commands.rs` | 758 | 758 | 7 | 0 | PORT | P2 | YeetCore/Service |  |  |  | Backend command routing, session-environment reporting, status output… |
| `Harness/service/debate_context.rs` | 333 | 333 | 4 | 0 | PORT | P6 | YeetCore/Debate | D18 | serde_json |  | Workspace grounding and subject discovery for debate runs. |
| `Harness/service/debate_runtime.rs` | 708 | 708 | 1 | 0 | PORT | P6 | YeetCore/Debate | D18 | anyhow, serde_json |  | Backend orchestration for the multi-stage debate workflow. |
| `Harness/service/events.rs` | 494 | 358 | 3 | 4 | PORT | P2 | YeetCore/Service |  |  |  | Agent-event projection. |
| `Harness/service/group_events.rs` | 107 | 107 | 1 | 0 | PORT | P2 | YeetCore/Service |  | serde_json |  | Bridges Agent Group state into live client snapshots and the durable |
| `Harness/service/input_context.rs` | 87 | 87 | 4 | 0 | PORT | P2 | YeetCore/Service |  | serde_json |  | Normalizes user-visible remote file and image attachment annotations. |
| `Harness/service/lifecycle.rs` | 449 | 449 | 11 | 0 | PORT | P2 | YeetCore/Service |  | anyhow |  | Session replacement, interruption, compaction, and backend shutdown. |
| `Harness/service/persistence.rs` | 173 | 173 | 11 | 0 | PORT | P2 | YeetCore/Service |  |  |  | Session persistence coordination for the live backend session. |
| `Harness/service/replay.rs` | 212 | 162 | 10 | 3 | PORT | P2 | YeetCore/Service |  |  |  | Regenerate / edit-last replay of the latest visible top-level run. |
| `Harness/service/run.rs` | 735 | 577 | 11 | 3 | PORT | P2 | YeetCore/Service |  | serde_json, tempfile |  | Top-level run lifecycle: admission, execution, settlement and release. |
| `Harness/service/service_methods.rs` | 110 | 110 | 4 | 0 | PORT | P2 | YeetCore/Service |  |  |  |  |
| `Harness/service/settings.rs` | 605 | 605 | 18 | 0 | PORT | P2 | YeetCore/Service |  | url |  | Authentication, provider, project-setting, and sandbox commands. |
| `Harness/service/settings_support.rs` | 315 | 315 | 10 | 0 | PORT | P2 | YeetCore/Service |  |  |  | Pure configuration adapters used by backend settings commands. |
| `Harness/service/state.rs` | 744 | 619 | 37 | 6 | PORT | P2 | YeetCore/Service |  |  |  | Mutable conversation state owned by a backend runtime. |
| `Harness/service/sync.rs` | 119 | 119 | 15 | 0 | PORT | P2 | YeetCore/Service |  |  |  | Cross-runtime plumbing: waking the daemon on published state, sharing… |
| `Harness/service/tasks.rs` | 63 | 63 | 2 | 0 | PORT | P2 | YeetCore/Service |  |  |  |  |
| `Harness/service/titles.rs` | 228 | 181 | 10 | 1 | PORT | P2 | YeetCore/Service |  |  |  | Automatic and fallback titles for persisted sessions. |
| `Harness/service/transport.rs` | 193 | 193 | 11 | 0 | PORT | P6 | YeetCore/Service |  | anyhow, dirs, serde_json | daemon client transport | Harness-event creation and concise tool-activity presentation. |
| `Harness/session_store/events.rs` | 217 | 217 | 7 | 0 | PORT | P2 | YeetCore/Session |  | serde, serde_json | on-disk format compatibility | Append-only session event log. |
| `Harness/session_store/export.rs` | 224 | 224 | 6 | 0 | PORT | P2 | YeetCore/Session |  | serde_json, tar | tar export needs a tar writer (D4 scope) | Session export and archival. |
| `Harness/session_store/locking.rs` | 56 | 56 | 4 | 0 | PORT | P2 | YeetCore/Session |  |  | on-disk format compatibility | Cross-process store and session file locks. |
| `Harness/session_store/migration.rs` | 189 | 189 | 6 | 0 | PORT | P2 | YeetCore/Session |  | serde_json | on-disk format compatibility | Legacy layout readers and opportunistic migration. |
| `Harness/session_store/objects.rs` | 186 | 186 | 9 | 0 | PORT | P2 | YeetCore/Session |  |  | on-disk format compatibility | Content-addressed semantic components and the manifest commit point. |
| `Harness/session_store/workspace.rs` | 246 | 246 | 25 | 0 | PORT | P2 | YeetCore/Session |  | serde, serde_json | on-disk format compatibility | Stable workspace identity and resolution. |
| `Harness/tools/artifact_output.rs` | 175 | 164 | 4 | 1 | PORT | P3 | YeetCore/Tools |  | anyhow, serde_json |  | Bounds artifact text sent to the model, including single-line data fi… |
| `Harness/tools/artifact_stream.rs` | 257 | 224 | 2 | 1 | PORT | P3 | YeetCore/Tools |  | anyhow, serde_json, tempfile |  | Streaming artifact paging/search: large transcripts and single lines … |
| `Harness/tools/auto_check.rs` | 50 | 50 | 2 | 0 | PORT | P3 | YeetCore/Tools |  |  |  | Runtime-initiated verification commands. |
| `Harness/tools/bridge_handle.rs` | 208 | 201 | 28 | 0 | PORT | P2 | YeetCore/Tools |  | anyhow, serde_json |  | Owns lazy provider-bridge startup, reuse, restart, and shutdown for t… |
| `Harness/tools/capability_runtime.rs` | 232 | 232 | 4 | 0 | PORT | P2 | YeetCore/Tools |  |  |  | Runtime activation and deactivation for Skills, MCP servers, and work… |
| `Harness/tools/catalog.rs` | 289 | 198 | 26 | 3 | PORT | P2 | YeetCore/Tools |  | tempfile |  | Tool catalog: model-facing schemas, activation state and routing look… |
| `Harness/tools/computer_use.rs` | 40 | 40 | 2 | 0 | DECIDE | P3 | YeetCore/Tools | D14 | anyhow, serde_json | thin dispatcher to the provider bridge | First-party Open Computer Use execution for the Yeet tool registry. |
| `Harness/tools/context.rs` | 195 | 162 | 19 | 1 | PORT | P2 | YeetCore/Tools |  | tempfile |  | Shared execution context for tool calls. |
| `Harness/tools/definitions.rs` | 496 | 496 | 6 | 0 | PORT | P2 | YeetCore/Tools |  | serde_json | tool definitions are a compatibility contract | Built-in tool schemas exposed to the model runtime. |
| `Harness/tools/edit_lock.rs` | 103 | 69 | 2 | 1 | PORT | P3 | YeetCore/Tools |  | anyhow, fs2, sha2, tempfile |  | Cross-process serialization of structured edit transactions. |
| `Harness/tools/editing.rs` | 1212 | 1107 | 7 | 3 | PORT | P3 | YeetCore/Tools |  | anyhow, serde_json, tempfile |  | Structured editing and shared workspace-read cache maintenance. |
| `Harness/tools/environment.rs` | 165 | 165 | 8 | 0 | PORT | P3 | YeetCore/Tools |  | anyhow |  | Session working-directory, context-root, and filesystem-scope control… |
| `Harness/tools/evidence.rs` | 183 | 90 | 25 | 3 | PORT | P3 | YeetCore/Tools |  |  |  | Owns model-visible tool evidence and task-scoped source provenance. |
| `Harness/tools/external.rs` | 66 | 66 | 1 | 0 | PORT | P3 | YeetCore/Tools |  |  |  | Executor for activated external tools: Skills, MCP and Workers. |
| `Harness/tools/io.rs` | 1139 | 1137 | 18 | 0 | PORT | P3 | YeetCore/Tools |  | ignore, regex, serde_json, sha2 | gitignore semantics via the ignore crate need a faithful port | Built-in workspace, web, document, data, and Skill-script tool handle… |
| `Harness/tools/io/tests.rs` | 812 | 812 | 0 | 16 | PORT | P3 | YeetCore/Tools (fixtures) |  | serde_json, tempfile | tests become fixtures | Regression tests for workspace I/O tools staying sidecar-free for rea… |
| `Harness/tools/memory.rs` | 211 | 211 | 2 | 0 | PORT | P2 | YeetCore/Tools |  | anyhow, serde_json |  | Native memory tools never inherit local administrative authority. All… |
| `Harness/tools/paths.rs` | 160 | 160 | 3 | 0 | PORT | P1 | YeetCore/Tools |  | anyhow, sha2 | path confinement; must fail closed | Filesystem-boundary checks and workspace revision fingerprints. |
| `Harness/tools/repo_map.rs` | 380 | 337 | 10 | 1 | PORT | P3 | YeetCore/Tools |  | sha2 |  | Compact, ranked repository outline for the model's turn context. |
| `Harness/tools/service_backends.rs` | 159 | 91 | 6 | 1 | PORT | P2 | YeetCore/Tools |  | tempfile |  | Runtime routing for semantic services that can run inside Yeet or thr… |
| `Harness/tools/session_capabilities.rs` | 58 | 58 | 4 | 0 | PORT | P2 | YeetCore/Tools |  |  |  | Session-scoped explicit skill attachment behavior. |
| `Harness/tools/session_tools.rs` | 42 | 42 | 1 | 0 | PORT | P2 | YeetCore/Tools |  |  |  | Artifact tools: read-only views over bounded, externalized tool outpu… |
| `Harness/tools/shell_jobs.rs` | 1241 | 844 | 40 | 8 | PORT | P3 | YeetCore/Shell | D7, D11 | libc, serde_json, tempfile, uuid | POSIX job control via libc; above the source_layout target (D11) | Session-owned detached commands. Workers retain bounded output and ar… |
| `Harness/tools/shell_runtime.rs` | 1234 | 1234 | 7 | 5 | PORT | P3 | YeetCore/Shell | D7 | anyhow, dirs, serde_json, tempfile, uuid |  | Shell-tool execution, routing, and deterministic output summarization. |
| `Harness/tools/spec.rs` | 597 | 520 | 19 | 3 | PORT | P2 | YeetCore/Tools |  |  | tool JSON schemas are a compatibility contract | One authoritative row per built-in tool. |
| `Harness/tools/support.rs` | 535 | 508 | 43 | 1 | PORT | P2 | YeetCore/Tools |  | anyhow, serde_json, sha2, tempfile, url, uuid |  | Shared state and helper routines used by the tool registry coordinato… |
| `Harness/tools/symbol_tools.rs` | 134 | 134 | 2 | 0 | PORT | P3 | YeetCore/Tools | D5 |  | tool surface; backend depends on D5 | Read-only `outline` and `find_symbol` tools over tree-sitter declarat… |
| `Harness/tools/symbols.rs` | 300 | 258 | 13 | 1 | DECIDE | P3 | YeetCore/Tools | D5 | tree_sitter, tree_sitter_javascript, tree_sitter_rust, tree… | tree-sitter symbol extraction; YeetCore uses a lexer (Symbols.swift) | Read-only declaration outlines and identifier lookups backed by tree-… |
| `Harness/tools/syntax_edit.rs` | 839 | 689 | 2 | 3 | DECIDE | P3 | YeetCore/Tools | D5 | anyhow, serde_json, tree_sitter, tree_sitter_c, tree_sitter… | tree-sitter syntax-aware edits |  |
| `Harness/tools/text_edit.rs` | 771 | 667 | 3 | 5 | PORT | P3 | YeetCore/Tools |  | anyhow, serde_json |  | Text-anchored edits: exact string replacement and Codex-style patches. |
| `Harness/tools/token_efficiency.rs` | 234 | 155 | 7 | 1 | PORT | P3 | YeetCore/Tools |  | anyhow, serde_json, tempfile |  | Cross-tool token-efficiency policy for output bounds and deferred ext… |
| `UI/actions.rs` | 95 | 32 | 2 | 1 | PORT | P5 | YeetTUI/Model (Swift) |  | serde, serde_json | platform-neutral view model; state moves to Swift | Application actions independent of input devices and visual framework… |
| `UI/agents.rs` | 10 | 8 | 2 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  |  | platform-neutral view model; state moves to Swift | Agent group application state, controls and content shared by native … |
| `UI/agents/projection.rs` | 335 | 335 | 5 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde_json | platform-neutral view model; state moves to Swift | Application-authored view content, status, controls and layout semant… |
| `UI/agents/state.rs` | 165 | 165 | 4 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  |  | platform-neutral view model; state moves to Swift | Agent UI transitions and runtime command effects. |
| `UI/agents/tests.rs` | 152 | 152 | 0 | 3 | PORT | P5 | YeetTUI/Model (Swift) |  | serde_json | platform-neutral view model; state moves to Swift |  |
| `UI/agents/types.rs` | 154 | 154 | 76 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift | Serializable application concepts for the Agent Group view. |
| `UI/agents_session.rs` | 118 | 93 | 14 | 1 | PORT | P5 | YeetTUI/Model (Swift) |  | serde, serde_json | platform-neutral view model; state moves to Swift | Per-application agent UI projection and delivery-safe state checkpoin… |
| `UI/application.rs` | 105 | 59 | 7 | 1 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift | Actual application view orchestration, independent of native renderin… |
| `UI/application_session.rs` | 1170 | 879 | 79 | 8 | PORT | P5 | YeetTUI/Model (Swift) |  | serde, serde_json | platform-neutral view model; state moves to Swift | One application controller for native and Remote hosts. |
| `UI/composer.rs` | 8 | 6 | 2 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  |  | platform-neutral view model; state moves to Swift | Application-owned composer controls, submission policy and interactio… |
| `UI/composer/state.rs` | 473 | 473 | 7 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift |  |
| `UI/composer/tests.rs` | 212 | 212 | 0 | 4 | PORT | P5 | YeetTUI/Model (Swift) |  |  | platform-neutral view model; state moves to Swift |  |
| `UI/composer/types.rs` | 196 | 196 | 77 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift |  |
| `UI/composer_session.rs` | 88 | 88 | 13 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde, serde_json | platform-neutral view model; state moves to Swift | Per-application composer projection and delivery-safe interaction che… |
| `UI/conversation.rs` | 14 | 12 | 5 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  |  | platform-neutral view model; state moves to Swift | Transcript structure, disclosure state and actions authored once for … |
| `UI/conversation/compact.rs` | 476 | 476 | 7 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde_json | platform-neutral view model; state moves to Swift | Compact work labels for constrained conversation presentations. |
| `UI/conversation/projection.rs` | 779 | 779 | 3 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde_json | platform-neutral view model; state moves to Swift | One transcript ordering and visibility policy; adapters only paint it… |
| `UI/conversation/readable.rs` | 129 | 112 | 1 | 1 | PORT | P5 | YeetTUI/Model (Swift) |  | serde_json | platform-neutral view model; state moves to Swift | Readable fallback for structured tools without a specialized rich pro… |
| `UI/conversation/rich.rs` | 820 | 517 | 1 | 5 | PORT | P5 | YeetTUI/Model (Swift) |  | serde_json | platform-neutral view model; state moves to Swift | Semantic projection of tool arguments and results into specialized de… |
| `UI/conversation/state.rs` | 178 | 178 | 11 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift | Stable disclosure and work-selection state independent of native row … |
| `UI/conversation/tests.rs` | 739 | 739 | 0 | 13 | PORT | P5 | YeetTUI/Model (Swift) |  | serde_json | platform-neutral view model; state moves to Swift |  |
| `UI/conversation/tools.rs` | 440 | 419 | 3 | 1 | PORT | P5 | YeetTUI/Model (Swift) |  | serde_json | platform-neutral view model; state moves to Swift | Shared tool trace copy and semantic details, preserved from the worki… |
| `UI/conversation/types.rs` | 652 | 652 | 174 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift | Shared transcript controls and semantic view descriptions. |
| `UI/conversation_session.rs` | 124 | 124 | 17 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde, serde_json | platform-neutral view model; state moves to Swift | Shared transcript intent and delivery-safe command checkpoints. |
| `UI/diff.rs` | 64 | 42 | 13 | 1 | PORT | P5 | YeetTUI/Model (Swift) |  | serde, serde_json | platform-neutral view model; state moves to Swift | Semantic actions for the shared Diff resource view. |
| `UI/home/content.rs` | 254 | 254 | 23 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | chrono, serde | platform-neutral view model; state moves to Swift |  |
| `UI/home/mod.rs` | 337 | 223 | 24 | 2 | PORT | P5 | YeetTUI/Model (Swift) |  | serde_json | platform-neutral view model; state moves to Swift | Shared Home composition and interaction. Resources are supplied by Ha… |
| `UI/home/recent.rs` | 45 | 45 | 8 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | chrono | platform-neutral view model; state moves to Swift |  |
| `UI/home/types.rs` | 89 | 89 | 36 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift | Owned, platform-neutral Home projection and stable actions. |
| `UI/mod.rs` | 30 | 30 | 21 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  |  | platform-neutral view model; state moves to Swift | Platform-independent application structure and interaction. |
| `UI/navigation.rs` | 332 | 248 | 32 | 2 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift | Shared navigation state and interaction policy. Native input, geometr… |
| `UI/presentation.rs` | 67 | 44 | 2 | 2 | PORT | P5 | YeetTUI/Model (Swift) |  | chrono | platform-neutral view model; state moves to Swift | Human-readable provider labels and quota countdowns; identifiers stay… |
| `UI/settings.rs` | 8 | 6 | 2 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  |  | platform-neutral view model; state moves to Swift | Shared Settings root: application sections, controls and interaction … |
| `UI/settings/projection.rs` | 533 | 533 | 1 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  |  | platform-neutral view model; state moves to Swift |  |
| `UI/settings/state.rs` | 276 | 276 | 8 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift |  |
| `UI/settings/tests.rs` | 230 | 230 | 0 | 5 | PORT | P5 | YeetTUI/Model (Swift) |  |  | platform-neutral view model; state moves to Swift |  |
| `UI/settings/types.rs` | 146 | 146 | 54 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift |  |
| `UI/settings_session.rs` | 88 | 88 | 14 | 0 | PORT | P5 | YeetTUI/Model (Swift) |  | serde, serde_json | platform-neutral view model; state moves to Swift | Per-application settings projection and delivery-safe interaction che… |
| `UI/shell.rs` | 362 | 264 | 26 | 2 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift | Shared application shell interaction and layout semantics. |
| `UI/surfaces.rs` | 115 | 92 | 17 | 1 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift | Platform-independent view instances and their selection lifecycle. |
| `UI/theme.rs` | 792 | 756 | 54 | 1 | PORT | P5 | YeetTUI/Model (Swift) |  |  | platform-neutral view model; state moves to Swift | Pure semantic application theme projection. Resource I/O belongs to H… |
| `UI/toolbar.rs` | 619 | 411 | 45 | 3 | PORT | P5 | YeetTUI/Model (Swift) |  | serde | platform-neutral view model; state moves to Swift | Ordered application controls; native widgets, focus and geometry stay… |
| `UI/workbench.rs` | 193 | 164 | 15 | 1 | PORT | P5 | YeetTUI/Model (Swift) |  | serde, serde_json | platform-neutral view model; state moves to Swift | Declarative workbench controls. Platforms place and paint these contr… |
| `Platforms/mod.rs` | 2 | 2 | 1 | 0 | REPLACE | P5 | Swift/C module wiring for the TUI platform |  |  | compiled by lib.rs via #[path]; added to the inventory in this phase | Platform adapters translate shared UI intent into native presentation… |
| `Platforms/tui/app.rs` | 1618 | 1609 | 133 | 0 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow, crossterm, ratatui | app state; see section 13.1 for size |  |
| `Platforms/tui/app/actions.rs` | 17 | 17 | 1 | 0 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow |  | Terminal adapter for shared intents; domain modules never depend on A… |
| `Platforms/tui/app/agent_group.rs` | 170 | 130 | 5 | 1 | PORT | P5 | YeetTUI/State (Swift) |  | crossterm |  | Agent Group settings panel for session availability and member coordi… |
| `Platforms/tui/app/agents.rs` | 310 | 191 | 14 | 1 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow, crossterm, ratatui |  | Agent view (`Mode::Agents`): the active Agent Group's rail selection, |
| `Platforms/tui/app/attachments.rs` | 228 | 166 | 5 | 3 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow, serde_json, tempfile, url, uuid |  | Terminal drops are delivered as pasted path text, not native file eve… |
| `Platforms/tui/app/chat.rs` | 346 | 346 | 3 | 0 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow |  | Chat focus, keyboard commands, and composer editing. |
| `Platforms/tui/app/composer.rs` | 225 | 181 | 4 | 1 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow |  | Native editor identity and shared composer delivery. Cursor/history r… |
| `Platforms/tui/app/diff.rs` | 602 | 367 | 33 | 3 | PORT | P5 | YeetTUI/State (Swift) |  | crossterm, ratatui, tempfile |  | Git-backed resource review state. |
| `Platforms/tui/app/files.rs` | 639 | 490 | 42 | 4 | PORT | P5 | YeetTUI/State (Swift) |  | crossterm, tempfile |  | Keyboard-driven file browser view (`Mode::Files`). |
| `Platforms/tui/app/home.rs` | 409 | 265 | 13 | 3 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow, crossterm, ratatui, tempfile |  |  |
| `Platforms/tui/app/input.rs` | 244 | 244 | 20 | 0 | REPLACE | P4 | C input decoder feeding a Swift keymap |  |  | terminal event decoding |  |
| `Platforms/tui/app/keymap.rs` | 270 | 250 | 16 | 1 | PORT | P5 | YeetTUI/State (Swift) |  | crossterm | terminal key codes replaced by a Swift key enum | Key -> action layer. Views ask the keymap what an event means and then |
| `Platforms/tui/app/memories.rs` | 447 | 352 | 13 | 1 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow, ratatui, serde_json, tempfile |  | Local terminal memory-manager input. No protected state is sent throu… |
| `Platforms/tui/app/navigation.rs` | 757 | 449 | 17 | 6 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow, crossterm, ratatui, tempfile |  | Navigation shared by the workbench launcher, tabs, keyboard and mouse. |
| `Platforms/tui/app/selection.rs` | 752 | 752 | 24 | 0 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow, crossterm |  | Conversation-view mouse selection, scoped context menu, and clipboard… |
| `Platforms/tui/app/session_management.rs` | 339 | 226 | 12 | 3 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow |  | Native session management input. Persistence stays in Harness command… |
| `Platforms/tui/app/settings.rs` | 886 | 844 | 35 | 1 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow |  | Provider, settings, sandbox, and related popup interaction behavior. |
| `Platforms/tui/app/sidebar.rs` | 133 | 92 | 2 | 1 | PORT | P5 | YeetTUI/State (Swift) |  | crossterm |  | Keyboard navigation for the session sidebar (chat view, empty compose… |
| `Platforms/tui/app/tasks.rs` | 419 | 334 | 22 | 1 | PORT | P5 | YeetTUI/State (Swift) |  | anyhow, chrono, ratatui, tempfile, uuid |  | Terminal-only input adapter. Task business logic remains in Harness. |
| `Platforms/tui/app/tests.rs` | 1415 | 1415 | 0 | 47 | PORT | P5 | YeetTUI/State (fixtures) |  | crossterm, serde_json, tempfile | state tests become fixtures | Tests for the parent module. |
| `Platforms/tui/kit/mod.rs` | 54 | 6 | 2 | 2 | REPLACE | P4 | C draw primitives |  | ratatui | widget kit | Terminal geometry and native controls over shared UI surface state. |
| `Platforms/tui/kit/surfaces.rs` | 101 | 101 | 16 | 0 | REPLACE | P4 | C draw primitives |  | ratatui | widget kit |  |
| `Platforms/tui/kit/widgets.rs` | 67 | 67 | 9 | 0 | REPLACE | P4 | C draw primitives |  | ratatui | widget kit |  |
| `Platforms/tui/mod.rs` | 11 | 11 | 5 | 0 | REPLACE | P5 | Swift/C module layout |  |  | module wiring | Terminal frontend: state, interaction, rendering, and terminal lifecy… |
| `Platforms/tui/runtime.rs` | 689 | 602 | 2 | 4 | REPLACE | P4 | C TUI core: terminal setup, input thread, resize … |  | anyhow, base64, crossterm, libc, ratatui | event loop; resize arrives as crossterm Event::Resize (no signal handler in the Rust sources) | Native terminal lifecycle and legacy remote terminal event loops. |
| `Platforms/tui/ui.rs` | 17 | 15 | 4 | 0 | REPLACE | P5 | Swift view model plus C draw |  |  |  | Native ratatui UI facade. View implementation lives in `Platforms/tui… |
| `Platforms/tui/ui/components/chrome.rs` | 140 | 140 | 1 | 0 | REPLACE | P5 | Swift view model then C draw |  | ratatui | golden frame fixtures replace render tests | Minimal terminal-native framing layered around the conversation surfa… |
| `Platforms/tui/ui/components/composer.rs` | 141 | 105 | 2 | 1 | REPLACE | P5 | Swift view model then C draw |  | ratatui | golden frame fixtures replace render tests | Composer surface: a borderless prompt row (`›` marker, text, caret). |
| `Platforms/tui/ui/components/mod.rs` | 5 | 5 | 4 | 0 | REPLACE | P5 | Swift view model then C draw |  |  | golden frame fixtures replace render tests | Shared shell components used by views and the main renderer. |
| `Platforms/tui/ui/components/status.rs` | 237 | 237 | 4 | 0 | REPLACE | P5 | Swift view model then C draw |  | chrono, ratatui | golden frame fixtures replace render tests | One-row status bar: working directory on the left, model and context … |
| `Platforms/tui/ui/components/tabbar.rs` | 248 | 248 | 3 | 0 | REPLACE | P5 | Swift view model then C draw |  | chrono, ratatui | golden frame fixtures replace render tests | One-row tab bar shared by the session and files views: home, the sess… |
| `Platforms/tui/ui/dialogs/agent_group.rs` | 105 | 105 | 1 | 0 | REPLACE | P5 | Swift view model then C draw |  |  | golden frame fixtures replace render tests | Agent Group settings panel: session availability and delegation. |
| `Platforms/tui/ui/dialogs/capabilities.rs` | 363 | 328 | 2 | 2 | REPLACE | P5 | Swift view model then C draw |  |  | golden frame fixtures replace render tests | Capability browser, status summaries, and detail dialog rendering. |
| `Platforms/tui/ui/dialogs/memories.rs` | 253 | 253 | 1 | 0 | REPLACE | P5 | Swift view model then C draw |  |  | golden frame fixtures replace render tests | Local-only terminal projection. Never publish these rows in Remote/sh… |
| `Platforms/tui/ui/dialogs/mod.rs` | 1332 | 1332 | 19 | 0 | REPLACE | P5 | Swift view model then C draw |  | ratatui | golden frame fixtures replace render tests | Modal dialogs and settings forms. |
| `Platforms/tui/ui/dialogs/navigation.rs` | 408 | 408 | 11 | 0 | REPLACE | P5 | Swift view model then C draw |  |  | golden frame fixtures replace render tests | Model, Goal, session, and reasoning navigation dialogs. |
| `Platforms/tui/ui/dialogs/session_management.rs` | 73 | 73 | 1 | 0 | REPLACE | P5 | Swift view model then C draw |  |  | golden frame fixtures replace render tests |  |
| `Platforms/tui/ui/dialogs/status.rs` | 428 | 428 | 1 | 0 | REPLACE | P5 | Swift view model then C draw |  | chrono, ratatui | golden frame fixtures replace render tests | Status and provider-usage dialog presentation. |
| `Platforms/tui/ui/dialogs/tasks.rs` | 188 | 188 | 1 | 0 | REPLACE | P5 | Swift view model then C draw |  |  | golden frame fixtures replace render tests |  |
| `Platforms/tui/ui/render.rs` | 375 | 334 | 1 | 2 | REPLACE | P5 | Swift view model then C draw |  | ratatui | golden frame fixtures replace render tests | Existing app shell, composer, status, and overlay orchestration. |
| `Platforms/tui/ui/render_tests.rs` | 607 | 534 | 0 | 24 | REPLACE | P5 | Swift view model then C draw |  | chrono, ratatui, serde_json, tempfile | golden frame fixtures replace render tests | Cross-surface regressions for the terminal redesign. |
| `Platforms/tui/ui/shell.rs` | 477 | 438 | 6 | 3 | REPLACE | P5 | Swift view model then C draw |  | chrono, ratatui | golden frame fixtures replace render tests | Responsive application shell around the conversation. |
| `Platforms/tui/ui/support/icons.rs` | 139 | 139 | 11 | 0 | PORT | P5 | YeetTUI/Support (Swift) |  |  | layout and text decisions in Swift; drawing via C | Single source for TUI icons. Nerd Font glyphs by default; set |
| `Platforms/tui/ui/support/markdown.rs` | 904 | 853 | 2 | 3 | PORT | P5 | YeetTUI/Support (Swift) |  | ratatui | layout and text decisions in Swift; drawing via C | Markdown parsing into styled terminal lines, independent of applicati… |
| `Platforms/tui/ui/support/mod.rs` | 7 | 7 | 6 | 0 | PORT | P5 | YeetTUI/Support (Swift) |  |  | layout and text decisions in Swift; drawing via C | Shared UI presentation, responsive layout, and text/icon utilities. |
| `Platforms/tui/ui/support/responsive.rs` | 214 | 214 | 15 | 0 | PORT | P5 | YeetTUI/Support (Swift) |  | ratatui | layout and text decisions in Swift; drawing via C | Terminal-ratio aware layout decisions. |
| `Platforms/tui/ui/support/text.rs` | 299 | 299 | 7 | 0 | PORT | P5 | YeetTUI/Support (Swift) |  | ratatui | layout and text decisions in Swift; drawing via C | Terminal cell sizing, truncation, and styled wrapping. |
| `Platforms/tui/ui/support/theme.rs` | 247 | 247 | 39 | 0 | PORT | P5 | YeetTUI/Theme (Swift) |  | dark_light, ratatui | palette tokens; OS appearance detection replaced per OS (the 4.5:1 test is in UI/theme.rs) | Ratatui adapter for the shared Yeet theme engine. |
| `Platforms/tui/ui/support/yeet_brand.rs` | 55 | 55 | 1 | 0 | PORT | P5 | YeetTUI/Support (Swift) |  | ratatui | layout and text decisions in Swift; drawing via C | Responsive terminal wordmark and wordmark. |
| `Platforms/tui/ui/task/mod.rs` | 521 | 479 | 14 | 2 | REPLACE | P5 | Swift view model then C draw |  | ratatui | golden frame fixtures replace render tests | Consistent task state and persistent progress, independent of transcr… |
| `Platforms/tui/ui/task/tests.rs` | 319 | 319 | 0 | 8 | REPLACE | P5 | Swift view model then C draw |  | ratatui, serde_json, uuid | golden frame fixtures replace render tests | Regression coverage for turn boundaries, status precedence, and persi… |
| `Platforms/tui/ui/views/agents.rs` | 950 | 830 | 1 | 1 | REPLACE | P5 | Swift view model then C draw |  | chrono, crossterm, ratatui | golden frame fixtures replace render tests | Agent view: the active Agent Group as a rail of members, an activity |
| `Platforms/tui/ui/views/diff.rs` | 584 | 505 | 2 | 1 | REPLACE | P5 | Swift view model then C draw |  | ratatui | golden frame fixtures replace render tests | Git review: directory rail, unified patch, and a quiet file inspector. |
| `Platforms/tui/ui/views/files.rs` | 843 | 843 | 1 | 0 | REPLACE | P5 | Swift view model then C draw |  | chrono, ratatui | golden frame fixtures replace render tests | Full-screen keyboard file browser (`Mode::Files`). |
| `Platforms/tui/ui/views/home.rs` | 712 | 557 | 1 | 1 | REPLACE | P5 | Swift view model then C draw |  | chrono, crossterm, ratatui | golden frame fixtures replace render tests |  |
| `Platforms/tui/ui/views/mod.rs` | 75 | 75 | 7 | 0 | REPLACE | P5 | Swift view model then C draw |  | ratatui | golden frame fixtures replace render tests | View-specific renderers and the top-level view switcher. |
| `Platforms/tui/ui/views/session_picker.rs` | 286 | 286 | 1 | 0 | REPLACE | P5 | Swift view model then C draw |  | chrono, ratatui | golden frame fixtures replace render tests | Floating, grouped session picker for portrait terminals. |
| `Platforms/tui/ui/views/sessions.rs` | 736 | 715 | 5 | 0 | REPLACE | P5 | Swift view model then C draw |  | ratatui | golden frame fixtures replace render tests | Active session/conversation view. `Mode::Sessions` remains the sessio… |
| `Platforms/tui/ui/views/sessions/rich.rs` | 1184 | 722 | 2 | 7 | REPLACE | P5 | Swift view model then C draw |  | ratatui, serde_json | golden frame fixtures replace render tests | Terminal presentation of tool-specific details: diffs, shell sessions… |
| `Platforms/tui/ui/views/sessions/shared.rs` | 251 | 110 | 2 | 4 | REPLACE | P5 | Swift view model then C draw |  | serde_json | golden frame fixtures replace render tests | Native typography and row geometry for the shared transcript projecti… |
| `Platforms/tui/ui/views/sessions/tests.rs` | 218 | 218 | 0 | 5 | REPLACE | P5 | Swift view model then C draw |  | crossterm, ratatui, serde_json | golden frame fixtures replace render tests |  |
| `Platforms/tui/ui/views/sessions/tools.rs` | 877 | 400 | 9 | 11 | REPLACE | P5 | Swift view model then C draw |  | serde_json | golden frame fixtures replace render tests | Compact tool traces and backend operation summaries. |

### 13.1 Files over 1,200 total lines

- `src/shell.rs`: 2147 total lines, 1771 production lines
- `src/remote/websocket.rs`: 2130 total lines, 1588 production lines
- `src/mcp_server.rs`: 1824 total lines, 1186 production lines
- `src/remote.rs`: 1704 total lines, 1616 production lines
- `src/mcp_server/http.rs`: 1660 total lines, 1559 production lines
- `Platforms/tui/app.rs`: 1618 total lines, 1609 production lines
- `Platforms/tui/app/tests.rs`: 1415 total lines, 1415 production lines
- `src/debate.rs`: 1411 total lines, 1409 production lines
- `src/background.rs`: 1372 total lines, 1175 production lines
- `Platforms/tui/ui/dialogs/mod.rs`: 1332 total lines, 1332 production lines
- `src/web_search.rs`: 1319 total lines, 1166 production lines
- `src/mcp_server/daemon.rs`: 1311 total lines, 1311 production lines
- `Harness/session_store.rs`: 1302 total lines, 725 production lines
- `Harness/tools/shell_jobs.rs`: 1241 total lines, 844 production lines
- `Harness/tools/shell_runtime.rs`: 1234 total lines, 1234 production lines
- `src/platform.rs`: 1228 total lines, 1183 production lines
- `Harness/tools/editing.rs`: 1212 total lines, 1107 production lines

### 13.2 Files with no `//!` module doc in the first 80 lines

- `Harness/agent.rs`
- `Harness/agent/turn_state/write_observation_tests.rs`
- `Harness/agents/registry.rs`
- `Harness/agents/state.rs`
- `Harness/agents/tests.rs`
- `Harness/core/mcp_runtime.rs`
- `Harness/permission.rs`
- `Harness/sandbox.rs`
- `Harness/service.rs`
- `Harness/service/service_methods.rs`
- `Harness/service/tasks.rs`
- `Harness/session_store.rs`
- `Harness/tools.rs`
- `Harness/tools/syntax_edit.rs`
- `Harness/workers.rs`
- `Platforms/tui/app.rs`
- `Platforms/tui/app/home.rs`
- `Platforms/tui/app/input.rs`
- `Platforms/tui/kit/surfaces.rs`
- `Platforms/tui/kit/widgets.rs`
- `Platforms/tui/ui/dialogs/session_management.rs`
- `Platforms/tui/ui/dialogs/tasks.rs`
- `Platforms/tui/ui/views/home.rs`
- `Platforms/tui/ui/views/sessions/tests.rs`
- `UI/agents/tests.rs`
- `UI/composer/state.rs`
- `UI/composer/tests.rs`
- `UI/composer/types.rs`
- `UI/conversation/tests.rs`
- `UI/home/content.rs`
- `UI/home/recent.rs`
- `UI/settings/projection.rs`
- `UI/settings/state.rs`
- `UI/settings/tests.rs`
- `UI/settings/types.rs`
- `src/background.rs`
- `src/background/runtime_process.rs`
- `src/cli.rs`
- `src/config.rs`
- `src/edit.rs`
- `src/extensions.rs`
- `src/general.rs`
- `src/install.rs`
- `src/lib.rs`
- `src/main.rs`
- `src/mcp_server.rs`
- `src/mcp_server/attachments.rs`
- `src/mcp_server/auth.rs`
- `src/mcp_server/daemon.rs`
- `src/mcp_server/http.rs`
- `src/mcp_server/http/auth_support.rs`
- `src/platform.rs`
- `src/project_settings.rs`
- `src/remote.rs`
- `src/remote/assets.rs`
- `src/remote/lifecycle_tests.rs`
- `src/remote/protocol.rs`
- `src/remote/server.rs`
- `src/remote/websocket.rs`
- `src/sandbox_cli.rs`
- `src/shell.rs`
- `src/shell/selection.rs`
- `src/update.rs`
- `src/web_search.rs`
- `src/web_search/install.rs`
- `src/web_search/normalize.rs`
- `src/workbench/tests.rs`

