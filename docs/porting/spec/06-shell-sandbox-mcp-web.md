# Chapter 06 — Shell engine, sandbox, edit daemon, web search, MCP (server + client), request policy

Sources: `src/shell.rs`, `src/shell/{environment,log,parse,policy,selection}.rs`, `Harness/sandbox.rs`, `src/edit.rs` + `RuntimeSource/src/edit-backend/*`, `src/web_search.rs` + `src/web_search/{install,normalize,setup}.rs`, `src/mcp_server.rs` + `src/mcp_server/{attachments,auth,daemon,http,trace}.rs` + `src/mcp_server/http/{auth_support,runtime_support,wire}.rs`, `RuntimeSource/src/{mcp,mcp-auth,sse,request-policy}.ts`. Test modules omitted.

Method: §1–§12 are the prose specification (normative, derived from a full read); §13 is the verbatim non-test Rust source appendix, to be consulted for any literal string/table not inlined (source wins over prose on conflict; none known).

Contents: 1 sandbox policy · 2 shell engine · 3 shell policy decision table · 4 transcript log · 5 edit daemon · 6 web search/read · 7 Yeet MCP server · 8 MCP client · 9 request reasoning policy · 10 security · 11 porting · 12 UNVERIFIED · 13 appendix.

## 1. Sandbox policy (`Harness/sandbox.rs`) — complete behavior

### 1.1 Types
| Type | Definition |
|---|---|
| `SandboxMode` | `"sandboxed"` (default) \| `"unlimited"` (serde lowercase) |
| `WorkspaceRead` | `None` \| `All` \| `Paths(set<relative path>)` |
| `NetworkEndpoint` | `{host:lowercased string, port:u16\|null}`; ordered by (host, port) |
| `SandboxLimits` | `{wallTimeSeconds:u64, maxStdoutBytes, maxStderrBytes, maxMemoryBytes:u64, maxProcesses}` |
| `SandboxPolicy` (in-memory) | `mode, auto_approve, workspace_read, workspace_writable (never persisted; false on load), scratch_writable, network_allow:set, environment:map, secret_ids:set, limits, allowed_commands:set<Vec<string>>` |

Defaults (`SandboxPolicy::default`): mode sandboxed, auto_approve false, workspace_read None, workspace_writable false, scratch_writable **true**, empty network/env/secrets/commands, limits `{wallTimeSeconds:86400, maxStdoutBytes:1048576, maxStderrBytes:1048576, maxMemoryBytes:536870912, maxProcesses:32}`. `SandboxPolicy::unlimited()` (returned when no policy file exists): default + `mode=unlimited, auto_approve=true, workspace_read=All`.

### 1.2 Validation (exact error strings)
- Limits: wallTimeSeconds 1..=86400 → `invalid wallTimeSeconds`; maxStdoutBytes / maxStderrBytes 1..=67108864 → `invalid maxStdoutBytes` / `invalid maxStderrBytes`; maxMemoryBytes 67108864..=34359738368 → `invalid maxMemoryBytes`; maxProcesses 1..=1024 → `invalid maxProcesses`.
- `validate_relative_path(v)`: reject (`invalid workspace-relative path: {v}`) if empty, >4096 bytes, contains NUL or `\`, starts or ends with `/`, or any path component is not a plain name (`.`, `..`, empty). Returns v unchanged.
- `validate_command_rule(rule)`: 1..=8 words (`An allowed command needs one to eight words`); every word non-empty, ≤256 bytes, no NUL/CR/LF (`Allowed command words must be non-empty single-line text`).
- `validate_environment(map)`: key non-empty, first char `_` or ASCII letter, rest `_`/ASCII alnum (`invalid environment key: {key}`); value no NUL (`invalid environment value for {key}`).
- `validate_secret_id(v)`: 1..=128 bytes of ASCII alnum or `-._` (`invalid secret id: {v}`).
- `validate_host(h)`: (after ASCII-lowercasing) 1..=253 bytes, no leading/trailing `.`; each dot-label 1..=63 bytes, alnum at both ends, interior alnum or `-` (`invalid network host: {h}`).

### 1.3 On-disk: `<workspace>/.yeet/sandbox.json` (pretty JSON + trailing `\n`, mode 0600, dir 0700)
```json
{ "version": 1,
  "mode": "sandboxed",              // default "sandboxed" when absent
  "autoApprove": false,             // default false when absent
  "workspaceRead": {"mode":"none|all|paths", "paths":["src","docs"]},   // paths only for mode paths; required non-empty there
  "scratchWritable": true,
  "networkAllow": [{"host":"example.com","port":443}],   // port null = any
  "environment": {"KEY":"value"},
  "secretIDs": ["id"],              // alias "secretIds" accepted on read; written as secretIDs
  "limits": {"wallTimeSeconds":86400,"maxStdoutBytes":1048576,"maxStderrBytes":1048576,"maxMemoryBytes":536870912,"maxProcesses":32},
  "allowedCommands": [["cargo","build"]]   // omitted when empty
}
```
All of version, workspaceRead, scratchWritable, networkAllow, environment, secretIDs, limits are required; unknown fields anywhere (including inside workspaceRead and network entries) are rejected (`deny_unknown_fields`). Load algorithm: `.yeet` dir absent → `unlimited()`; dir symlink → `Refusing sandbox policy symlink: <path>`; file absent → `unlimited()`; file symlink → same error; parse failure → `Invalid sandbox policy: document does not match version 1 schema`; version≠1 → `Unsupported sandbox policy version: {n}`; workspaceRead.mode `none`/`all` with `paths` present → `workspaceRead.paths is only valid for paths mode`; `paths` missing → `workspaceRead.paths is required`; empty → `workspaceRead.paths must contain at least one path`; other mode → `invalid workspaceRead.mode: {m}`; each path through `validate_relative_path`; endpoints through `NetworkEndpoint::new`; env/secret/limit/rule validation as above; **legacy migration**: if limits equal exactly `{wallTimeSeconds:30, others default}` they are replaced by current defaults; finally `normalize_network` drops every port-specific endpoint whose host also has a port-less (wildcard) entry. Save: validates limits/env/secrets/rules, creates dir 0700, refuses symlinks, writes temp `.sandbox.json.<pid>.<uuid>.tmp` (0600) then atomic replace, then chmod 0600. A `Paths` set that is empty serializes as mode `none`. `reset` deletes the file (symlink refused).
Constructor: `SandboxStore::new(root)` canonicalizes (`Sandbox workspace root is not a directory: <root>`).

### 1.4 Policy intersection (`restricted_to(a, b)`, used with `trusted_maximum`, §2.4)
mode Unlimited only if both Unlimited; auto_approve = AND; workspace_writable AND; scratch_writable AND; secrets/allowed_commands = set intersection; environment = entries equal in both; limits = per-field min; network: for each lhs endpoint, find rhs endpoint with same host: ports (None,None)→lhs; (None,Some)→rhs; (Some,None)→lhs; equal ports→lhs; else dropped. WorkspaceRead: None∩x = None; All∩x = x; Paths∩Paths = for each pair keep the more specific of (left,right) when one contains the other (`p==root || p startswith root+"/"`), empty → None. `WorkspaceRead::allows(path)`: All true; None false; Paths: any root with `path==root || path startswith root/`.

## 2. Shell execution engine (`src/shell.rs`, macOS/Unix focus)

Windows (AppContainer via `io_harness`) and Linux (Landlock via the `nono` crate, helper subcommand `__linux-sandbox-shell`) backends exist in source; a macOS-only Swift port may omit them. Where behavior is shared it is specified here; platform-specific points are flagged.

### 2.1 Result and progress types (JSON camelCase)
`ShellResult{command, workingDirectory, exitCode:i32, succeeded, durationMilliseconds, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, stdout:string|null, stderr:string|null, finalWorkingDirectory?:string (omitted when none)}`. `stdout`/`stderr` are `null` when empty. `ShellProgressSnapshot{stdoutBytes, stderrBytes, stdoutTail:string|null, stderrTail:string|null}` (lossy UTF-8 of the ordered ring tail). `ShellProgress::new(tail_bytes)` clamps tail to 256..=65536; PTY output counts as stdout. Terminal controls (unix): `terminal_input(bytes)` errors `PTY is not running or is not ready` when no PTY; `terminal_resize(rows,cols)` errors `Terminal dimensions must be nonzero` for 0, uses `TIOCSWINSZ` (xpixel=ypixel=0); `terminal_close` drops the handle.

### 2.2 `run_shell_session(request, options)` — numbered algorithm
Request: `command, workspace_root, working_directory?, timeout_seconds (0 = no caller deadline), capture_bytes, allow_write, unrestricted, force_sandboxed, cancel?`. Options: `progress?, track_cwd, shell?, load_config, login, direct?(LaunchSpec), pty`.
1. Non-unix + pty → error `PTY execution is not supported on this platform`.
2. `command = trim(command)`; empty → `Shell command cannot be empty`; len>1,048,576 or contains NUL → `Shell command is too long`.
3. `root = canonicalize(workspace_root)`; `requested = SandboxStore(root).load()`.
4. `unrestricted = !force_sandboxed && (unrestricted_arg || requested.mode == Unlimited)`.
5. If `!allow_write && !unrestricted`: `operation = "direct process execution"` if `direct` present else `restricted_operation(command)` (§3); if Some → error `Shell operation '{operation}' requires explicit permission. Use request_shell_permission with the exact command and a short reason, then retry after the user grants it.`
6. `cwd = resolve_working_directory(root, working_directory, unrestricted)` (§2.5).
7. `maximum = trusted_maximum(requested, allow_write)` (§2.4); `effective = requested.restricted_to(maximum)`; if allow_write → `effective.workspace_writable = true`.
8. `protect_metadata = effective.workspace_writable && direct is none && restricted_operation(command) is none` (so `.git` and `.yeet` are write-protected unless the command was an approved classified operation such as `git commit`, or direct).
9. If sandboxed and `timeout_seconds != 0`: `effective.limits.wall_time_seconds = min(that, clamp(timeout_seconds,1,86400))`.
10. If sandboxed: non-empty `network_allow` → error `This sandbox backend cannot safely enforce the requested network allowlist yet.`; non-empty `secret_ids` → `This sandbox backend cannot inject requested secrets yet.`; `working_directory_allowed` false → `Shell sandbox denied execution: working directory is not granted by the project policy` (cwd==root always allowed; else cwd must be under root and the relative path allowed by `workspace_read`).
11. Create scratch dir (`tempfile` prefix `yeet-model-shell-`). If `direct` is none && `track_cwd` && (unrestricted || scratch_writable): create a NamedTempFile inside scratch as the **cwd report file** (kept open; never reopen the path).
12. Build `LaunchSpec` via `execution_spec` (§2.6). If `pty`: `openpty` 24×80, FD_CLOEXEC on both; on macOS record the slave's `ttyname_r` for the sandbox profile.
13. Launch: unrestricted → `spec.command()`; else `sandboxed_shell_command` (macOS: error `macOS sandbox-exec is unavailable; refusing unsandboxed model shell execution.` if `/usr/bin/sandbox-exec` missing; command = `/usr/bin/sandbox-exec -p <profile> <exe> <args…>` with `env_clear()` + `sandbox_environment`, §2.3).
14. If `!load_config`: remove env `ENV` and `BASH_ENV`. Always apply `non_interactive_environment(pty)` (§2.7). If unrestricted && !load_config && !login and `command_path()` yields a merged PATH → set `PATH`. If a cwd report exists and the selected shell is cmd → env `YEET_INTERNAL_CWD_REPORT=<file>`.
15. PTY: stdin/stdout/stderr = slave; `pre_exec`: `setsid()` then `ioctl(0, TIOCSCTTY, 0)`. Non-PTY: new process group (`configure_process_group`), stdin null, stdout/stderr piped. Spawn with `current_dir(cwd)`; spawn failure context `Unable to launch unrestricted shell command` / `Unable to launch sandboxed shell command`. Drop the Command (closes parent's slave).
16. Capture: `capture_limit = clamp(capture_bytes, 1024, 4 MiB)`; `stdout_limit = min(capture_limit, effective.limits.max_stdout_bytes)`, same for stderr. Streams are set O_NONBLOCK; PTY master replaces stdout, stderr is empty. Two reader threads run `read_bounded_with_progress` (16 KiB buffer; on EINTR retry; on EWOULDBLOCK sleep 10 ms; Linux PTY EIO ends read; other error → log.incomplete(error) and stop; honors `stop_readers` flag). Each chunk goes to `progress.push(stream, bytes)` (which feeds the transcript log with stream labels `stdout`/`stderr`/`pty`, and tail buffers) and into a `BoundedOutput`.
17. Deadline: `timeout_seconds = None` if unrestricted && arg==0; `Some(clamp(arg,1,86400))` if unrestricted; else `Some(effective.limits.wall_time_seconds)`.
18. Wait loop (20 ms sleeps): if `cancel` set → cancelled; `child.try_wait()` → status; if elapsed ≥ timeout → timed_out.
19. If cancelled or timed out: `terminate_shell()` (kills process group), `wait()`, drain deadline = now+250 ms. If exited normally: `exited_drain_deadline = now+1 s`.
20. Drain loop (10 ms sleeps) until both reader threads finish: while no drain deadline, re-evaluate cancelled/timed_out; if the shell exited >1 s ago but pipes still open → `abandoned_pipes`; any of the three → terminate and set drain deadline now+250 ms. When drain deadline passes: set `stop_readers`, `log.incomplete("Output pipe did not close after process termination")`, join readers (unix), then error: `cancelled` | `Shell exited but descendants retained its output pipes` | timeout message (§2.8).
21. After join: clear terminal handle; same three conditions → same errors.
22. Result: `exitCode = status.code() or 128+signal`; `succeeded = status.success()`; `workingDirectory = display_path(cwd)`; byte counts/truncation from captures; `finalWorkingDirectory` = first 16 KiB of the cwd report file read from offset 0 (Windows: strip BOM and trailing CR/LF), only if non-empty and NUL-free.

### 2.3 macOS sandbox profile (verbatim template; one rule per line, joined by `\n`)
```
(version 1)
(deny default)
(import "system.sb")
(allow process-exec)
(allow process-fork)
(allow signal (target self))
(allow file-read-metadata file-test-existence)
```
then, in order:
1. If a PTY: `(allow file-ioctl (literal "<slave tty path>"))`.
2. For each existing trusted tool root R (§2.9): `(allow file-read* file-test-existence file-map-executable (subpath "R"))`.
3. `S` = canonicalized scratch dir: `(allow file-read-metadata file-test-existence (path-ancestors "S"))` then `(allow file-read* file-write* file-test-existence (subpath "S"))` — note that when `scratch_writable` is false the `file-write*` token is replaced by an empty string, leaving two spaces: `(allow file-read*  file-test-existence (subpath "S"))`.
4. Workspace by `workspace_read`: None → nothing; All → `add_workspace_rule(root)`; Paths → for each relative `p`: `abs = canonicalize(root/p)` (fallback `root/p`); if `abs` not under root → error `workspace read grant escaped workspace root: {p}`; `add_workspace_rule(abs)`.
`add_workspace_rule(P, writable, protect_metadata)` (E = P with `\`→`\\` and `"`→`\"`):
```
(allow file-read-metadata file-test-existence (path-ancestors "E"))
(allow file-read* file-test-existence file-map-executable (subpath "E"))
```
plus, if writable && protect_metadata: `(allow file-write* (require-all (subpath "E") (require-not (regex #"/\.(git|yeet)(/|$)"))))`; else if writable: `(allow file-write* (subpath "E"))`. (The regex blocks any `.git`/`.yeet` path component, including nested repos.) Network is denied by the `(deny default)`; no network rule is ever emitted.

### 2.4 `trusted_maximum(requested, allow_write)`
`SandboxPolicy{mode: Sandboxed, auto_approve:false, workspace_read: All, workspace_writable: allow_write, scratch_writable:true, network_allow: ∅, environment: requested.environment filtered by safe_environment_key, secret_ids ∅, allowed_commands ∅, limits:{86400, 4194304, 4194304, 4294967296, 128}}`. `safe_environment_key(k)`: false when upper-cased k ∈ {HOME, PATH, SHELL, TMPDIR, TMP, TEMP} or starts with `DYLD_`, `LD_`, `__XPC_`.

### 2.5 `resolve_working_directory(root, requested?, allow_outside)`
`value = trim(requested or ".")`; empty or `.` → root. Absolute: canonicalize (error context `Invalid shell working directory`), must be a dir (`Invalid shell working directory: {value}`), and unless `allow_outside` must equal or be under root (`Shell working directory is outside the current workspace: {value}`). Relative with `allow_outside`: canonicalize(root/value), must be dir. Relative otherwise: `validate_relative_path`, canonicalize(root/rel), must be a dir at or under root (else `Invalid shell working directory: {value}`).

### 2.6 Shell selection and launch (`shell/selection.rs`)
`ShellKind` = bash|zsh|sh|powershell|cmd. Request strings `auto|bash|zsh|sh|powershell|cmd`, else `shell must be auto, bash, zsh, sh, powershell, or cmd`. `auto` preference: macOS [bash, zsh, sh]; other unix [bash, sh]; Windows [bash(Git Bash), powershell, cmd]. Discovery on unix: first absolute PATH entry containing an executable file `<name>` (`bash|zsh|sh|pwsh`; cmd never), else `/bin/<name>`; results are cached per kind process-wide; none found → `Requested shell '{request}' is unavailable`. `LaunchSpec{executable, args, verbatim=false}` (Windows cmd uses verbatim).
`launch(script, load_config, login)` args: **bash**: `[--noprofile --norc]` (if !load_config) `[-l]` (if login) `-c script`; **zsh**: `[-f]` (if !load_config) `[-l]` `-c script`; **sh**: `[-l]` `-c script`; **powershell** (non-Windows): `[-NoProfile] -NonInteractive -Command script`; **cmd** (non-Windows): `/D /V:OFF /S /C script`. Windows variants (EncodedCommand, `chcp 65001`) are in the source appendix. `execution_spec` extra rules: login with powershell/cmd → `Login-shell behavior is not supported by the selected shell`; login && !load_config && sh → `A login sh may load user profiles; set loadConfig=true explicitly`. If a cwd report path exists the script is wrapped: for sh-family
```
{script}
__yeet_status=$?
printf '%s' "$(pwd -P)" > '{path with ' replaced by '\''}'
exit $__yeet_status
```
PowerShell wrapper: `{script}\n; $__yeet_ok = $?; $__yeet_code = $LASTEXITCODE; [IO.File]::WriteAllText('{path with ' doubled}', (Get-Location).ProviderPath); if ($null -ne $__yeet_code) { exit $__yeet_code } elseif (!$__yeet_ok) { exit 1 }`; cmd wrapper is in source.

### 2.7 Environment
`non_interactive_environment(pty)`: `PAGER=cat, GIT_PAGER=cat, GH_PAGER=cat, MANPAGER=cat, NO_COLOR=1, PIP_PROGRESS_BAR=off, TQDM_DISABLE=1, YEET_AGENT=1`; if not pty also `TERM=dumb, GIT_TERMINAL_PROMPT=0, GIT_EDITOR=true`. `command_path()`: login-shell PATH (captured once per process by running `$SHELL` (fallback passwd shell; must be zsh/bash/sh/ksh/dash) as `-l -i -c "printf '\n__YEET_LOGIN_PATH__%s__YEET_LOGIN_PATH__\n' \"$PATH\""`, stdin null, stderr null, 5 s deadline then `killpg(SIGKILL)`; take the text between the markers; disabled when env `YEET_SHELL_LOGIN_PATH=0`) merged first, then entries of the current PATH not already present (colon-split, empties dropped, de-duplicated, order preserved).
`sandbox_environment(policy, scratch, cwd)` (sandboxed unix runs get ONLY this): `HOME=<scratch>`, `TMPDIR=<scratch>/`, `PATH` = for each trusted root: entries ending `bin`/`sbin` are added as is, `/opt/homebrew` and `/usr/local` contribute `<root>/bin` and `<root>/sbin`, joined with `:`; `LANG=en_US.UTF-8`, `TERM=dumb`, `YEET_SANDBOX=1`, `PWD=<cwd>`, `CARGO_HOME=~/.cargo` and `RUSTUP_HOME=~/.rustup` if those dirs exist, then policy environment entries passing `safe_environment_key`. (The `non_interactive_environment` vars are applied on top afterward.)

### 2.8 Messages and capture rules
Timeout error text: `Shell command timed out after {seconds} seconds. Partial output (tails; stdout {n} bytes, stderr {m} bytes):\nSTDOUT:\n{stdoutTail}\nSTDERR:\n{stderrTail}\nFor long-running work, start in the background and wait on the returned job handle.`
`BoundedOutput(limit)`: head buffer `limit/2` bytes keeps the first bytes; remaining bytes go to a ring `TailBuffer(limit - limit/2)` keeping the latest bytes. `truncated = total > limit`. Text: not truncated → head+tail lossy UTF-8; truncated → `head' + "\n... [{omitted} bytes omitted] ...\n" + tail'` where head' drops an incomplete trailing UTF-8 sequence (only when the error is an incomplete suffix) and tail' drops up to 3 leading continuation bytes (0x80–0xBF); `omitted = total - (len(head')+len(tail'))`. UTF-16 BOM (FF FE / FE FF) at head start → decode both parts as UTF-16 (tail drops 1 byte if `(total-tail.len)` odd).
`split_shell_segments`, `command_words` (quote/escape-aware word splitter, quotes removed), `is_assignment` (`NAME=` with NAME `[A-Za-z_][A-Za-z0-9_]*`) are in §3.4.

### 2.9 Trusted tool roots (existing paths only)
`/bin /sbin /usr/bin /usr/sbin /usr/libexec /usr/local /opt/homebrew /Applications/Xcode.app /Library/Developer`; under `$HOME`: `.cargo/bin .cargo/registry .cargo/git .rustup .rustup/toolchains .local/bin .bun/bin Library/pnpm`; plus `$DEVELOPER_DIR` if set.

### 2.10 Non-macOS sandbox backends (read from `src/shell.rs`; a macOS-only Swift port may omit)
- **Linux (Landlock via `nono`)**: the child is `<yeet executable> __linux-sandbox-shell <plan.json> <LaunchSpec JSON>` with `env_clear()` + `sandbox_environment`; `plan.json` (written into the scratch dir) = `{grants:[{path, writable}], block_network:true}`. Grants (deduplicated, canonicalized, only existing paths): trusted tool roots (read), `/lib /lib64 /etc/ld.so.cache /etc/ssl/certs /dev/null /dev/urandom` (read), scratch (writable iff `scratch_writable`), workspace per `workspace_read` (same `workspace read grant escaped workspace root: {p}` check). Because Landlock grants whole subtrees and cannot carve out `.git`/`.yeet`, when `protect_metadata ∧ workspace_writable` the workspace root is granted **read-only** and each top-level entry is granted writable individually, except entries that are (or canonicalize into) `.git`/`.yeet` (and symlinks escaping the workspace) — so new top-level files cannot be created. The helper applies `Sandbox::apply_auto(caps + block_network)`; failure → `Linux sandbox unavailable: {error}. Sandboxed shell execution fails closed. If this container is intentionally trusted and unrestricted shell execution is acceptable, opt in explicitly with \`yeet sandbox mode unlimited\`.`; unsupported CPU arch (not x86_64/aarch64) → `Linux sandbox unavailable on this architecture; sandboxed shell execution fails closed. To explicitly allow unrestricted shell execution, use \`yeet sandbox mode unlimited\`.`; then it runs the spec and returns `exit code | 128+signal`.
- **Windows (AppContainer via `io_harness`)**: sandboxed runs go through a separate path (no scratch/PTY): `protect_metadata` forces a **read-only** project (AppContainer grants the workspace as a whole); transcripts are marked incomplete (`Full transcripts are not supported by the Windows sandbox backend`); cwd tracking uses a printed trailer `\n__YEET_CWD_<uuid simple>__\n<path>` split by `split_cwd_trailer` (CRLF-normalised; ignored if malformed); the re-exec argv is `[<exe>, "__windows-sandbox-shell", <LaunchSpec JSON>, <policy environment JSON>]` with limits: environment JSON ≤6000 UTF-16 units (`Sandbox environment is too large for the Windows process command line`), total command line ≤30 000 units (`Sandboxed shell command is too long for a Windows process command line ({n} UTF-16 units, limit 30,000). Write the script to a file in the workspace and run it with a short command instead.`); mode `WorkspaceWrite` if writable else `ReadOnly`; limits wall=`limits.wall_time_seconds`, memory, processes; network off; the helper's inherited environment is `PATH PATHEXT SystemRoot WINDIR ComSpec TEMP TMP PROCESSOR_ARCHITECTURE NUMBER_OF_PROCESSORS CARGO_HOME RUSTUP_HOME PNPM_HOME BUN_INSTALL` (CARGO_HOME/RUSTUP_HOME default under the home dir) plus the policy environment.
- Other platforms: `Shell sandboxing is not implemented on this platform`.

## 3. Shell command policy (decision table)

### 3.1 Parsing (`parse.rs`, tree-sitter-bash)
`parse(source)` → `Script{commands[], incomplete, writes_files}`; `incomplete = root.has_error()` (or parser unavailable). Walk the tree: node `command` → one `SimpleCommand` and recurse into children (so `$(…)`, backticks, process substitutions are collected too); `redirected_statement` → recurse into named children; its heredoc body (`heredoc_redirect` → `heredoc_body` text) or here-string word becomes `stdin` of the **first** command collected within; `file_redirect` sets `writes_files=true` when its operator token contains `>` unless the destination is a literal `/dev/null`, or the operator is `>&`/`<&` with destination `-` or all digits; a non-literal destination counts as a write. `SimpleCommand{assignments (leading variable_assignment before any word, raw text), words[Word{text, literal}], stdin}`. Word extraction: `word|number` → backslash-unescaped, literal; `raw_string` strip `'…'`; `ansi_c_string` strip `$'…'` (not decoded); `string|translated_string|concatenation` → concatenation of children where `string_content` is unescaped for `\" \\ \$ \`` and `\<newline>` (dropped) and other node kinds recurse (literal = all parts literal); any other node kind → raw text, literal=false. `command_name` unwraps to its first child.

### 3.2 `restricted_operation(command)` → first operation needing approval, or none
Depth limit 32 (`nested shell command` returned at depth ≥32). Parse; for each simple command run `classify_words(words, stdin, depth)`; if `incomplete`, additionally run `classify_words(command_words(segment))` for each `split_shell_segments(command)` segment.
`executable_index(words)`: skip leading `NAME=value` words; loop: name = lowercase basename of word. If name has wrapper options (table) then: `command -v|-V` → no executable (None); skip the wrapper word, then skip option words: a word in the wrapper's value-option list consumes it and the next word; other words starting with `-` (len>1) are skipped; for `env`, assignment words are skipped; for `timeout` one positional (the duration) is skipped; stop at first other word and repeat (nested wrappers). Wrapper table: `command exec nohup time builtin` (no value options); `env` {-u -C --unset --chdir}; `nice` {-n}; `sudo doas` {-u -g -C -D -h -p -U}; `timeout` {-s -k --signal --kill-after}; `xargs` {-I -n -L -P -d -E -s -a}; `stdbuf` {-i -o -e}.
`classify_words` decision table (executable = lowercase basename):
| Condition | Result |
|---|---|
| executable ∈ WRITE_EXECUTABLES | the executable name |
| `sed` with `--in-place`, `--in-place=…`, or a short-option cluster containing `i` | `sed -i` |
| `git` | exactly `branch --show-current` → none. Else skip options (and for `-c -C --git-dir --work-tree --namespace --exec-path` also skip the next word); first non-option word lowercase ∈ GIT_MUTATING → `git {word}`; stop at first non-option word |
| `find` | any `-delete` → `find -delete`; for each `-exec|-execdir|-ok|-okdir` take words up to `;`/`+` and classify them (depth+1) |
| `eval` | classify joined rest as a script (depth+1) |
| `sh bash zsh dash ksh` | first adjacent pair where word is a short-option cluster (starts `-`, not `--`) containing `c` → classify the next word as script; else if all remaining words start with `-` → classify `stdin` (heredoc/here-string) as script |
| `cmd`, `cmd.exe` | `/c` or `/k` (case-insens.) followed by script → classify |
| `powershell pwsh` (+`.exe`) | `-c`/`-command` → classify; `-e`/`-ec`/`-encodedcommand` → base64 decode UTF-16LE then classify |
| DEPENDENCY_TOOLS and first non-option arg ∈ DEPENDENCY_MUTATING | `{tool} {sub}` |
Tables — WRITE_EXECUTABLES: rm mv cp mkdir rmdir touch truncate tee install ln chmod chown chgrp chflags xattr patch ed ex vi vim nvim nano emacs del erase copy move md rd ren rename remove-item move-item copy-item new-item set-content add-content clear-content rename-item set-item out-file. GIT_MUTATING: add am apply branch checkout cherry-pick clean clone commit config fetch gc init merge mv pull push rebase reset restore revert rm stash submodule switch tag worktree. DEPENDENCY_TOOLS: npm pnpm yarn bun cargo pip pip3 gem brew. DEPENDENCY_MUTATING: add install uninstall remove rm update upgrade link unlink publish pack prune dedupe.

### 3.3 Other predicates
- `is_read_only_inspection(cmd)`: parse; true iff not incomplete, no file writes, ≥1 command, and every command `is_reader`. `is_reader(words)`: skip assignments; empty → true; readers: `cat head tail grep rg ls tree pwd stat wc file ps pgrep lsof shasum sha256sum md5 which test [ uname sw_vers echo printf true type`; `sed` without `--in-place*`/`-i*` words; `awk` without a word containing `system(`; `find` without `-delete -exec -execdir -ok -okdir -fprint -fprint0 -fprintf -fls`; `git` with first arg ∈ {status diff log show rev-parse ls-files ls-tree grep}; `command -v`.
- `allowed_by_command_rules(cmd, rules)`: false if rules empty, parse incomplete, writes files, or no commands. Every simple command must (a) have only assignments whose name ∈ {RUST_LOG RUST_BACKTRACE NODE_ENV CI NO_COLOR FORCE_COLOR TZ DEBUG} and (b) be an output filter (`cat head tail grep wc cut tr nl echo printf true false pwd ls`; `sort` without `-o*`/`--output*`) or match some rule: `len(rule) <= len(words)` and for each i the word i is **literal** and equals rule[i] exactly.
- `command_rule_problem(rule)`: executable = basename lowercase of rule[0]. If it is a wrapper (table above) or ∈ {sh bash zsh dash ksh fish csh tcsh eval su osascript cmd cmd.exe pwsh powershell powershell.exe} → ``\`{first}\` runs any other command; allow the specific command instead``. If ∈ {python python3 node ruby perl php lua deno bun npx pnpx bunx uvx pipx} and rule has no second word or it starts with `-` → ``\`{first}\` alone runs arbitrary code; include the script or subcommand, such as \`{first} test\` ``.
- `split_shell_segments` splits on `; | & \n \r` outside single/double quotes, honoring `\` escapes (kept in the segment), trimming and dropping empties. `command_words` splits on whitespace outside quotes, removes quote characters, `\x` yields `x`.

## 4. Transcript log (`shell/log.rs`)
Per-log file is an anonymous/append file; constants `SHELL_LOG_LIMIT = 67108864` per log, `SESSION_SHELL_LOG_LIMIT = 536870912` shared via an `Arc<AtomicUsize>` budget (ephemeral logs return their bytes to the budget on drop). State: `bytes, truncated, error, finished, spans[(start,end,stream)]`.
`push(stream, bytes)`: if finished/error/truncated already → set `truncated |= !bytes.empty` and return. If ≥65,536 spans and the last span's stream differs → `truncated=true`, notify, return. `requested = min(len, LIMIT - bytes)`; atomically reserve `min(requested, SESSION_LIMIT - used)` from the budget; `truncated |= reserved < len`; write loop (EINTR retry; zero write → error `Shell log write returned zero bytes`; other error text stored); account `written`; extend the last span if same stream else add a span; refund `reserved - written`; notify. Writing failures never stop draining the child's pipes.
Reads (all offsets are raw byte offsets; `offset > bytes` → error `Shell output offset {offset} is past {bytes} stored bytes`):
- `wait_available(offset, wait≤30 s)`: loop: error check; break if `offset < bytes` or finished; if `cancel` → error `Shell output wait cancelled; the job is still running`; break at the deadline; sleep ≤250 ms on the condvar.
- `events(offset, max)`: `end = min(total, offset + clamp(max,1,8192))`; spans overlapping [offset,end) clipped, max 128; event `{offset,nextOffset,stream,dataBase64}`; page `{events,nextOffset,totalBytes,finished,truncated,hasMore,captureComplete,captureError?}`; `nextOffset` = last event end (or offset).
- `text(offset, max)`: same spans; per-stream UTF-8 decoders primed with ≤3 pending bytes from before `offset` (incomplete-scalar prefix); adjacent same-stream chunks merged; on the final page (`next==total` and finished/truncated/error) pending incomplete scalars flush as U+FFFD; invalid bytes become U+FFFD. Page `{chunks:[{stream,content}],offset,nextOffset,totalBytes,hasMore,finished,truncated,captureComplete,captureError?}`.
- `read(offset,max)` (artifact view): bytes up to `clamp(max,1,8192)`, avoiding splitting a valid UTF-8 suffix when more remains (check last 1–3 bytes for a lead byte 0xC2–0xF4 with an incomplete sequence); page `{content,offset,nextOffset,totalBytes,hasMore,finished,truncated}`.
- `finish()` sets finished; `incomplete(error)` sets truncated and the first error; `snapshot()` → `{bytes,truncated,complete = finished && !truncated && no error,error?}`.

## 5. Edit daemon (`RuntimeSource/src/edit-backend/*`, Rust client `src/edit.rs`)

NOTE: the edit "daemon" is a **Node/TypeScript process** (`dist/edit-backend/daemon.js`, started via `runtime_command(RuntimeEntry::EditDaemon)`, args `--root <workspace> --allow-outside`, stdin/stdout piped, stderr inherited, hidden process group). The Rust file `src/edit.rs` is only its NDJSON client. **Swift port (D19, adopted; formal sign-off pending):** the Swift port does not run this daemon and does not reproduce its NDJSON protocol (§5.1–5.2). The daemon logic becomes the in-process `EditTransaction` actor (03 §12.8), which implements §5.3–5.13 as specified here, with the changes in §5.14. This section remains the behavior oracle.

### 5.1 Wire protocol (NDJSON over stdio)
Request line: `{"id":"<uuid>","method":"…","params":{…}}`; blank lines ignored. Response: `{"id":"<same>","result":…}` or `{"id":…|null,"error":{"message":"…","code"?:"…","mutationOutcome"?:"…"}}` (`code`/`mutationOutcome` only for `EditApplyError`). One request at a time from the client; the daemon processes lines sequentially (`for await`). On stdout EPIPE/ECONNRESET the daemon closes stdin and exits. Methods: `health` → `{"ok":true,"version":"0.1.0"}`; `read` (ReadRequest); `snapshotText {snapshot}` → `{"text"}`; `limitSnapshotCoverage {snapshot,revision,ranges}` → `{"ok":true}`; `search`; `listFiles`; `preflight` (ApplyRequest; prepares without writing, returns `mutationOutcome:"unchanged", diagnosticsStatus:"skipped"`); `apply`; `applyDialect {input,dialect?,model?,snapshots?,diagnostics?}` (not called by the Rust client); anything else → error `Unknown RPC method: {m}`.
Config: `<configDir>/edit-backend.json` (optional; keys `defaultDialect` ("structured"), `models` [{match glob, dialect}], `enforceSeenLines` (true), `transactionDir` (`<configDir>/transactions`)); ENOENT → defaults; other errors propagate.

### 5.2 Rust client (`EditClient`) behavior
- `start(root)`: spawn, then `health` call. `generation` counter increments on every restart; callers discard cached snapshots when it changes.
- `call` = `ensure_healthy()` (restart if `broken`) + `call_once`. `call_recoverable` (used by read/search/listFiles): on a failure that left the client `broken`, restart and retry once (`failed to restart the Yeet edit daemon after a transport failure`; retry failure context `edit daemon request {method} failed after restart`). `restart`: kill + wait old child FIRST (the journal records the daemon PID; a live old daemon would look like a live transaction owner), start new with `generation+1`.
- `call_once`: write `{id,method,params}` + `\n`, flush; read lines until a non-blank line; EOF → broken, error `edit daemon closed stdout (status {s})`; JSON parse failure → broken (`invalid edit daemon JSON`); response id mismatch → broken (`edit daemon returned a response for an unexpected request`); `error` present: for `apply` → `EditFailure{code (default "edit_failed"), mutation_outcome (default "unknown"), message (default "edit daemon error")}`, else plain error with the message; result decode failure → broken (`invalid edit daemon result`).
- `apply(request, unsafe)`: inserts `"unsafe":true` when requested (request must be an object: `apply request must be an object`); **never retried**; any non-`EditFailure` error is converted to `EditFailure{code:"edit_outcome_unknown", mutation_outcome:"unknown", message:"Edit response was lost; inspect the affected files before retrying: {error}"}`.
- Parameter shapes: read `{path,startLine?,endLine?,unsafe?:true}`; search `{query,path?,maxResults,caseSensitive,regex}`; listFiles `{path?,maxResults,maxDepth}`; limitSnapshotCoverage `{snapshot,revision,ranges:[{start,end}]}`.
- Result JSON (camelCase): `ReadResult{path,snapshot,startLine,endLine,totalLines,content,numbered,anchored}`; `SearchResult{matches:[{path,line,text}],filesScanned,truncated}`; `ListFilesResult{entries:[{path,kind:"file"|"directory"}],truncated,resultLimitReached,depthLimited}`; `ApplyResult{files:[FileApplyResult],diagnostics:[Diagnostic],mutationOutcome:"unchanged"|"applied",diagnosticsStatus:"skipped"|"passed"|"failed",diagnosticsError?}`; `FileApplyResult{path,destination?,operation:"create"|"update"|"delete"|"move",snapshot?,revision?,seenRanges?:[{start,end}],matchModes?,anchors?,diff?:{path,hunks:[{oldStart,oldEnd,newStart,newEnd,lines[],truncated}]},warnings[]}`; `Diagnostic{path,severity:"error"|"warning"|"info",message,line?,column?,source?}`.

### 5.3 Apply request model
`ApplyRequest{changes:[FileChange], diagnostics?:bool, unsafe?:bool}`; `FileChange{path, snapshot?: handle, edits?: [Edit], fileOp?: create{text,mode?}|delete|move{destination}}`. `Edit` kinds (JSON `kind`): `replace{range:{start,end,startHash?,endHash?},text}`, `delete{range}`, `insert{at:{kind:"start"|"end"}|{kind:"before"|"after",line,hash?},text}`, and block edits `replaceBlock{line,hash?,text}`, `insertAfterBlock{line,hash?,text}`, `deleteBlock{line,hash?}` (need a block resolver; the daemon is created without one, so block edits fail with `Block edit requested for {path}, but no block resolver is configured.`). Lines are 1-based, ranges inclusive.

### 5.4 Text model (`text.ts`)
`decodeText(raw)`: strip a leading U+FEFF (remember `bom`); count `\r\n` vs lone `\n`; `lineEnding = "\r\n"` iff crlf > lf else `"\n"`; normalize all `\r\n` and `\r` to `\n`. `encodeText(text, env)`: if CRLF, replace `\n`→`\r\n`; prefix BOM if present. `addressableLines(text)`: `""` → `[]`; else split on `\n` and drop one trailing empty element. `payloadLines(text)`: normalize newlines, drop ONE final `\n`, split on `\n` (so `""` → `[""]`, one empty line). `joinAddressableLines(lines, keepFinalNewline)`: empty → `""`; else join with `\n` plus a final `\n` if keep. `lineHash(line)` = first 4 hex chars of SHA-256(UTF-8 line). `formatNumbered` = `{n}:{line}` joined by `\n`; `formatAnchored` = `{n}:{hash4}|{line}`. **Swift port (F2):** the anchor is `{n}{mark}|{line}` with the 2-letter mark of 03 §8.1; the 4-hex form is legacy input only (§5.14).

### 5.5 `read`
Path resolved via `PathGuard` (§5.6; symlinks allowed only with `unsafe`). Empty file → snapshot recorded with no seen ranges and result `{startLine:1,endLine:0,totalLines:0,content:"",numbered:"",anchored:""}`. Else `startLine` default 1, `endLine` default `startLine+159`; invalid when `startLine<1 || startLine>lines || end<start` → `Invalid read range {s}..{e}; file has {n} lines.`; end clamped to file length; a snapshot is recorded with seen range `[start,end]`. `path` in the result is `guard.display(canonical)` (relative with `/`, `.` for the root, absolute if outside).

### 5.6 PathGuard
`resolve(input, {allowMissing, allowSymlink})`: `lexical = resolve(root, input)`; unless `--allow-outside`, error `Path escapes workspace root: {input}` if outside lexically. `lstat`: symlink and not allowed → `Refusing to edit symbolic link: {input}`; `realpath`; outside the real root (unless allowOutside) → `Resolved path escapes workspace root: {input}`. ENOENT with `allowMissing`: walk up to the nearest existing ancestor, `realpath` it (outside → `Parent path escapes workspace root: {input}`), return `realAncestor + relative(ancestor→lexical)`. Note the Rust client always passes `--allow-outside`; sandboxing of the workspace is enforced on the Rust side (Ch03 §6).

### 5.7 Snapshot store (`snapshot.ts`)
Snapshot `{handle "s_"+base64url(12 random bytes), path (canonical), digest = SHA-256 hex of the normalized text, text, generation (per-path counter), seen: IntervalSet, createdAt, lastAccessAt}`. Limits: 512 snapshots, 64 MiB (accounted as `text.length*2`), 6 versions per path. `record(path,text,seen)`: if an identical (digest and text) snapshot exists for the path, merge `seen` ranges into it, touch, move to front, return it; else create (generation+1), push to the front, drop versions beyond 6, evict least-recently-accessed overall until limits hold. `get` errors `Unknown or expired snapshot handle: {h}`. `invalidatePath` drops all versions; `relocate` (move) exists but unused by `apply`. `IntervalSet`: sorted merged inclusive ranges; `add` validates (`Invalid line range {s}..{e}`) and merges overlapping **or adjacent** (end+1 ≥ start) ranges; `covers(s,e)` = some single range contains it.
`limitSnapshotCoverage(handle,revision,ranges)`: error `File changed while binding read coverage; read the file again before editing.` if `snapshot.digest !== revision`; seen := intersection of existing seen with the requested ranges.

### 5.7a Search and list (daemon-side implementations, used by Rust `search_workspace`/`list_files`)
Ignored directory names: `.git .yeet .transactions .build .swiftpm .cache .next .venv .astro .turbo .vite node_modules dist build built out coverage DerivedData Pods target vendor venv`. Priority order for traversal: names (lowercased) in {src, source, sources, packages, tests, test, runtimesource} = 0; `docs`, `examples` = 1; others 2; ties by `localeCompare`. Symlinks are skipped. A `path` containing an ignored component → `Search path points into generated or internal workspace state.` / `List path points into generated or internal workspace state.`
- search: empty/blank query → `Search query must not be empty.`; `maxResults` clamp 1..100 (default 20); `caseSensitive` default false; regex mode: query ≤1024 chars (`Search regex is too long (maximum 1024 characters).`), compile with flag `i` unless case-sensitive (`Invalid search regex: {msg}`); plain mode: substring on lowercased line unless case-sensitive. Files >2 MiB, non-files, unreadable, or containing NUL are skipped; at most 10,000 files scanned; lines compared after `decodeText`; matched text >320 chars → first 317 + `...`; truncation sets `truncated=true` when file cap or result cap reached; results sorted by path then line.
- listFiles: `maxResults` clamp 1..500 (default 120), `maxDepth` clamp 0..12 (default 4); depth-first with the priority order; directories are listed before descending; at depth limit a non-empty child directory sets `truncated` and `depthLimited`; hitting the result cap sets `truncated` and `resultLimitReached`.

### 5.8 Apply algorithm (`EditBackend.apply`)
All applies are serialized through a promise queue. Steps:
1. `#prepare(request)`: no changes → `Apply request contains no changes.`; for each change resolve the source path (`allowMissing` iff `fileOp.kind=="create"`, `allowSymlink` iff `unsafe`); duplicate source → `Multiple changes target the same source file: {path}`; `#prepareOne`; afterwards duplicate final-state paths → `Multiple final states target the same file: {path}`. Any prepare error → `EditApplyError(message, "edit_rejected", "unchanged")`.
2. `transaction.commit(states)`; failure → `EditApplyError(message, "edit_commit_failed", outcome=="unchanged" ? "unchanged" : "unknown")`.
3. Run each `postCommit` (records new snapshots, fills `snapshot/revision/seenRanges`); failure → `EditApplyError(…, "edit_evidence_failed", "applied")`.
4. Result `mutationOutcome = states.length>0 ? "applied":"unchanged"`, `diagnosticsStatus:"skipped"` (the daemon is built with a no-op diagnostics provider, so diagnostics are never produced).
`#prepareOne` for **create**: snapshot must be absent (`Create operations must not carry a snapshot handle.`), edits must be empty (`Create operations use fileOp.text and cannot include line edits.`), target must not exist (`Refusing to create existing file: {path}`); text normalized to LF; state `{path, content, mode: fileOp.mode ?? 0o644, expectMissing:true}`; result has `diff` (vs empty), `anchors`; postCommit records a snapshot fully seen.
For **existing files**: read raw; `before = decodeText(raw).text`; snapshot required (`Snapshot handle is required before editing existing file: {path}`) and must belong to this path (`Snapshot {h} belongs to {p1}, not {p2}.`); `concretizeEdits` against the snapshot text (§5.9); if `enforceSeenLines` (default true): every line range needed by replace/delete and before/after insert anchors must be covered by one seen interval, else `Edit rejected because snapshot {h} did not display required lines: {up to 8 ranges, "a..b" or "a", comma+space separated}. Re-read those lines first.`; `liveMatches = digest(before)==snapshot.digest && before==snapshot.text`. If not live: with a `fileOp` → `Snapshot {h} is stale for file {kind}; re-read {path}.`; else `rebaseEdits` (§5.10) or error `Snapshot {h} is stale and its edit anchors cannot be safely rebased. Re-read {path}.`; warnings from rebase are returned in `warnings`.
- delete: edits must be empty (`Do not combine line edits with file deletion.`); state `{path, expectedDigest: sha256(raw bytes as UTF-8 string)}`; postCommit invalidates snapshots for the path.
- move: destination resolved `allowMissing`; same as source → `Move destination is the same as source.`; exists → `Move destination already exists: {dest}`; states = [delete source with expectedDigest, create destination `{content: encodeText(after), mode: source mode & 0o777, expectMissing:true}`]; result `operation:"move"`, `destination`, diff, anchors; postCommit invalidates the source snapshots and records a new one at the destination with propagated seen ranges.
- update (default): `after = applyConcreteEdits(before, concrete)` if any edits else before; `after===before` → `Edits to {path} produced no changes.`; state `{path, content: encodeText(after, envelope), mode: source mode & 0o777, expectedDigest}`; BOM and line-ending style of the original are preserved.
`freshAnchors(after, diff, 120)`: for each diff hunk, the post-edit lines `newStart..newEnd` as `formatAnchored`, total at most 120 lines, chunks joined by `\n`; absent when empty.
`propagateSeen(snapshot|undefined, edits, beforeLineCount)`: build splices (start0, end0, count) from edits (insert positions: start→0, end→beforeLineCount, before→line-1, after→line); sorted by (start,end); every previously seen line that is not inside a replaced/deleted span is shifted by the net size change of splices ending at or before it; then the newly written lines of each splice (count>0) are marked seen at their new position. (Diff context is NOT credited.) The snapshot argument is only used when `liveMatches`.

### 5.9 `concretizeEdits(path, snapshotText, edits, blockResolver?)`
Lines = addressableLines(snapshotText). For `replace`/`delete`: `assertRange` (integers, `1 ≤ start ≤ end ≤ lineCount`; errors `Invalid line range {s}..{e}` / `Line range {s}..{e} exceeds file length {n}`); anchor checks on `startHash` at start and `endHash` at end: `expected` is trimmed; if it matches `^(?:\d+:)?([0-9a-f]{4})(?:\|.*)?$` (case-insens.) the 4-hex group is used, else the lowercased value; mismatch with the live `lineHash(line)` → `Edit anchor mismatch at {range start|range end|insertion|block} line {n}: expected {n}:{expected}, current snapshot is {n}:{actual}. Re-read the file before editing.`. `insert` with `before`/`after` validates `line` and `hash`. Block edits require a resolver (see above); resolved spans map to replace / delete / `insert after span.end`.

### 5.10 `applyConcreteEdits(text, edits)`
`keepFinalNewline = text.endsWith("\n")`; convert each edit to a splice `[start,end)` over the 0-based lines array: replace → `(range.start-1, range.end, payloadLines(text))`; delete → same with no replacement; insert start → `(0,0)`, end → `(n,n)`, before L → `(L-1,L-1)`, after L → `(L,L)` (validated). Overlap rule between any pair: both pure insertions → overlap iff same position; one insertion → overlap iff `a.start >= b.start && a.start < b.end` (an insertion at a replaced span's END is adjacent, allowed; at its start overlaps); two spans → `a.start < b.end && b.start < a.end`. Any overlap → `Overlapping or ambiguous edits in one file are not allowed.` Splices are applied in descending (start,end) order on the original array; result is re-joined with `keepFinalNewline`.

### 5.11 `rebaseEdits(previousText, currentText, edits)` (stale snapshot recovery)
For each edit with an anchor range (replace/delete range; insert before/after → single line; start/end inserts have none): `locateRange`: needle = previous lines of the range; find all exact occurrences in the current lines; exactly one → that position; none → fail; several → for radius 1..4 filter candidates by requiring the `radius` lines before and after (clipped at file bounds) to match the previous neighbors; still ≠1 → fail. Remap the edit to the located range (`insert` anchors use `mapped.start`). Ordering check: after sorting relocations by original position, if two originally non-overlapping, ordered targets now have `prev.after.end >= cur.after.start` → fail (null). Offsets = new start − old start per edit. Warning text: no anchored edits → `The file changed after the snapshot, but the requested edits only target file boundaries.`; common offset 0 → `The file changed after the snapshot; unchanged edit anchors were revalidated against the live file.`; common nonzero → `The file changed after the snapshot; edit anchors were conservatively rebased by {+|-}{n} lines.` (sign shown with `+` for positive); differing offsets → `The file changed after the snapshot; each unchanged edit target was independently revalidated against the live file.`

### 5.12 `compactDiff(path, before, after, context=3)`
Equal → `{path, hunks:[]}`. Else common prefix/suffix of addressable lines; one hunk: `oldStart = max(0,prefix-3)+1`, `newStart` same, `oldEnd = max(oldStartIdx, min(oldLen, oldLen - suffix + 3))`, `newEnd = max(newStartIdx, min(newLen, newLen - suffix + 3))`; body = leading context (` `+line) + removed (`-`) + added (`+`) + trailing context (` `, from OLD lines). If body > 120 lines: first 58, then ` ... diff preview truncated ...`, last 58, `truncated=true`.

### 5.13 Transactional writer (`transaction.ts`) — crash-safe multi-file commit
Journal dir `<transactionDir>` (default `<configDir>/transactions`, mode 0700). `PlannedFileState{path, content?, mode?, expectedDigest?, expectMissing?}`.
`initialize` = mkdir + `recoverPending`. **Recovery**: for each `*.json` in the dir parse as `Journal{id, state:"prepared"|"committed", records[{target,stage?,backup,hadOriginal,expectedDigest?,expectMissing?,installed?,installedDigest?}], ownerPid?}` (invalid files skipped). Prepared journals whose `ownerPid` is alive (`kill(pid,0)` succeeds or EPERM) are skipped; `committed` → cleanup (remove stage/backup files and the journal); other `prepared` → rollback.
**Commit** (`#commit`): reject duplicate targets (`Transaction contains duplicate target: {path}`); `id = {Date.now()}-{pid}-{10 hex}`; for each state: mkdir parent; `hadOriginal = exists(target)`; `backup = <dir>/.{base}.yeet-backup-{id}`; if content: stage `<dir>/.{base}.yeet-stage-{id}` created exclusively (`wx`) with mode (default 0o644), content written UTF-8, fsync, chmod. Write the journal (`state:"prepared", ownerPid: pid`) atomically (temp `{file}.tmp-{8 hex}` mode 0600, fsync, rename) and fsync the journal dir. Then in a try block:
 1. Validate all: `expectMissing && exists` → `Target was created concurrently: {t}`; `hadOriginal != exists` → `Target existence changed concurrently: {t}`; with `expectedDigest`, SHA-256 of file bytes must match else `Target changed after preflight: {t}`.
 2. Create rollback backups for originals by hard link (`link(target, backup)`), falling back to `copyFile` on EPERM/EACCES/ENOTSUP/EOPNOTSUPP/EXDEV; fsync backup; verify both target and backup digests equal `expectedDigest` (`Target changed while preparing rollback state: {t}`); fsync affected directories.
 3. Install staged contents: `expectMissing` → `link(stage,target)` (no-clobber) then remove stage; else re-check target unchanged (`Target disappeared before commit: {t}` or `Target changed immediately before commit: {t}`) and `rename(stage,target)`. After each install set `installed=true`, rewrite journal, fsync dir.
 4. Deletions (records without stage that had an original) last: re-check, `rm`, mark installed, rewrite journal.
 5. fsync all target directories; set journal `state:"committed"`; rewrite; fsync.
 On any error in the try: `#rollback`; if rollback itself fails → `TransactionCommitError("{msg}; rollback could not be confirmed: {e}", "unknown")`; else verify every original is back (hadOriginal → content digest equals `expectedDigest` (missing digest ⇒ not restored); not had → path must not exist) and throw `TransactionCommitError(msg, restored ? "unchanged":"unknown")`. Errors thrown before mutation (staging/validation outside the try) → `unchanged`. After success cleanup is best-effort (failure leaves the committed journal for next startup).
**Rollback** (records in reverse): `hadOriginal && backupExists`: target missing → `rename(backup,target)`; target equals `installedDigest` → remove target, rename backup→target; else (live file changed/untouched) → just delete the backup. `!hadOriginal && target equals installedDigest` → remove the target (never remove a concurrent writer's file). Always remove stage/backup leftovers; finally remove the journal.

### 5.14 Swift port changes (D19)
- **Process model.** `EditTransaction` runs §5.3–5.13 in process. The daemon RPCs `health`, `read`, `snapshotText`, `limitSnapshotCoverage`, `preflight`, `apply`, `search` and `listFiles` become direct calls, and `applyDialect` (not called by the Rust client) is not ported. There is no NDJSON protocol, no restart and no `generation` counter, so §5.2 does not apply. A failure before commit is `unchanged`. A failure during commit follows §5.13: rollback, then `unchanged` or `unknown` as it does today.
- **Handles.** Only public `r_` revision handles (03 §12.2 step 8) reach the model. The engine's internal snapshot ids may use any format.
- **Limits and journal.** The §5.7 limits (512 snapshots, 64 MiB, 6 versions per path), the §5.13 journal format, recovery and commit order, and the owner PID in the journal are unchanged.
- **Anchors.** The 2-letter line mark (03 §8.1) replaces `lineHash` in every emitted anchor and in internal `startHash`/`endHash`/`hash` checks. The 4-hex check in §5.9 is kept only for legacy input.
- **Range verification (F8).** For a range edit only the start and end lines are hash-checked. Interior lines are protected by the digest check and the rebase rules (§5.10–5.11). Phase 7 fixtures must expect this.
- **Block edit kinds.** `replaceBlock`, `insertAfterBlock` and `deleteBlock` are not in the Swift model-facing schema. A request that names them gets the §5.3 error text, `Block edit requested for {path}, but no block resolver is configured.`

## 6. Web search and web read (`src/web_search*.rs`)

### 6.1 Constants and paths
`CAPABILITY_ID="web-search"`; `DEFAULT_URL="http://127.0.0.1:8888"`; `STARTUP_TIMEOUT=15 s`; `AGENT_REACH_OPERATION_TIMEOUT=20 s`; `RESTART_BACKOFF=3 s`; `MAX_SEARCH_LOG_BYTES=8 MiB`; `AGENT_REACH_URL=https://github.com/Panniantong/agent-reach/archive/main.zip`; `EXA_MCP_URL=https://mcp.exa.ai/mcp`. HTTP agent: connect 3 s, read 20 s, write 5 s, **no redirects**. Managed root `<configDir>/search/`: `searxng-src/`, `venv/`, `settings.yml`, `searxng.log`, `agent-reach-venv/`, `agent-reach-node/`, `agent-reach-mcporter.json`, marker file `native-exa.enabled` (content `1\n`). Installed predicates: SearXNG = venv python + `searxng-src/searx/webapp.py` + `settings.yml` exist; Agent-Reach = venv python + `bin/agent-reach` + `agent-reach-node/node_modules/.bin/mcporter` + mcporter config; native = marker file.

### 6.2 Backend selection (`WebSearchBackend`: Auto|AgentReach|Searxng)
`parse(v)`: trimmed; none/empty/`auto` → Auto; `agent-reach`/`agent_reach`/`exa` → AgentReach; `searxng`/`searx` → Searxng; else `unknown web search backend '{v}'; expected auto, agent-reach, or searxng`. (Project-level `ServiceBackend`, Ch04 §11b, additionally has `mcp`.)
`search(request{query,max_results,language?,category?,time_range?,safe_search?,page?,backend})`:
1. cancel flag set → `cancelled`. `query = trim`; empty → `web_search requires a non-empty query`.
2. `has_searxng_only_filters = language||category||time_range||safe_search||page>1`.
3. AgentReach with such filters → `agent-reach web search does not support language/category/timeRange/safeSearch/page filters; use backend=searxng or backend=auto`; else `search_agent_reach`.
4. Searxng → `search_searxng`. Auto with filters → searxng.
5. Auto without filters: primary = native Exa (`search_native_at(EXA_MCP_URL)`) if the native marker exists, else Agent-Reach. On primary failure: if cancelled → `cancelled`; else try SearXNG; on its failure → error `Web search failed: {primary:#}; SearXNG fallback failed: {error:#}`; on success add `fallbackFrom` (`"exa"` if native else `"agent-reach"`) and `fallbackReason` (error text truncated to 320 chars with `…`).
All network work runs on a helper thread; the caller polls the cancel flag every 20 ms.

### 6.3 Native Exa (`search_native_at`)
`max_results` clamped 1..=20. POST JSON-RPC `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"web_search_exa","arguments":{"query":q,"numResults":n}}}` to the endpoint with headers `Content-Type: application/json`, `Accept: application/json, text/event-stream`, `MCP-Protocol-Version: 2025-03-26`. Body read ≤2,000,000 bytes (`Exa search response exceeded the size limit`). If the body (left-trimmed) starts with `{` it is the JSON; else the payload is all SSE lines starting `data:` (prefix removed, left-trimmed) joined by `\n`. Errors: `Exa search request failed: {e}`, `decode Exa MCP response`, JSON-RPC `error` → `Exa search failed: {error}`, missing `result` → `Exa MCP response missing result`, `result.isError==true` → `Exa search failed: {result}`. The `result` is normalized by `normalize_agent_reach_output` (§6.6), then `source:"exa"` and every result's `engines:["exa"]`.

### 6.4 SearXNG (`search_searxng`)
`ensure_ready` (§6.5) → base URL; GET `{base}/search?q=…&format=json` plus `language`, `categories`, `time_range`, `safesearch` (number), `pageno` (number) when provided (language/category ignored if blank). Errors: `SearXNG search failed: {e}`, `decode SearXNG JSON response`, missing array → `SearXNG returned a response without a results array`. Result normalized by `normalize_results(query, value, clamp(max,1,20))` (§6.6).
`ensure_ready`: configured URL = `searxng_url` set on the client, else env `YEET_SEARXNG_URL` (non-blank): trim trailing `/`, must parse as http/https with host and no credentials (`SearXNG endpoint must be an HTTP or HTTPS URL without credentials`), must answer `probe` (`GET {url}/config` returns JSON with an `engines` array) else `No SearXNG instance answered at {url}`. Otherwise (managed): reuse `base_url` if it still probes (else kill the child); if `DEFAULT_URL` probes use it; if within `restart_not_before` → `managed SearXNG restart is cooling down after a failed startup`; if not installed → `SearXNG is not installed. Run \`yeet search install searxng\`, or set YEET_SEARXNG_URL to an existing instance.`; rotate the log (> 8 MiB → rename to `searxng.log.1`); spawn `{venv python} -m searx.webapp` in `searxng-src` with env `SEARXNG_SETTINGS_PATH, SEARXNG_BIND_ADDRESS=127.0.0.1, SEARXNG_PORT=8888, SEARXNG_BASE_URL=http://127.0.0.1:8888/`, stdout+stderr appended to the log; poll every 125 ms up to 15 s (cancel → kill + `cancelled`; child exit → backoff 3 s + `SearXNG exited during startup with {status}. See {log}`; timeout → kill, backoff, `SearXNG did not become ready within 15 seconds. See {log}`).

### 6.5 Agent-Reach (`search_agent_reach`, `invoke_agent_reach`)
Args `{"query":q,"numResults":clamp(max,1,20)}`. A failure cooldown (`RESTART_BACKOFF` 3 s after any non-cancelled failure) rejects with `Agent-Reach is cooling down after a failed search: {error}`. Invocation: managed mcporter (with `MCPORTER_CONFIG`) if installed, else PATH `agent-reach` AND `mcporter`; none → `Agent-Reach is not installed for Yeet. Run \`yeet search install agent-reach\`, or install agent-reach + mcporter on PATH.` Command: `mcporter call exa.web_search_exa --args <json> --output text --no-oauth` (stdin null, hidden process group); 20 s timeout kills the process group (`Agent-Reach Exa {op} timed out after {timeout:?}`); non-zero exit → `Agent-Reach Exa {op} failed with {status}[: {stderr ≤500 chars}]`.

### 6.6 Result normalization (verbatim shapes)
`normalize_results` (SearXNG): `{query, source:"searxng", numberOfResults: value.number_of_results ?? len, results:[{title,url,snippet: truncate(strip_markup(content),420), publishedAt: publishedDate|published_at|null, category, engines: engines | [engine] | [], score}], answers, suggestions, corrections}` then `sparsify`: delete empty `answers/suggestions/corrections`; per result delete null `publishedAt/category/score` and empty `engines`. `truncate_chars(s,n)`: if >n chars → first n-1 chars + `…`. `strip_markup`: drop `<…>`, decode `&amp; &lt; &gt; &quot; &#39;`, collapse whitespace.
`normalize_agent_reach_output(query, output, max)`: empty → `Agent-Reach Exa search returned no output`; if the output parses as JSON collect results recursively (any object with an http(s) `url`: title=title|url, snippet=snippet|summary|text|first highlight (strip+420), publishedAt=publishedDate|publishedAt, engines `["agent-reach","exa"]`, score) and text blocks (`{"type":"text","text":…}`); else the raw output is one text block. For each text block while results < max: parse as JSON again, plus `collect_agent_reach_text_results` which splits on `\n---\n`, reads lines (leading `-*# ` stripped) `Title:`, `URL:`/`Url:` (strip `<>`), `Published Date:`/`Published:` (ignore `N/A`), content after `Highlights:`/`Text:`/`Summary:` (lines `...` dropped). Then keep only http(s) URLs, de-duplicate by URL, truncate to max. If no results, `answers = [truncate(all text joined by \n\n, 12000)]`; no results and no answers → `Agent-Reach Exa search returned no usable search evidence`. Output `{query, source:"agent-reach/exa", numberOfResults, results, answers, suggestions:[], corrections:[]}` sparsified.

### 6.7 `read_url(url, max_chars, cancel)` (web_read)
`validate_public_http_url` (§6.8); `max_chars` clamped 2000..=48000; if the native marker exists → direct fetch; else Agent-Reach `exa.web_fetch_exa` with `{"urls":[url],"maxCharacters":max}` (empty → `Agent-Reach Exa source fetch returned no content`; result `{url,source:"agent-reach/exa",status:200,contentType:"text/markdown",content: truncated,truncated}`); on failure fall back to direct fetch adding `fallbackFrom:"agent-reach/exa"` and `fallbackReason` (≤320 chars).
Direct fetch: `max_bytes = clamp(max_chars*4, 16000, 256000)`; manual redirect loop (≤4; `web source redirected too many times`, `web source redirect omitted Location`), each hop re-validated by `ensure_public_url`; header `User-Agent: Mozilla/5.0 (compatible; YeetResearch/0.1; +https://github.com/)`; content-type must start `text/` or contain `json`/`xml`/`html` else `web source has unsupported content type {ct}; only textual pages can be read directly`; body read up to max_bytes+1; HTML → `html_to_readable_text`; result `{url (original), finalUrl, source:"direct-http", status, contentType, content (first max_chars chars), truncated}`.
`html_to_readable_text`: tag scanner dropping `<script>/<style>/<noscript>` content (depth counter), inserting `\n` for `p div br li section article header footer h1–h6 tr` tags, decoding `&nbsp; &amp; &lt; &gt; &quot; &#39;`, then per line collapse whitespace, collapse repeated blank lines to one, trim.

### 6.8 SSRF rules (`ensure_public_url`)
Scheme http/https only (`web_read only accepts http:// or https:// URLs`); no credentials (`web_read refuses URLs containing user credentials`); host required; `localhost` and `*.localhost` refused (`web_read refuses local or private network URLs`); literal IPs checked directly; hostnames are resolved (`ToSocketAddrs`) and refused if ANY address is non-public (`web_read refuses hosts that resolve to local or private network addresses`; unresolvable → `could not resolve web source host {host}`). Non-public IPv4: private, loopback, link-local, unspecified, broadcast, multicast, `0.x`, `100.64.0.0/10`, `192.0.0.0/24`, `192.0.2.0/24`, `198.18.0.0/15`, `198.51.100.0/24`, `203.0.113.0/24`, `>=240.x`. Non-public IPv6: loopback, unspecified, multicast, `fc00::/7`, `fe80::/10`, `2001:db8::/32`, IPv4-mapped addresses by the IPv4 rules.

### 6.9 CLI and setup (`run_cli`, `install.rs`, `setup.rs`)
`yeet search [backend [builtin|mcp [SERVER]] | install [all|native|searxng|agent-reach] | status | test | path | remove [all|searxng|native|agent-reach] ]` (default `status`); errors `Usage: yeet search backend [builtin|mcp [SERVER]]` (>3 args) and the full usage string in source. `install all|native` writes the marker and returns `Native Exa web search enabled. No additional dependencies are required; run \`yeet search test\` to check connectivity.` `install searxng`: `git clone --depth 1 https://github.com/searxng/searxng.git` (or `git pull --ff-only`), `python -m venv` (python = env `YEET_PYTHON` or `python3`), `pip install --upgrade pip setuptools wheel pyyaml msgspec typing-extensions pybind11`, `pip install --use-pep517 --no-build-isolation -e <src>`, write `settings.yml` (verbatim in source with a fresh UUID `secret_key`, `bind_address 127.0.0.1`, `port 8888`, formats html+json, limiter off). `install agent-reach`: venv + `pip install --upgrade pip` + `pip install --upgrade <AGENT_REACH_URL>` + `npm install --prefix agent-reach-node mcporter` (npm = env `YEET_NPM` or `npm`) + config `{"mcpServers":{"exa":{"baseUrl":EXA_MCP_URL}}}`. Every subprocess has a 180 s limit (`{purpose} timed out after 180 seconds; check your network connection and try again`). `remove` deletes the managed pieces (refuses while a SearXNG still answers at the default URL). `setup.rs`: `WebSearchStatus{backend,server,selectedProvider,fallbackAvailable,native,agentReach,searxng,searxngUrl,mcp,path}` with `ProviderHealth{installed,connectivity: unknown|connected|unavailable,error}`; selection rule: mcp backend → `mcp`; builtin+native → `exa`; agent-reach backend or builtin+agent-reach installed → `agent-reach`; searxng backend or running/installed → `searxng`; else none. `setup_plan`/`repair_plan`, `test_web_search` (runs a real query `Yeet web search connection test`, `max_results 1`; MCP backend checks `web_search`+`web_read` tools via the sidecar, calls `web_search` with `{"query":…, "maxResults":1}`) — text strings verbatim in source.

## 7. Yeet's own MCP server (`src/mcp_server*`)

### 7.1 Transports
- **stdio** (`yeet mcpserver stdio [WORKSPACE|--workspace PATH] [--restrict-workspace]`): newline-delimited JSON-RPC on stdin/stdout. Parse error → `{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error: …"}}`; JSON nesting deeper than 64 containers → code `-32600` `MCP request nesting exceeds 64 levels` (id echoed if present); a batch array returns an array of responses (omitted if empty). On unix a reader thread feeds a 1 s polling loop that exits when the parent process disappears (`getppid` changed; or parent was init(1) at launch and no input arrived within 3 s). Broken pipe/reset/abort on write ends quietly with success.
- **HTTP** (daemon, §7.5): bind default `127.0.0.1:7332`; single endpoint `/mcp`.
`stdio-config` prints `{"command": <yeet exe>, "args": ["mcpserver","stdio",("--workspace",<path>)?,("--restrict-workspace")?]}`.
Workspace option parsing: `--workspace` needs a value (`--workspace requires a path`), once only (`workspace was specified more than once`); a bare non-dash word is the workspace if none yet; `--restrict-workspace` once; other → `unknown MCP server option: {v}`. `~`, `~/x`, `~\x` expand to home; relative paths resolve from the launch cwd; must canonicalize to an existing directory (`MCP workspace is not a directory: …`).

### 7.2 Protocol handling (`McpServer::handle`)
Requests must be objects with `jsonrpc:"2.0"` else error `-32600 Invalid Request` (id null). Notifications (no `id`) get no response. Protocol version of a request = `params._meta["io.modelcontextprotocol/protocolVersion"]`; if present, not `initialize`/`server/discover`, and unsupported → error `-32022` `Unsupported protocol version: {v}` with `data:{supported:[2026-07-28,2025-11-25,2025-06-18,2025-03-26,2024-11-05], requested:v}`. `modern = method=="server/discover" || version==2026-07-28`. Methods: `server/discover`; `initialize`; `ping` (legacy only, returns `{}`); `tools/list`; `tools/call`; others → `-32601 Method not found: {method}`. Handler errors → `-32602` with the message.
`initialize` result: `{protocolVersion (requested if supported else "2025-11-25"), capabilities:{tools:{listChanged:true}}, serverInfo:{name:"yeet",version:<crate version>}, _meta:<server meta>, instructions:"Yeet exposes five native tools and may additionally expose tools from MCP servers attached to the running daemon. Attached servers are proxied through this same MCP endpoint and can be added or removed without restarting Yeet."}`.
`server/discover` result: `{resultType:"complete", supportedVersions:["2026-07-28"], capabilities:{tools:{listChanged:true}}, _meta, instructions:"Yeet exposes its native work surface plus tools from MCP servers attached to the live daemon. Attached MCP tools are namespaced and proxied through the same Yeet MCP endpoint, so they do not need their own public tunnel. Every native Yeet tool accepts workspace to select the project directory for that call; attached tools retain their original schema.", ttlMs:1000, cacheScope:"session"}`.
Server meta: `{"io.modelcontextprotocol/serverInfo":{name:"yeet",version}, "com.yeet/harness":{buildRevision:<build rev>, schemaFingerprint:"sha256:"+hex(SHA-256(JSON bytes of the native tool definitions array))}}`. `modernize_result(r)` (modern requests only): `resultType` defaults `"complete"`, and server meta keys merged into `_meta`. `tools/list` (modern adds `ttlMs:1000, cacheScope:"session"`): result `{tools: native exported tools + attached proxied tools, _meta}`.

### 7.3 Native tool exports (`export_tool_definition`)
Native tools come from `direct_mcp_tool_definitions()` (Ch03 §15 — verbatim). Each exported tool = `{name, description: base + " Workspace can be selected per call with the workspace argument.", inputSchema: schema + properties.workspace = {"type":"string","minLength":1,"description":"Workspace directory for this call. Relative paths are resolved from the server default workspace. Omit to use the server default."}, annotations}`. `computer_use` additionally gets `properties.reset = {"type":"boolean","description":"Reset the persistent Computer Use JavaScript session. Use reset=true without code."}`, its `required` is removed and replaced by `anyOf:[{"required":["code"]},{"properties":{"reset":{"const":true}},"required":["reset"]}]`, and its description is `{base} Pass reset=true without code to reset persistent JavaScript bindings. Workspace can be selected per call with the workspace argument.` Annotations: `readOnlyHint` = name ∈ {read_file, web}; `destructiveHint` = ∈ {apply_file_edits, run_shell, computer_use}; `idempotentHint` = readOnly; `openWorldHint` = ∈ {run_shell, web, computer_use}.

### 7.4 `tools/call`
`params` must be an object (`tools/call params must be an object`); `name` required (`tools/call requires a tool name`). Non-object `arguments` → tool error `tool arguments must be an object`. Tool errors are results with `isError:true` and a single text content, not JSON-RPC errors.
- **Attached tool** (name not native): sync attachments (§7.6); unknown → tool error `unknown Yeet or attached MCP tool: {name}`; else forwarded via the sidecar `call_external_mcp_tool(server, tool, args)`; failure → `attached MCP tool {server}/{tool} failed: {error}`; modern results get `modernize_result`. Proxy name: `mcp_{part(server,16)}_{part(tool,28)}_{hex(SHA-256("server/tool")[..4])}` where `part` lowercases, maps non-ASCII-alnum to `_`, collapses repeated `_`, trims `_`, truncates, empty → `tool`. Exported attached definition: `{name: proxy, description: "[Attached MCP: {server}] {desc}" or "Tool {tool} from attached MCP server {server}.", inputSchema, annotations (or {}), title?, outputSchema?}`; list sorted by name.
- **Native tool**: `workspace` argument removed and resolved (`workspace must be a non-empty path string` otherwise; with `--restrict-workspace` the workspace must equal or descend from the default else `MCP workspace access is restricted to {default} and its descendants; requested {ws}`).
 - `read_file` with a `requests` key → `read_file accepts exactly one file per MCP call; use path with an optional line range`.
 - `run_shell`: exactly one of `command|executable|job` keys must be present (`run_shell requires exactly one of command, executable, or job`); `job` must be an object (`run_shell job must be an object`) and no other args (`run_shell job cannot be combined with execution options`) → executes `shell_job` with the job object as arguments.
 - `web`: `action` removed; `search`→`web_search`, `read`→`web_read`, else `web action must be search or read`.
 - `computer_use`: `reset` must be boolean (`computer_use reset must be a boolean`); exactly one of string `code` or `reset=true` (`computer_use requires exactly one of code or reset=true`); reset → `computer_use_reset`. While a computer_use call runs, native-app approval requests from the bridge are auto-approved by a helper thread (the explicit call is the authorization).
 - Execution runs in a per-workspace `WorkspaceRuntime` (a `ToolRegistry` with artifacts disabled, project disabled-capabilities and web backend refreshed before each call, `reset_direct_mcp_visibility()` before each call, model name from config, permission broker that **auto-denies** any shell/native prompt and records the denial). If the call fails after a denied prompt the error is `Yeet direct MCP tools cannot open an interactive approval prompt. Allow this operation through the workspace sandbox policy (autoApprove or unlimited) and retry. Original error: {error}`.
 - Success result: `{content:[{type:"text",text: compact(output)}], isError:false}`. `compact`: if the tool output parses as JSON, recursively drop null values, empty arrays/objects, keys `_meta resultType route durationMilliseconds stdoutBytes stderrBytes duplicateReadBytesAvoided contentAlreadyReturned`; for `read_file` also `snapshot requestedStartLine requestedEndLine refreshReplay`; for a synchronous `run_shell` result (has `exitCode`) also `command workingDirectory succeeded`; `stdoutTruncated`/`stderrTruncated` when false; a JSON string unwraps to its text; non-JSON output passes through. Errors from the edit client (`EditFailure`) are rendered as a JSON text `{"error":message,"code":code,"mutationOutcome":outcome}`.

### 7.5 HTTP server (`http.rs`, `http/*`)
Limits: headers ≤64 KiB, body ≤8 MiB, 30 s per-connection read/write timeouts, ≤64 concurrent worker threads (4 MiB stacks; overflow → `429 {"error":"server_busy","error_description":"Yeet MCP has reached its concurrent HTTP connection limit; retry shortly"}` with `Retry-After: 1`), one request per connection (`Connection: close`), HTTP/1.0/1.1 only, header names lowercased. Requests: `METHOD TARGET VERSION`, `Content-Length` bodies only. Response reasons table: 200 OK, 201 Created, 202 Accepted, 302 Found, 400, 401, 403, 404, 405, 408, 429, 500, 503. Read errors → 408 for timeout/would-block else 400 with `{"error":"invalid_request","error_description":…}`. Routing errors → 400 for `/authorize /token /register /mcp` prefixes, else 500.
Public URL: `--public-url` normalized (http/https, host, no credentials/query/fragment; path `/` → `/mcp`) else inferred `http://{bind_host}:{port}/mcp` (wildcard binds `0.0.0.0`/`::` require `--public-url`; IPv6 hosts bracketed). Issuer = public URL origin with path `/`.
Routes:
| Method + path | Behavior |
|---|---|
| GET `/health` | `{"ok":ready,"alive":healthy,"service":"yeet-mcpserver","mcp":<public url>,"runtime":{healthy,ready,total,available,busy,dead,runtimeThreads:{active,policy:"elastic"}}}`; 200 if ≥1 available runtime else 503 |
| GET `/ready` | same without `alive`; 200/503 |
| GET `/.well-known/oauth-protected-resource` (and `/mcp` suffix) | `{resource, authorization_servers:[issuer], scopes_supported:["mcp"], bearer_methods_supported:["header"]}` |
| GET `/.well-known/oauth-authorization-server` | `{issuer, authorization_endpoint:/authorize, token_endpoint:/token, registration_endpoint:/register, response_types_supported:["code"], grant_types_supported:["authorization_code","refresh_token"], code_challenge_methods_supported:["S256"], token_endpoint_auth_methods_supported:["none"], scopes_supported:["mcp", the 3 Gemini compat scopes, "offline_access"], client_id_metadata_document_supported:true, authorization_response_iss_parameter_supported:true}` |
| POST `/register` | requires OAuth enabled (`OAuth authentication is not enabled for this MCP daemon`); dynamic client registration → 201 |
| GET `/authorize` | parse+validate request → HTML page (§7.7) |
| POST `/authorize` | form with `access_key`; success → 302 to `redirect_uri?code=…&iss=…[&state=…]` |
| POST `/token` | form; success 200 token JSON; errors 400 `{"error":"invalid_grant","error_description":…}` |
| POST `/mcp` | see below |
| DELETE `/mcp` | origin + auth checks; requires `Mcp-Session-Id` (400 `invalid_session`/`Mcp-Session-Id is required to terminate an MCP session`); removes it → 204, unknown → 404 `invalid_session`/`MCP session is unknown or already expired` |
| GET `/mcp` | 405 text `MCP uses HTTP POST. The legacy HTTP+SSE GET transport is not served.` |
| other | 404 `Not found` |
`POST /mcp`: (1) `browser_origin_allowed`: no `Origin` header → allowed; otherwise host must be `localhost`/`127.0.0.1`/`[::1]`/`::1` or equal (host+port) to the public URL, else 403 `{"error":"forbidden_origin"}`. (2) auth (§7.7) else 401 with `WWW-Authenticate`. (3) parse JSON (nesting limit → 400 `invalid_request`/`MCP request nesting exceeds the server safety limit`). (4) header `MCP-Protocol-Version` is injected into every request's `params._meta["io.modelcontextprotocol/protocolVersion"]` (if absent). (5) session routing: `Mcp-Session-Id` header present → known session pool or 404 `invalid_session`/`MCP session is unknown or expired; initialize a new session`; absent and the payload contains an `initialize` request → create session (UUID); absent otherwise → "legacy" shared lanes. (6) runtime errors → JSON-RPC error code `-32001` `Yeet MCP runtime is temporarily unavailable; retry shortly: …` (shaped per request id(s)). (7) response: JSON 200 with headers `MCP-Protocol-Version` (result.protocolVersion, else request header, else `2026-07-28`) and `Mcp-Session-Id` when a session was created; no response (notification) → 202 empty.
Runtime model: each session owns a pool of **runtime lanes** (each lane = a dedicated 8 MiB-stack thread hosting one `McpServer` created lazily; a lane initializes with an internal `initialize` within 15 s). Legacy (session-less) calls use shared lanes with affinity: requests referencing `snapshot`/`jobId` handles are pinned to the lane that produced them (handle map ≤8192 entries, idle TTL 30 min; handles from two lanes in one request → error `legacy MCP request references state from multiple runtime lanes (…); re-read the affected state in one call or use MCP sessions`); `computer_use`, background `run_shell`, and `shell_job` without jobId are sticky per workspace (TTL 30 min); `read_file/read_files/apply_file_edits/list_files/search_workspace` prefer one lane per workspace; otherwise a free lane (round-robin start) is used or a new lane appended when all are busy; fixed-lane waits poll every 10 ms up to 15 s (`MCP runtime lane N stayed busy for 15000 ms; retry shortly (…)`). Idle legacy lanes are reaped after 5 min (sweep every 30 s) unless shell jobs are running or handles pin them; idle sessions are dropped after 30 min unless in use or running jobs. A Swift port may simplify lanes to one actor per workspace but must keep: session semantics, handle affinity (snapshots are per-runtime state), 202 for notifications, and the error codes above.

### 7.6 Attachments (`attachments.rs`) and external MCP registry
Registry file `<configDir>/mcpserver/external-{port}.json`: `{"version":1,"servers":{name:McpServerConfiguration}}` (private perms, temp+atomic replace; load rejects other versions `unsupported external MCP registry version …`). `McpServerConfiguration` JSON: stdio `{name,transport:"stdio",command,args?,env?,cwd?}` or http `{name,transport:"http",url,headers?}`. Name rule: first char ASCII alnum, rest alnum or `. _ -` (`MCP server name must use letters, digits, dot, underscore, or dash: {n}`); stdio needs non-blank command (`MCP stdio command is required`); http needs http/https URL (`MCP HTTP URL is required`, `invalid MCP HTTP URL`, `MCP HTTP URL must use http or https`). `attach_many` counts changed entries, persists, bumps `generation`. `import` accepts standard `{"mcpServers":{name:{type|transport, command,args,env,cwd, url,headers}}}`: transport from `type`/`transport` (`stdio`; `http`/`streamable-http`/`streamableHttp`, case-insens.; else `unsupported MCP transport for {name}: {v}`), or inferred (command → stdio, url → http), else `MCP server {name} requires type/transport, command, or url`.
`sync_attached_tools`: compares registry generation; removes servers that changed/disappeared from the sidecar (`remove_external_mcp_server`), (re)registers new ones (`set_external_mcp_server`), lists each server's tools (sorted by name), builds proxy tool names/definitions; if any server's listing failed the generation is NOT recorded (retry next call; message to stderr `yeet mcpserver: attached MCP {name} is unavailable: {error}`).

### 7.7 Authentication (`auth.rs`, `http/auth_support.rs`)
Files in `<configDir>/mcpserver/` (dir 0700, files 0600): `auth-{port}.json` `{"version":1,"mode":"none|key|oauth","keyHash":"<argon2 PHC>"|null}` (deny unknown fields; default mode **key**, no key), marker `oauth-{port}.enabled` (content `enabled\n`). Key: ≥16 chars after trim (`MCP access key must be at least 16 characters`), hashed with Argon2 (default params, random salt from a UUID); `generate_key` = `yeet_mcp_` + two UUID simples; `clear_key` sets mode none and clears OAuth marker. `set_mode(key|oauth)` requires a key; OAuth additive enable requires a key and cannot be disabled while mode is oauth.
Authorization of `/mcp`: mode none and OAuth disabled → allowed; else need `Authorization: Bearer <token>` (scheme case-insens.): accepted if mode key/oauth and token verifies as the access key (Argon2), or OAuth enabled and the token is a live OAuth access token for this resource with a scope set allowing `mcp`. 401 body `{"error":"unauthorized"}`, header `WWW-Authenticate: Bearer` or, if OAuth is in play, `Bearer resource_metadata="<issuer>.well-known/oauth-protected-resource", scope="mcp"`.
OAuth server: in-memory stores (codes TTL 5 min; access tokens 12 h; refresh tokens 30 d; ≤1024 dynamically registered clients, `OAuth client registration capacity reached`; authorization failures rate-limit: >=10 within 60 s → `too many failed authorization attempts; retry in a minute`; success clears). Authorize params: `response_type=code`, `code_challenge_method=S256`, `client_id`, `redirect_uri`, `code_challenge` (≥32 chars `invalid PKCE code_challenge`), optional `state`, `resource` (must equal the MCP URL `OAuth resource does not match this MCP server`), `scope` (default `mcp`; each scope must be `mcp`, `offline_access` or one of `ACCESS_VIEW_MANAGE_MCP_CONTENT`, `SHARE_THROUGH_MCP_CONVERSATION_INFO`, `TRIGGER_TOOLS_AND_FUNCTION`, and `mcp` must be present — else `unsupported OAuth scope`). Client validation: registered DCR client (redirect must be registered) or a **CIMD** `https://…/path` client_id URL (fetched with 5 s timeout, no redirects, ≤128 KiB; its `client_id` must equal the URL and list the redirect URI). `redirect_uri`: no credentials/fragment; https, or http on localhost/127.0.0.1/::1. Authorize page HTML is generated by `authorization_page` (verbatim in source, all values HTML-escaped). Token endpoint: `authorization_code` (single-use code, bindings of redirect/client/resource, PKCE `BASE64URL(SHA-256(verifier))`) and `refresh_token` (single-use rotation; scope may only narrow: `refresh token scope escalation is not allowed`); response `{access_token:"mcp_oauth_"+…, token_type:"Bearer", expires_in:43200, refresh_token:"mcp_refresh_"+…, scope}`. DCR response `{client_id:"dcr_…", client_id_issued_at, redirect_uris, grant_types, response_types:["code"], token_endpoint_auth_method:"none"}`.

### 7.8 Daemon CLI (`daemon.rs`) — files and control protocol
`yeet mcpserver start|run|restart|status|stop|list|config|attach|detach|attachments|import|external|auth …|stdio|stdio-config|help` (help text verbatim in source §HELP). Per-port files in `<configDir>/mcpserver/`: `daemon-{port}.json` (`{version:1,bindHost,port,defaultWorkspace,restrictWorkspace,publicUrl}`), `daemon-{port}.sock` (control socket, private), `supervisor-{port}.lock` (exclusive flock = single-owner), `daemon-{port}.log`, `external-{port}.json`, `auth-{port}.json`, `oauth-{port}.enabled`. `start` self-daemonizes (`spawn_detached` re-running `mcpserver __daemon --port N`), unless running under systemd (then = `run`). Start flow: existing daemon on the same binary SHA-256 → report status (error if runtime overrides given: use `restart`); older binary → stop then continue; load/merge config, generate access key on first start for key/oauth modes, `validate_security` (unauthenticated daemons only on loopback; OAuth on non-loopback binds needs `--public-url` https; auth key required), ensure bind available, spawn, poll status up to 80×50 ms. Control socket protocol (one line request, then half-close; response text): `status` → DaemonStatus JSON `{address,port,publicUrl,defaultWorkspace,restrictWorkspace,authMode,keyEnabled,oauthEnabled,log,pid,binarySha256,ownedChildren}`; `stop`; `attach {McpServerConfiguration JSON}`; `import [servers JSON]`; `detach NAME`; `attachments`. Control timeout 750 ms. The daemon does NOT hot-restart when its executable changes.

## 8. MCP client runtime (sidecar `RuntimeSource/src/mcp.ts`, `mcp-auth.ts`, `sse.ts`)

### 8.1 Constants and config
`MCP_PROTOCOL_VERSION="2026-07-28"`, legacy `2025-11-25`; client info `{name:"yeet",version:"0.1.0"}`; capabilities `{elicitation:{form:{}}}`; connect timeout 15 000 ms; request timeout 60 000 ms (tools/list wrapped with it). Config file `<configDir>/mcp.json` `{"version":1,"servers":{name:config}}` (dir 0700, file 0600, atomic temp+rename); credentials `<configDir>/mcp-credentials.json` (0600). Server-name regex `^[A-Za-z0-9][A-Za-z0-9._-]*$`. Runtime-only servers (`setRuntimeServer`) live in memory (used for Open Computer Use).
### 8.2 Modern vs legacy
**Stdio** (`StdioMcpConnection`): spawn `command args` with `env = process.env + config.env`, `cwd`; stderr ignored; NDJSON. `connect`: send `server/discover` (modern params get `_meta` with protocolVersion/clientInfo/clientCapabilities); success ⇒ era modern, protocol `2026-07-28`; on JSON-RPC error `-32601`, `-32022`, undefined code, or `-32603 "Unsupported method: server/discover"` fall back: respawn if the child died, `initialize{protocolVersion:2025-11-25, capabilities, clientInfo}`, then notification `notifications/initialized`; era legacy, protocol = result.protocolVersion. Other errors close and rethrow. Cancel: abort sends `notifications/cancelled{requestId,reason:"Cancelled by Yeet"}` and rejects. Child exit/stdin error/spawn error reject all pending with `MCP server {name} exited (…)`, `… stdin failed: …`, `… failed to start: …`. Server→client requests: only `elicitation/create` is supported (others → error `-32601 Unsupported MCP client request: {method}`): extract app bundle id/name from `_meta.tool_params` etc.; requires `_meta.codex_approval_kind=="mcp_tool_call"`, mode absent or `form`, and a bundleId or app name, else respond `{result:{action:"decline"}}`; otherwise ask the host approval handler (`NativeAppApprovalRequest`, Ch04 §5.2); denied/error ⇒ decline; approved ⇒ `{result:{action:"accept", content:{source:"yeet-computer-use-approval", scope:"session", bundleId?, appName?}, scope:"session"}}`.
**HTTP** (`HTTPMcpConnection`): each request POST to `config.url` with headers `content-type: application/json`, `accept: application/json, text/event-stream`, `MCP-Protocol-Version`, `Mcp-Method: <method>`, config headers, `MCP-Session-Id` if known; for `tools/call`, `resources/read`, `prompts/get` also `Mcp-Name` (tool name or URI, header-encoded) and for `tools/call` with a schema, `Mcp-Param-<X>` headers for schema properties annotated `x-mcp-header` (string/integer/boolean only; invalid annotation/duplicate → `McpError`; non-matching types skipped). Header-value encoding: visible ASCII with no leading/trailing space and not looking like `=?base64?…?=` is sent raw, else `=?base64?<base64 utf8>?=`. Non-OK non-JSON responses → `MCP HTTP {status}: {text}`. Response is JSON or SSE (events parsed by `parseSSE`; the one whose `id` equals the request id wins). Era fallback: if a modern request errors with `server not initialized` → switch to legacy and run `initialize` + `notifications/initialized` (stores `Mcp-Session-Id`); if the error matches `unsupported protocol version` → switch to legacy and retry. `close()` sends `DELETE` with the session id (best effort).
### 8.3 Manager API
`login(name, {token|clientId|scope|finish|logout})`, `setServer/removeServer` (disconnect first; remove also deletes saved credentials), `listServers` (sorted; `connected`, `protocol`, `era`), `listTools(server?)` (paginated via `nextCursor`; HTTP tools whose schema has invalid `x-mcp-header` annotations are skipped; output sorted by `qualifiedName` `server/tool`), `callTool(server,name,args)` (looks the tool up first: `Unknown MCP tool {server}/{name}`; result `{content[], structuredContent?, isError?, feedback?, _meta?}`), `callQualifiedTool("server/tool")` (`MCP tool must use server/tool form: …`), resources and prompts list/read/get (paginated; shapes in source), `disconnect`, `close`. Unknown server → `Unknown MCP server: {name}`. HTTP connections inject `Authorization: Bearer <token>` from `McpAuth.bearer` with `redirect:"error"`.
### 8.4 SSE parser (`sse.ts`)
Line-based (`\n`, `\r\n`, `\r`; a trailing CR waits for the next chunk), comment lines (`:`) ignored, fields `event`, `data` (multiple joined by `\n`), `id`; single leading space after the colon stripped; blank line dispatches (only if ≥1 data line); EOF flushes a final partial `data:` line.
### 8.5 MCP client OAuth (`mcp-auth.ts`)
Credential `{url, access_token, refresh_token?, expires_at?, token_endpoint?, client_id?}` keyed by server name; all URLs must be HTTPS (or loopback HTTP), no credentials. `bearer`: returns undefined if no credential or URL mismatch; refreshes when `expires_at <= now+30 s` using `grant_type=refresh_token` (+`client_id`, `resource`) else error `Run yeet mcp login {name} again: token expired`. `start(name, resource, clientId?, scope?)`: discover `/.well-known/oauth-protected-resource[<path>]` (fallback to root) — `resource` must equal the URL and list authorization servers; fetch `/.well-known/oauth-authorization-server[<issuer path>]`, issuer must match, must support PKCE `S256`; start a loopback HTTP listener on a random port (`http://127.0.0.1:{port}/callback`, 180 s timeout, state check); dynamic registration (`client_name:"Yeet"`, public client) unless `clientId` given (else error `OAuth server requires --client-id (dynamic registration unavailable)`); authorization URL carries `response_type=code, client_id, redirect_uri, state (32 random bytes b64url), code_challenge (S256 of 32-byte verifier), code_challenge_method, resource, scope (given or protected-resource scopes_supported joined)`; the returned URL is shown to the user; `finish(name)` awaits the code exchange (`grant_type=authorization_code`, `code_verifier`, `resource`) and saves the credential. Endpoint calls have a 15 s timeout and no redirects (`MCP authentication endpoint returned HTTP {status}`).

## 9. Provider request reasoning policy (`RuntimeSource/src/request-policy.ts`)

Pure function `withReasoningPolicy(request: CallRequest) -> CallRequest`, applied by the sidecar to every model call before the provider adapter. It never overrides explicit caller-supplied `providerOptions`. Inputs: `request.model` (`provider/model`, parsed by `parseModelId`), `request.metadata.reasoningLevel` (trim+lowercase; valid only if in {low,medium,high,xhigh,max}, else `requested = undefined`), `request.metadata.purpose` (`auxiliary` iff `"session-title"` or `"context-compaction"`), `providerOptions` (`existing`, default `{}`), `toolChoice`, `temperature`, `maxTokens`. `record(x)` = x if plain object (non-array) else `{}`.

Helpers:
- `gptVersion(m)`: regex `^gpt-(\d+)(?:\.(\d+))?` → {major, minor(default 0)}.
- `openAIAuxiliaryEffort(m)`: no version → `"minimal"`; major>5 → `"low"`; major==5 && minor>=6 → `"none"`; else `"minimal"`.
- `normalizeOpenAIEffort(m, req)`: if req ∈ {xhigh,max} and NOT (version && (major>5 || (major==5&&minor>=6))) → `"high"`; else req unchanged.
- `claudeVersion(m)`: regex (case-insens., on trimmed) `^claude-(fable|mythos|opus|sonnet|haiku)-(\d{1,2})(?:[.-](\d{1,2}))?(?![\d])` → {family lowercased, major, minor default 0}.
- `anthropicEffort(m, req)`: no version → undefined; `modern = major>=5 || (major==4 && minor>=6 && family!="haiku")`; not modern → undefined; if req ∈ {xhigh,max} and major==4 and minor==6 → `"high"`; else req.
- `supportsAnthropicProgressUpdates(m)`: true if `^claude-(?:fable|mythos)-5(?:\.|-|$)` OR `^claude-(?:opus|sonnet)-5[.-](?:5|[6-9]|\d{2,})(?:-|$)` OR `^claude-(?:fable|mythos|opus|sonnet)-[6-9](?:\.|-|$)`.
- `geminiThinkingConfig(m, req)`: `^gemini-3(?:\.|-|$)` → `{thinkingLevel}` where level = `high` if req ∈ {xhigh,max} else req; for `^gemini-3-pro-preview(?:-|$)` medium→high; for `^gemini-3\.1-flash-lite-image(?:-|$)` anything but high→high. `^gemini-2\.5-(?:pro|flash|flash-lite)(?:-|$)` → `{thinkingBudget}`: low 1024, medium 8192, else 24576. Else undefined.

Routing: `openCode = provider ∈ {opencode, opencode-go}`; `routedModel = parsed.model` with any `vendor/` prefix removed (text after the first `/`); `anthropicRoute = provider ∈ {anthropic, claude, claude-api} || (openCode && routedModel startsWith "claude-")`; `geminiRoute = provider ∈ {gemini, gemini-web} || (openCode && routedModel startsWith "gemini-")`.

Branches in order (first match returns):
1. **OpenAI family**: provider ∈ {openai, codex-cli, opencode, opencode-go} AND routedModel matches `^(?:gpt-|o\d|muse-spark-|grok-)`.
   - If `existing.reasoning` defined: if its `summary` is defined return request unchanged; else set `reasoning = {...reasoning, summary:"auto"}`.
   - Else `effort = requested ? normalizeOpenAIEffort : auxiliary ? openAIAuxiliaryEffort : "low"`; `providerOptions.reasoning = {effort, summary:"auto"}`.
2. **Anthropic route**: `effort = anthropicEffort(routedModel, requested ?? (auxiliary ? "low" : "high"))`; `adaptive = effort!==undefined || routedModel matches ^claude-mythos-preview(?:-|$)`; `manual = ^claude-(?:sonnet|opus|haiku)-4(?:[.-](?:1|5))?(?:-|$) || ^claude-3[.-]7-sonnet(?:-|$)`. `thinking = existing.thinking`. `compatible = toolChoice != "required" && typeof toolChoice != "object" && (temperature undefined || ==1)`. If not auxiliary && compatible && thinking undefined: adaptive → `{type:"adaptive", display:"updates"}` if `supportsAnthropicProgressUpdates` else `{type:"adaptive"}`; else manual → `maximum = maxTokens ?? 4096`, `desired = requested=="medium" ? 8192 : (requested && requested!="low") ? 24576 : 1024`, `budget = min(desired, floor(maximum/2))`, if `budget>=1024` → `{type:"enabled", budget_tokens:budget}`. `addEffort = existing.output_config.effort undefined && effort && (requested || auxiliary)`. If thinking unchanged and !addEffort → request unchanged; else `providerOptions = {...existing, thinking (if defined), output_config:{...existing.output_config, effort} (if addEffort)}`.
3. **Gemini route**: `supported = geminiThinkingConfig(routedModel, requested ?? "low")`; undefined → unchanged. `explicit = existing.generationConfig.thinkingConfig`. `thinkingConfig = {...(explicit defined ? record(explicit) : (requested||auxiliary) ? supported : {}), ...(!auxiliary && record(explicit).includeThoughts undefined ? {includeThoughts:true} : {})}`. If auxiliary && explicit defined → unchanged. Else `providerOptions.generationConfig = {...generationConfig, thinkingConfig}`.
4. **EXAONE** (`provider == "exaone"`): `effort` = undefined if `existing.reasoning_effort` defined; else low→`"low"`, medium/high→`"high"`, xhigh/max→`"max"`, none-requested: auxiliary→`"low"` else undefined. `providerOptions = {...existing, reasoning_effort (if effort), chat_template_kwargs:{preserve_thinking:true, ...existing kwargs}}` (caller kwargs win).
5. **OpenRouter**: if `existing.reasoning` defined: if it has `enabled`, `effort` or `max_tokens` → unchanged; else `{...reasoning, enabled:true}`. Else split `parsed.model` on `/` → vendor + rest; `baseEffort = requested ?? "low"`; `effort = vendor=="openai" && rest ? normalizeOpenAIEffort(rest, baseEffort) : baseEffort`; `reasoning = (requested||auxiliary) ? {effort} : {enabled:true}`.
6. Providers in {openai, codex-cli, opencode, opencode-go, openrouter, exaone, anthropic, claude, claude-api, antigravity, gemini, gemini-web} not matched above → unchanged.
7. Any other provider (custom OpenAI-compatible): if `requested` and `existing.reasoning` undefined (and provider ∉ {anthropic, claude, gemini, gemini-web}) → `providerOptions.reasoning = {effort: requested}`; else unchanged. (Adapters retry without `reasoning` if the endpoint rejects it — see the sidecar's unsupported-parameter retry.)

## 10. Security rules (summary of enforcement points; each is specified above)
- **Sandbox is intersection-only**: a project policy can only narrow the trusted maximum (§1); `.yeet/sandbox.json` is validated strictly (unknown fields rejected).
- **Shell**: every command is parsed (§3) and classified; mutating/unknown commands need approval unless the sandbox mode is `autoApprove`/`unlimited`; commands run inside the OS sandbox (macOS profile §2) with a scrubbed non-interactive environment; `.yeet/` and `.git` metadata are write-protected inside the workspace profile.
- **Edit**: `PathGuard` (§5) rejects traversal/escape, symlink escape, and protected paths; writes are transactional with recovery after crash. The Swift port runs the transaction in process under the same guard and journal (§5.14).
- **Network**: web read refuses private/loopback/link-local hosts at every redirect hop and after DNS resolution (§6.8); no credentials in URLs.
- **MCP server**: loopback bind by default; unauthenticated daemons only on loopback; Origin check on browser requests; Argon2-hashed key; OAuth with PKCE S256, single-use codes, token TTLs; direct MCP tools auto-deny interactive prompts (§7.4); optional `--restrict-workspace`.
- **MCP client**: credentials stored 0600; HTTPS required for OAuth endpoints (loopback exception); redirects refused on auth endpoints; elicitation approvals only for `mcp_tool_call` approvals with a named app.
- **Secrets never logged**: access keys are shown once at generation; only hashes are persisted.

## 11. Porting notes
- **tree-sitter-bash** (§3): the policy depends on a real bash AST. Options in Swift: bind tree-sitter C library + `tree-sitter-bash` grammar via SwiftTreeSitter (preferred, identical node kinds), or hand-write a conservative parser that returns "unknown ⇒ requires approval" for anything it does not understand (safe fallback: never classify as read-only unless fully understood).
- **Sandbox**: macOS only needs the `sandbox-exec -p <profile>` path (§2). Linux Landlock (`nono`) and Windows AppContainer need not be ported for a macOS target; `sandbox-exec` is deprecated but functional — keep an abstraction (`SandboxLauncher`) so App Sandbox/other mechanisms can replace it.
- **SQLite**: the memory store uses rusqlite (Ch05); use GRDB or SQLite3 directly with the same schema. Edit/MCP/web chapters need no database.
- **HTTP server (§7.5)**: use SwiftNIO or Network.framework; keep one-request-per-connection semantics, the 64 KiB/8 MiB limits and 30 s timeouts. Argon2: use libsodium/`Argon2Swift` with default (argon2id, PHC string) parameters compatible with the Rust `argon2` crate default (`Argon2id`, m=19456, t=2, p=1 — UNVERIFIED: version of crate defaults not checked in Cargo.lock).
- **Edit daemon (§5)** is TypeScript. D19: port it in process as `EditTransaction` (§5.14), not as a Node subprocess. The public contract is what the model sees: `r_` + SHA-256 hex of normalized text for handles, and the 2-letter line mark (03 §8.1) for anchors. The daemon's internal `s_` handles and its 4-hex `lineHash` are not public. Keep the TypeScript daemon only as the Phase 7 oracle.
- **Candle → Core ML/MLX**: see Ch05 (embedder); unrelated to this chapter.
- **Concurrency**: the Rust code uses threads + cancel flags polled at ~20 ms; in Swift map to structured concurrency with `Task.isCancelled`; subprocess kill semantics (process-group SIGKILL after grace) must be preserved.

## 12. UNVERIFIED (this chapter)
| ID | Item | What was checked |
|---|---|---|
| U-06-01 | Argon2 parameter defaults of the Rust crate version | Source uses `Argon2::default()`; crate version/params not inspected |
| U-06-02 | OUT OF SCOPE for the macOS Swift port (§2.10 is informational): Linux (`nono` Landlock/seccomp) and Windows (`io_harness` AppContainer) backends are summarized from `src/shell.rs` call sites only; crate internals deliberately not specified because the Swift target uses the macOS Seatbelt path specified verbatim in §2 | `src/shell.rs` read in full; nono 0.75 source present in the cargo registry but not needed |
| U-06-03 | Exact CLI usage/help strings, `settings.yml` template and setup/repair prose texts for `yeet search` and `yeet mcpserver help` | Reproduced in the source appendix (§13) rather than inlined |
| U-06-04 | Behavior on platforms other than macOS/Linux | Not exercised |
## 13. Appendix — reference source (normative, non-test)

#### `src/shell.rs`
```rust
use std::{
    collections::BTreeMap,
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

#[cfg(target_os = "linux")]
use std::collections::HashSet;
#[cfg(unix)]
use std::io::Write;

use anyhow::{Context, Result, bail};
#[cfg(target_os = "linux")]
use serde::Deserialize;
use serde::Serialize;

use crate::harness::sandbox::{
    SandboxMode, SandboxPolicy, SandboxStore, WorkspaceRead, validate_relative_path,
};
use crate::platform::{TrackedChild, configure_process_group, display_path};

mod environment;
pub mod log;
pub mod selection;
use log::ShellOutputLog;
use selection::{LaunchSpec, select};

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShellResult {
    pub command: String,
    pub working_directory: String,
    pub exit_code: i32,
    pub succeeded: bool,
    pub duration_milliseconds: u128,
    pub stdout_bytes: usize,
    pub stderr_bytes: usize,
    pub stdout_truncated: bool,
    pub stderr_truncated: bool,
    pub stdout: Option<String>,
    pub stderr: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub final_working_directory: Option<String>,
}

#[derive(Clone)]
pub struct ShellProgress {
    inner: Arc<Mutex<ShellProgressState>>,
    log: Option<ShellOutputLog>,
    stop_readers: Arc<AtomicBool>,
    #[cfg(unix)]
    terminal: Arc<Mutex<Option<std::fs::File>>>,
}

struct ShellProgressState {
    stdout_bytes: usize,
    stderr_bytes: usize,
    stdout_tail: TailBuffer,
    stderr_tail: TailBuffer,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShellProgressSnapshot {
    pub stdout_bytes: usize,
    pub stderr_bytes: usize,
    pub stdout_tail: Option<String>,
    pub stderr_tail: Option<String>,
}

#[derive(Clone, Copy)]
enum ShellStream {
    Stdout,
    Stderr,
    Pty,
}

impl ShellProgress {
    pub fn new(tail_bytes: usize) -> Self {
        let tail_bytes = tail_bytes.clamp(256, 64 * 1024);
        Self {
            log: None,
            stop_readers: Arc::new(AtomicBool::new(false)),
            #[cfg(unix)]
            terminal: Arc::new(Mutex::new(None)),
            inner: Arc::new(Mutex::new(ShellProgressState {
                stdout_bytes: 0,
                stderr_bytes: 0,
                stdout_tail: TailBuffer::new(tail_bytes),
                stderr_tail: TailBuffer::new(tail_bytes),
            })),
        }
    }

    pub fn with_log(mut self, log: ShellOutputLog) -> Self {
        self.log = Some(log);
        self
    }

    pub fn snapshot(&self) -> ShellProgressSnapshot {
        let state = self
            .inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let stdout_tail = state.stdout_tail.ordered();
        let stderr_tail = state.stderr_tail.ordered();
        ShellProgressSnapshot {
            stdout_bytes: state.stdout_bytes,
            stderr_bytes: state.stderr_bytes,
            stdout_tail: (!stdout_tail.is_empty())
                .then(|| String::from_utf8_lossy(&stdout_tail).into_owned()),
            stderr_tail: (!stderr_tail.is_empty())
                .then(|| String::from_utf8_lossy(&stderr_tail).into_owned()),
        }
    }

    fn push(&self, stream: ShellStream, bytes: &[u8]) {
        if let Some(log) = &self.log {
            log.push(
                match stream {
                    ShellStream::Stdout => "stdout",
                    ShellStream::Stderr => "stderr",
                    ShellStream::Pty => "pty",
                },
                bytes,
            );
        }
        let mut state = self
            .inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        match stream {
            ShellStream::Stdout | ShellStream::Pty => {
                state.stdout_bytes = state.stdout_bytes.saturating_add(bytes.len());
                state.stdout_tail.push(bytes);
            }
            ShellStream::Stderr => {
                state.stderr_bytes = state.stderr_bytes.saturating_add(bytes.len());
                state.stderr_tail.push(bytes);
            }
        }
    }

    #[cfg(unix)]
    pub fn terminal_input(&self, data: &[u8]) -> Result<()> {
        let mut terminal = self.terminal.lock().unwrap_or_else(|p| p.into_inner());
        let file = terminal
            .as_mut()
            .ok_or_else(|| anyhow::anyhow!("PTY is not running or is not ready"))?;
        file.write_all(data)?;
        Ok(())
    }

    #[cfg(unix)]
    pub fn terminal_resize(&self, rows: u16, cols: u16) -> Result<()> {
        use std::os::fd::AsRawFd;
        if rows == 0 || cols == 0 {
            bail!("Terminal dimensions must be nonzero");
        }
        let terminal = self.terminal.lock().unwrap_or_else(|p| p.into_inner());
        let file = terminal
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("PTY is not running or is not ready"))?;
        let size = libc::winsize {
            ws_row: rows,
            ws_col: cols,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        if unsafe { libc::ioctl(file.as_raw_fd(), libc::TIOCSWINSZ, &size) } == -1 {
            return Err(std::io::Error::last_os_error().into());
        }
        Ok(())
    }

    #[cfg(unix)]
    pub fn terminal_close(&self) {
        *self.terminal.lock().unwrap_or_else(|p| p.into_inner()) = None;
    }
}

mod parse;
mod policy;
pub use policy::{
    allowed_by_command_rules, command_rule_problem, is_read_only_inspection, restricted_operation,
};

pub fn run_shell(
    command: &str,
    workspace_root: &Path,
    working_directory: Option<&str>,
    timeout_seconds: u64,
    capture_bytes: usize,
    allow_write: bool,
    unrestricted: bool,
) -> Result<ShellResult> {
    run_shell_cancellable(ShellExecutionRequest {
        command,
        workspace_root,
        working_directory,
        timeout_seconds,
        capture_bytes,
        allow_write,
        unrestricted,
        force_sandboxed: false,
        cancel: None,
    })
}

pub struct ShellExecutionRequest<'a> {
    pub command: &'a str,
    pub workspace_root: &'a Path,
    pub working_directory: Option<&'a str>,
    /// Caller deadline in seconds, or zero for no caller deadline. Sandbox
    /// wall-time limits apply independently of this value.
    pub timeout_seconds: u64,
    pub capture_bytes: usize,
    pub allow_write: bool,
    pub unrestricted: bool,
    pub force_sandboxed: bool,
    pub cancel: Option<&'a AtomicBool>,
}

pub fn run_shell_cancellable(request: ShellExecutionRequest<'_>) -> Result<ShellResult> {
    run_shell_cancellable_with_progress(request, None)
}

pub fn run_shell_cancellable_with_progress(
    request: ShellExecutionRequest<'_>,
    progress: Option<ShellProgress>,
) -> Result<ShellResult> {
    run_shell_session(
        request,
        ShellSessionOptions {
            progress,
            ..Default::default()
        },
    )
}

#[derive(Default)]
pub struct ShellSessionOptions {
    pub progress: Option<ShellProgress>,
    pub track_cwd: bool,
    pub shell: Option<String>,
    pub load_config: bool,
    pub login: bool,
    pub direct: Option<LaunchSpec>,
    pub pty: bool,
}

pub fn run_shell_session(
    request: ShellExecutionRequest<'_>,
    options: ShellSessionOptions,
) -> Result<ShellResult> {
    let progress = options.progress.clone();
    let ShellExecutionRequest {
        command,
        workspace_root,
        working_directory,
        timeout_seconds,
        capture_bytes,
        allow_write,
        unrestricted,
        force_sandboxed,
        cancel,
    } = request;
    #[cfg(not(unix))]
    if options.pty {
        bail!("PTY execution is not supported on this platform");
    }
    let command = command.trim();
    if command.is_empty() {
        bail!("Shell command cannot be empty");
    }
    if command.len() > 1_048_576 || command.contains('\0') {
        bail!("Shell command is too long");
    }
    let root = workspace_root.canonicalize()?;
    let requested = SandboxStore::new(&root)?.load()?;
    let unrestricted =
        !force_sandboxed && (unrestricted || requested.mode == SandboxMode::Unlimited);
    if !allow_write
        && !unrestricted
        && let Some(operation) = if options.direct.is_some() {
            Some("direct process execution".to_owned())
        } else {
            restricted_operation(command)
        }
    {
        bail!(
            "Shell operation '{operation}' requires explicit permission. Use request_shell_permission with the exact command and a short reason, then retry after the user grants it."
        );
    }
    let cwd = resolve_working_directory(&root, working_directory, unrestricted)?;
    let maximum = trusted_maximum(&requested, allow_write);
    let mut effective = requested.restricted_to(&maximum);
    if allow_write {
        effective.workspace_writable = true;
    }
    // Default project writability stops at `.git` and `.yeet`: git hooks and
    // config, and the sandbox policy itself, would otherwise let a sandboxed
    // command arrange to run unsandboxed later. A command the user approved as
    // a classified operation (such as `git commit`) keeps full access.
    let protect_metadata = effective.workspace_writable
        && options.direct.is_none()
        && restricted_operation(command).is_none();
    if !unrestricted && timeout_seconds != 0 {
        effective.limits.wall_time_seconds = effective
            .limits
            .wall_time_seconds
            .min(timeout_seconds.clamp(1, 86_400));
    }
    if !unrestricted {
        if !effective.network_allow.is_empty() {
            bail!(
                "This sandbox backend cannot safely enforce the requested network allowlist yet."
            );
        }
        if !effective.secret_ids.is_empty() {
            bail!("This sandbox backend cannot inject requested secrets yet.");
        }
        if !working_directory_allowed(&effective.workspace_read, &root, &cwd) {
            bail!(
                "Shell sandbox denied execution: working directory is not granted by the project policy"
            );
        }

        #[cfg(target_os = "windows")]
        {
            // AppContainer grants the workspace as a whole, so it cannot keep
            // `.git` and `.yeet` read-only; fall back to a read-only project.
            if protect_metadata {
                effective.workspace_writable = false;
            }
            if let Some(log) = progress.as_ref().and_then(|p| p.log.as_ref()) {
                log.incomplete("Full transcripts are not supported by the Windows sandbox backend");
            }
            let marker = if options.track_cwd && options.direct.is_none() {
                Some(format!("__YEET_CWD_{}__", uuid::Uuid::new_v4().simple()))
            } else {
                None
            };
            let wrapped = if let Some(marker) = &marker {
                let shell = select(options.shell.as_deref().unwrap_or("auto"))?;
                Some(shell.wrap_cwd_trailer(command, marker))
            } else {
                None
            };
            let spec = execution_spec(wrapped.as_deref().unwrap_or(command), &options, None)?;
            return run_windows_sandboxed_shell(
                command,
                &spec,
                &cwd,
                &effective,
                capture_bytes,
                cancel,
                marker.as_deref(),
            );
        }
    }

    let scratch = tempfile::Builder::new()
        .prefix("yeet-model-shell-")
        .tempdir()?;
    // Keep cwd reporting out of stdout and the full transcript. Retain the
    // original open file rather than reopening a child-controlled path (which
    // could have been replaced with a symlink outside the sandbox).
    let mut cwd_report = if options.direct.is_none()
        && options.track_cwd
        && (unrestricted || effective.scratch_writable)
    {
        Some(tempfile::NamedTempFile::new_in(scratch.path())?)
    } else {
        None
    };
    let spec = execution_spec(command, &options, cwd_report.as_ref().map(|f| f.path()))?;
    #[cfg(unix)]
    let terminal = if options.pty {
        Some(open_terminal()?)
    } else {
        None
    };
    #[cfg(target_os = "macos")]
    let terminal_path = terminal
        .as_ref()
        .map(|(_, slave)| terminal_name(slave))
        .transpose()?;
    #[cfg(not(target_os = "macos"))]
    let terminal_path: Option<PathBuf> = None;
    let mut launch = if unrestricted {
        spec.command()
    } else {
        sandboxed_shell_command(
            &spec,
            &effective,
            &root,
            &cwd,
            scratch.path(),
            terminal_path.as_deref(),
            protect_metadata,
        )?
    };
    if !options.load_config {
        launch.env_remove("ENV").env_remove("BASH_ENV");
    }
    launch.envs(environment::non_interactive_environment(options.pty));
    // A clean shell reads no profile, so give it the login PATH that a GUI
    // launch of Yeet would otherwise lack. Sandboxes keep their own PATH.
    if unrestricted
        && !options.load_config
        && !options.login
        && let Some(path) = environment::command_path()
    {
        launch.env("PATH", path);
    }
    if let Some(file) = &cwd_report
        && select(options.shell.as_deref().unwrap_or("auto"))?.kind == selection::ShellKind::Cmd
    {
        launch.env("YEET_INTERNAL_CWD_REPORT", file.path());
    }
    let progress = progress.unwrap_or_else(|| ShellProgress::new(8 * 1024));
    #[cfg(unix)]
    let mut master = if options.pty {
        use std::os::unix::process::CommandExt;
        let (master, slave) = terminal.expect("PTY allocated before sandbox setup");
        launch
            .stdin(Stdio::from(slave.try_clone()?))
            .stdout(Stdio::from(slave.try_clone()?))
            .stderr(Stdio::from(slave));
        unsafe {
            launch.pre_exec(|| {
                if libc::setsid() == -1 || libc::ioctl(0, libc::TIOCSCTTY as _, 0) == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        Some(master)
    } else {
        None
    };
    if !options.pty {
        configure_process_group(&mut launch);
        launch
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
    }
    let child = launch.current_dir(&cwd).spawn().context(if unrestricted {
        "Unable to launch unrestricted shell command"
    } else {
        "Unable to launch sandboxed shell command"
    })?;
    // The Command still owns the PTY slave; Linux masters only report EIO
    // once every slave descriptor, including this parent's, is closed.
    drop(launch);
    let mut child = TrackedChild::new(child, "shell");
    let capture_limit = capture_bytes.clamp(1024, 4 * 1024 * 1024);
    let stdout_limit = capture_limit.min(effective.limits.max_stdout_bytes);
    let stderr_limit = capture_limit.min(effective.limits.max_stderr_bytes);
    #[cfg(unix)]
    let (stdout, stderr): (Box<dyn Read + Send>, Box<dyn Read + Send>) = if let Some(master) =
        master.take()
    {
        set_nonblocking(&master)?;
        *progress.terminal.lock().unwrap_or_else(|p| p.into_inner()) = Some(master.try_clone()?);
        (Box::new(master), Box::new(std::io::empty()))
    } else {
        let stdout = child.stdout.take().unwrap();
        let stderr = child.stderr.take().unwrap();
        set_nonblocking(&stdout)?;
        set_nonblocking(&stderr)?;
        (Box::new(stdout), Box::new(stderr))
    };
    #[cfg(not(unix))]
    let (stdout, stderr): (Box<dyn Read + Send>, Box<dyn Read + Send>) = (
        Box::new(child.stdout.take().unwrap()),
        Box::new(child.stderr.take().unwrap()),
    );
    // Keep diagnostics even when execution ends before reader threads return.
    let stdout_progress = Some(progress.clone());
    let stderr_progress = Some(progress.clone());
    let output_stream = if options.pty {
        ShellStream::Pty
    } else {
        ShellStream::Stdout
    };
    let stdout_thread = thread::spawn(move || {
        read_bounded_with_progress(stdout, stdout_limit, stdout_progress, output_stream)
    });
    let stderr_thread = thread::spawn(move || {
        read_bounded_with_progress(stderr, stderr_limit, stderr_progress, ShellStream::Stderr)
    });
    let start = Instant::now();
    let timeout_seconds = if unrestricted && timeout_seconds == 0 {
        None
    } else if unrestricted {
        Some(timeout_seconds.clamp(1, 86_400))
    } else {
        Some(effective.limits.wall_time_seconds)
    };
    let timeout = timeout_seconds.map(Duration::from_secs);
    let mut cancelled = false;
    let mut timed_out = false;
    let status = loop {
        if cancel.is_some_and(|flag| flag.load(Ordering::Acquire)) {
            cancelled = true;
            break None;
        }
        if let Some(status) = child.try_wait()? {
            break Some(status);
        }
        if timeout.is_some_and(|timeout| start.elapsed() >= timeout) {
            timed_out = true;
            break None;
        }
        thread::sleep(Duration::from_millis(20));
    };
    let mut drain_deadline = None;
    // An exited shell can leave descendants holding its output descriptors.
    // Do not let a job with no caller deadline wait forever for those pipes.
    let exited_drain_deadline = status.map(|_| Instant::now() + Duration::from_secs(1));
    let mut abandoned_pipes = false;
    if cancelled || timed_out {
        let _ = child.terminate_shell();
        let _ = child.wait();
        drain_deadline = Some(Instant::now() + Duration::from_millis(250));
    }
    // Drain after termination, but do not leak a blocked reader if an escaped
    // descendant retains a pipe. Unix readers are nonblocking and cancellable.
    while !stdout_thread.is_finished() || !stderr_thread.is_finished() {
        if drain_deadline.is_none() {
            cancelled = cancel.is_some_and(|flag| flag.load(Ordering::Acquire));
            timed_out = timeout.is_some_and(|timeout| start.elapsed() >= timeout);
            abandoned_pipes =
                exited_drain_deadline.is_some_and(|deadline| Instant::now() >= deadline);
            if cancelled || timed_out || abandoned_pipes {
                let _ = child.terminate_shell();
                let _ = child.wait();
                drain_deadline = Some(Instant::now() + Duration::from_millis(250));
            }
        }
        if drain_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            progress.stop_readers.store(true, Ordering::Release);
            if let Some(log) = &progress.log {
                log.incomplete("Output pipe did not close after process termination");
            }
            #[cfg(unix)]
            {
                let _ = stdout_thread.join();
                let _ = stderr_thread.join();
            }
            if cancelled {
                bail!("cancelled");
            }
            if abandoned_pipes {
                bail!("Shell exited but descendants retained its output pipes");
            }
            bail!(shell_timeout_message(
                timeout_seconds.unwrap_or(0),
                &progress
            ));
        }
        thread::sleep(Duration::from_millis(10));
    }
    let stdout = stdout_thread
        .join()
        .unwrap_or_else(|_| BoundedOutput::new(stdout_limit))
        .into_capture();
    let stderr = stderr_thread
        .join()
        .unwrap_or_else(|_| BoundedOutput::new(stderr_limit))
        .into_capture();
    #[cfg(unix)]
    {
        *progress.terminal.lock().unwrap_or_else(|p| p.into_inner()) = None;
    }
    if cancelled {
        bail!("cancelled");
    }
    if timed_out {
        bail!(shell_timeout_message(
            timeout_seconds.unwrap_or(0),
            &progress
        ));
    }
    if abandoned_pipes {
        bail!("Shell exited but descendants retained its output pipes");
    }
    let status = status.expect("non-terminated shell has an exit status");
    Ok(ShellResult {
        command: command.into(),
        working_directory: display_path(&cwd),
        exit_code: status
            .code()
            .unwrap_or_else(|| 128 + status_signal(&status)),
        succeeded: status.success(),
        duration_milliseconds: start.elapsed().as_millis(),
        stdout_bytes: stdout.total_bytes,
        stderr_bytes: stderr.total_bytes,
        stdout_truncated: stdout.truncated,
        stderr_truncated: stderr.truncated,
        stdout: (!stdout.text.is_empty()).then_some(stdout.text),
        stderr: (!stderr.text.is_empty()).then_some(stderr.text),
        final_working_directory: cwd_report.as_mut().and_then(|file| {
            file.seek(SeekFrom::Start(0)).ok()?;
            let mut path = String::new();
            file.take(16 * 1024).read_to_string(&mut path).ok()?;
            if cfg!(windows) {
                path = path
                    .trim_start_matches('\u{feff}')
                    .trim_end_matches(['\r', '\n'])
                    .to_owned();
            }
            (!path.is_empty() && !path.contains('\0')).then_some(path)
        }),
    })
}

fn shell_timeout_message(seconds: u64, progress: &ShellProgress) -> String {
    let snapshot = progress.snapshot();
    format!(
        "Shell command timed out after {seconds} seconds. Partial output (tails; stdout {} bytes, stderr {} bytes):\nSTDOUT:\n{}\nSTDERR:\n{}\nFor long-running work, start in the background and wait on the returned job handle.",
        snapshot.stdout_bytes,
        snapshot.stderr_bytes,
        snapshot.stdout_tail.as_deref().unwrap_or_default(),
        snapshot.stderr_tail.as_deref().unwrap_or_default(),
    )
}

fn execution_spec(
    command: &str,
    options: &ShellSessionOptions,
    cwd_report: Option<&Path>,
) -> Result<LaunchSpec> {
    if let Some(spec) = &options.direct {
        #[cfg(windows)]
        spec.ensure_command_line_fits("Direct execution")?;
        return Ok(spec.clone());
    }
    let shell = select(options.shell.as_deref().unwrap_or("auto"))?;
    if options.login
        && matches!(
            shell.kind,
            selection::ShellKind::Powershell | selection::ShellKind::Cmd
        )
    {
        bail!("Login-shell behavior is not supported by the selected shell");
    }
    if options.login && !options.load_config && shell.kind == selection::ShellKind::Sh {
        bail!("A login sh may load user profiles; set loadConfig=true explicitly");
    }
    let wrapped = cwd_report.and_then(|path| shell.wrap_cwd(command, path));
    let spec = shell.launch(
        wrapped.as_deref().unwrap_or(command),
        options.load_config,
        options.login,
    );
    #[cfg(windows)]
    spec.ensure_command_line_fits("Shell command")?;
    Ok(spec)
}

#[allow(clippy::needless_return)]
fn sandboxed_shell_command(
    spec: &LaunchSpec,
    policy: &SandboxPolicy,
    root: &Path,
    cwd: &Path,
    scratch: &Path,
    terminal_path: Option<&Path>,
    protect_metadata: bool,
) -> Result<Command> {
    #[cfg(not(target_os = "macos"))]
    let _ = terminal_path;
    #[cfg(target_os = "macos")]
    {
        if !Path::new("/usr/bin/sandbox-exec").exists() {
            bail!("macOS sandbox-exec is unavailable; refusing unsandboxed model shell execution.");
        }
        let profile = sandbox_profile(policy, root, scratch, terminal_path, protect_metadata)?;
        let mut value = Command::new("/usr/bin/sandbox-exec");
        value
            .arg("-p")
            .arg(profile)
            .arg(&spec.executable)
            .args(&spec.args);
        value
            .env_clear()
            .envs(sandbox_environment(policy, scratch, cwd));
        return Ok(value);
    }

    #[cfg(target_os = "linux")]
    {
        let command = serde_json::to_string(spec)?;
        let plan = linux_sandbox_plan(policy, root, scratch, protect_metadata)?;
        let plan_path = scratch.join("sandbox-plan.json");
        std::fs::write(&plan_path, serde_json::to_vec(&plan)?)?;
        let executable =
            std::env::current_exe().context("resolve Yeet executable for Linux sandbox")?;
        let mut value = Command::new(executable);

        #[cfg(test)]
        value
            .arg("shell::tests::linux_sandbox_helper_entry")
            .arg("--exact")
            .arg("--nocapture")
            .env_clear()
            .envs(sandbox_environment(policy, scratch, cwd))
            .env("YEET_TEST_LINUX_SANDBOX_PLAN", &plan_path)
            .env("YEET_TEST_LINUX_SANDBOX_COMMAND", &command);
        // libtest prints its "running 1 test" banner on stdout before the
        // helper runs, so park the real stdout on fd 3 until the helper restores it.
        #[cfg(test)]
        unsafe {
            use std::os::unix::process::CommandExt;
            value.pre_exec(|| {
                let null = libc::open(c"/dev/null".as_ptr(), libc::O_WRONLY);
                if null < 0 || libc::dup2(1, 3) < 0 || libc::dup2(null, 1) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                libc::close(null);
                Ok(())
            });
        }

        #[cfg(not(test))]
        value
            .arg("__linux-sandbox-shell")
            .arg(&plan_path)
            .arg(command)
            .env_clear()
            .envs(sandbox_environment(policy, scratch, cwd));
        return Ok(value);
    }

    #[cfg(target_os = "windows")]
    {
        let _ = (spec, policy, root, cwd, scratch, protect_metadata);
        bail!("internal error: Windows sandboxed shell must use the AppContainer path")
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    bail!("Shell sandboxing is not implemented on this platform")
}

#[cfg(target_os = "linux")]
#[derive(Debug, Serialize, Deserialize)]
struct LinuxSandboxGrant {
    path: PathBuf,
    writable: bool,
}

#[cfg(target_os = "linux")]
#[derive(Debug, Serialize, Deserialize)]
struct LinuxSandboxPlan {
    grants: Vec<LinuxSandboxGrant>,
    block_network: bool,
}

#[cfg(target_os = "linux")]
fn linux_sandbox_plan(
    policy: &SandboxPolicy,
    root: &Path,
    scratch: &Path,
    protect_metadata: bool,
) -> Result<LinuxSandboxPlan> {
    let mut grants = Vec::new();
    let mut seen = HashSet::new();
    let mut push = |path: PathBuf, writable: bool| {
        let path = path.canonicalize().unwrap_or(path);
        if path.exists() && seen.insert(path.clone()) {
            grants.push(LinuxSandboxGrant { path, writable });
        }
    };

    for path in trusted_tool_roots() {
        push(path, false);
    }
    for path in [
        PathBuf::from("/lib"),
        PathBuf::from("/lib64"),
        PathBuf::from("/etc/ld.so.cache"),
        PathBuf::from("/etc/ssl/certs"),
        PathBuf::from("/dev/null"),
        PathBuf::from("/dev/urandom"),
    ] {
        push(path, false);
    }
    push(scratch.to_path_buf(), policy.scratch_writable);

    // Landlock grants whole subtrees and cannot carve out `.git` or `.yeet`,
    // so a protected workspace is granted entry by entry: everything but
    // those directories is writable, and the root itself stays read-only
    // (new top-level files cannot be created).
    let mut push_workspace = |path: PathBuf| {
        if !(protect_metadata && policy.workspace_writable) {
            push(path, policy.workspace_writable);
            return;
        }
        if is_protected_metadata(&path) {
            push(path, false);
            return;
        }
        let entries = std::fs::read_dir(&path).into_iter().flatten().flatten();
        // Grants follow symlinks, so an entry pointing at `.git` or out of
        // the workspace is left read-only.
        let writable: Vec<PathBuf> = entries
            .filter_map(|entry| entry.path().canonicalize().ok())
            .filter(|entry| {
                entry.starts_with(&path)
                    && !entry.strip_prefix(&path).is_ok_and(|relative| {
                        relative
                            .iter()
                            .any(|part| part == ".git" || part == ".yeet")
                    })
            })
            .collect();
        push(path, false);
        for entry in writable {
            push(entry, true);
        }
    };
    match &policy.workspace_read {
        WorkspaceRead::None => {}
        WorkspaceRead::All => push_workspace(root.to_path_buf()),
        WorkspaceRead::Paths(paths) => {
            for relative in paths {
                let candidate = root.join(relative);
                let canonical = candidate.canonicalize().unwrap_or(candidate);
                if !canonical.starts_with(root) {
                    bail!("workspace read grant escaped workspace root: {relative}");
                }
                push_workspace(canonical);
            }
        }
    }

    Ok(LinuxSandboxPlan {
        grants,
        block_network: true,
    })
}

#[cfg(all(
    target_os = "linux",
    not(any(target_arch = "x86_64", target_arch = "aarch64"))
))]
pub fn run_linux_sandbox_shell_helper(_plan_path: &Path, _command: &str) -> Result<i32> {
    bail!(
        "Linux sandbox unavailable on this architecture; sandboxed shell execution fails closed. To explicitly allow unrestricted shell execution, use `yeet sandbox mode unlimited`."
    )
}

#[cfg(all(
    target_os = "linux",
    any(target_arch = "x86_64", target_arch = "aarch64")
))]
pub fn run_linux_sandbox_shell_helper(plan_path: &Path, command: &str) -> Result<i32> {
    use nono::{AccessMode, CapabilitySet, Sandbox};

    let plan: LinuxSandboxPlan = serde_json::from_slice(&std::fs::read(plan_path)?)?;
    let mut caps = CapabilitySet::new();
    for grant in plan.grants {
        let mode = if grant.writable {
            AccessMode::ReadWrite
        } else {
            AccessMode::Read
        };
        caps = if grant.path.is_dir() {
            caps.allow_path(&grant.path, mode)?
        } else if grant.path.is_file() {
            caps.allow_file(&grant.path, mode)?
        } else {
            continue;
        };
    }
    if plan.block_network {
        caps = caps.block_network();
    }
    Sandbox::apply_auto(&caps).map_err(|error| {
        anyhow::anyhow!(
            "Linux sandbox unavailable: {error}. Sandboxed shell execution fails closed. If this container is intentionally trusted and unrestricted shell execution is acceptable, opt in explicitly with `yeet sandbox mode unlimited`."
        )
    })?;

    let spec: LaunchSpec = serde_json::from_str(command)?;
    let status = spec
        .command()
        .status()
        .context("launch Linux sandbox shell")?;
    Ok(status
        .code()
        .unwrap_or_else(|| 128 + status_signal(&status)))
}

#[cfg(any(target_os = "windows", test))]
fn split_cwd_trailer<'a>(output: &'a str, marker: &str) -> (&'a str, Option<String>) {
    // A missing or malformed trailer never changes the session cwd or output.
    let separator = format!("\n{marker}\n");
    let normalized = output.replace("\r\n", "\n");
    let Some(index) = normalized.rfind(&separator) else {
        return (output, None);
    };
    let path = &normalized[index + separator.len()..];
    let path = path.strip_suffix('\n').unwrap_or(path);
    if path.is_empty() || path.contains(['\r', '\n', '\0']) {
        return (output, None);
    }
    // Find the corresponding separator in the original without altering user output.
    let windows_separator = format!("\r\n{marker}\r\n");
    let Some(original_index) = output
        .rfind(&windows_separator)
        .or_else(|| output.rfind(&separator))
    else {
        return (output, None);
    };
    (&output[..original_index], Some(path.to_owned()))
}

#[cfg(target_os = "windows")]
fn run_windows_sandboxed_shell(
    command: &str,
    spec: &LaunchSpec,
    cwd: &Path,
    policy: &SandboxPolicy,
    capture_bytes: usize,
    cancel: Option<&AtomicBool>,
    cwd_marker: Option<&str>,
) -> Result<ShellResult> {
    use io_harness::{
        ExecMode,
        sandbox::{RunSpec, Sandbox, SandboxConfig, SandboxLimits, select},
    };

    let executable =
        std::env::current_exe().context("resolve Yeet executable for Windows sandbox")?;
    let environment = serde_json::to_string(&policy.environment)?;
    if environment.encode_utf16().count() > 6_000 {
        bail!("Sandbox environment is too large for the Windows process command line");
    }
    // The sandbox re-executes this binary to enter its confined environment.
    // In tests the binary is the libtest harness, so enter through a test that
    // forwards to the same sandbox helper, mirroring the Linux helper entry.
    #[cfg(test)]
    let argv = vec![
        executable.to_string_lossy().into_owned(),
        "shell::tests::windows_sandbox_helper_entry".to_owned(),
        "--exact".to_owned(),
        "--nocapture".to_owned(),
        serde_json::to_string(spec)?,
        environment,
    ];
    #[cfg(not(test))]
    let argv = vec![
        executable.to_string_lossy().into_owned(),
        "__windows-sandbox-shell".to_owned(),
        serde_json::to_string(spec)?,
        environment,
    ];
    let command_line_units: usize = argv.iter().map(|arg| arg.encode_utf16().count() + 3).sum();
    if command_line_units > 30_000 {
        bail!(
            "Sandboxed shell command is too long for a Windows process command line ({command_line_units} UTF-16 units, limit 30,000). Write the script to a file in the workspace and run it with a short command instead."
        );
    }
    let mode = if policy.workspace_writable {
        ExecMode::WorkspaceWrite
    } else {
        ExecMode::ReadOnly
    };
    let limits = SandboxLimits {
        max_cpu_secs: None,
        max_wall_secs: Some(policy.limits.wall_time_seconds),
        max_memory_bytes: Some(policy.limits.max_memory_bytes),
        max_processes: Some(policy.limits.max_processes as u64),
        max_open_files: None,
    };
    let mut config = SandboxConfig::new()
        .with_access_confinement()
        .with_mode(mode);
    config.limits = limits.clone();
    let sandbox = select(&config);
    let spec = RunSpec::new(&argv, cwd, &limits)
        .with_mode(mode)
        .with_network(false);
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .build()
        .context("initialize Windows sandbox runtime")?;
    let started = Instant::now();
    let outcome = runtime.block_on(async {
        let future = sandbox.run(spec);
        tokio::pin!(future);
        loop {
            tokio::select! {
                result = &mut future => break result.map_err(anyhow::Error::from),
                _ = tokio::time::sleep(Duration::from_millis(20)) => {
                    if cancel.is_some_and(|flag| flag.load(Ordering::Acquire)) {
                        break Err(anyhow::anyhow!("cancelled"));
                    }
                }
            }
        }
    })?;

    let succeeded = outcome.success();
    let exit_code = outcome.exit_code.unwrap_or(1);
    let capture_limit = capture_bytes.clamp(1024, 4 * 1024 * 1024);
    let stdout_limit = capture_limit.min(policy.limits.max_stdout_bytes);
    let stderr_limit = capture_limit.min(policy.limits.max_stderr_bytes);
    // libtest writes its banner before the helper enters the sandboxed shell.
    // It is not part of the command's output.
    #[cfg(test)]
    let output = outcome
        .stdout
        .strip_prefix("\nrunning 1 test\n")
        .unwrap_or(&outcome.stdout);
    #[cfg(not(test))]
    let output = outcome.stdout.as_str();
    let (output, final_working_directory) = match cwd_marker {
        Some(marker) => split_cwd_trailer(output, marker),
        None => (output, None),
    };
    let mut stdout = BoundedOutput::new(stdout_limit);
    stdout.push(output.as_bytes());
    let stdout = stdout.into_capture();
    let mut stderr = BoundedOutput::new(stderr_limit);
    stderr.push(outcome.stderr.as_bytes());
    let stderr = stderr.into_capture();

    Ok(ShellResult {
        command: command.to_owned(),
        working_directory: display_path(cwd),
        exit_code,
        succeeded,
        duration_milliseconds: started.elapsed().as_millis(),
        stdout_bytes: stdout.total_bytes,
        stderr_bytes: stderr.total_bytes,
        stdout_truncated: stdout.truncated,
        stderr_truncated: stderr.truncated,
        stdout: (!stdout.text.is_empty()).then_some(stdout.text),
        stderr: (!stderr.text.is_empty()).then_some(stderr.text),
        final_working_directory,
    })
}

#[cfg(target_os = "windows")]
pub fn run_windows_sandbox_shell_helper(command: &str, environment_json: &str) -> Result<i32> {
    let requested: BTreeMap<String, String> = serde_json::from_str(environment_json)?;
    let original_home = std::env::var_os("USERPROFILE")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .or_else(dirs::home_dir);
    let mut inherited = [
        "PATH",
        "PATHEXT",
        "SystemRoot",
        "WINDIR",
        "ComSpec",
        "TEMP",
        "TMP",
        "PROCESSOR_ARCHITECTURE",
        "NUMBER_OF_PROCESSORS",
        "CARGO_HOME",
        "RUSTUP_HOME",
        "PNPM_HOME",
        "BUN_INSTALL",
    ]
    .into_iter()
    .filter_map(|key| std::env::var(key).ok().map(|value| (key.to_owned(), value)))
    .collect::<BTreeMap<_, _>>();
    if let Some(home) = original_home {
        inherited
            .entry("CARGO_HOME".to_owned())
            .or_insert_with(|| home.join(".cargo").display().to_string());
        inherited
            .entry("RUSTUP_HOME".to_owned())
            .or_insert_with(|| home.join(".rustup").display().to_string());
    }
    let temporary = inherited
        .get("TEMP")
        .or_else(|| inherited.get("TMP"))
        .cloned()
        .unwrap_or_else(|| ".".to_owned());
    let spec: LaunchSpec = serde_json::from_str(command)?;
    let mut child = spec.command();
    child
        .env_clear()
        .envs(inherited)
        .envs(requested)
        .env("HOME", &temporary)
        .env("USERPROFILE", &temporary)
        .env("YEET_SANDBOX", "1");
    let status = child
        .status()
        .context("launch Windows AppContainer shell")?;
    Ok(status.code().unwrap_or(1))
}

fn trusted_maximum(requested: &SandboxPolicy, allow_write: bool) -> SandboxPolicy {
    let safe_environment = requested
        .environment
        .iter()
        .filter(|(key, _)| safe_environment_key(key))
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    SandboxPolicy {
        mode: SandboxMode::Sandboxed,
        auto_approve: false,
        workspace_read: WorkspaceRead::All,
        workspace_writable: allow_write,
        scratch_writable: true,
        network_allow: Default::default(),
        environment: safe_environment,
        secret_ids: Default::default(),
        allowed_commands: Default::default(),
        limits: crate::harness::sandbox::SandboxLimits {
            wall_time_seconds: 86_400,
            max_stdout_bytes: 4 * 1024 * 1024,
            max_stderr_bytes: 4 * 1024 * 1024,
            max_memory_bytes: 4 * 1024 * 1024 * 1024,
            max_processes: 128,
        },
    }
}

fn safe_environment_key(key: &str) -> bool {
    let upper = key.to_ascii_uppercase();
    !matches!(
        upper.as_str(),
        "HOME" | "PATH" | "SHELL" | "TMPDIR" | "TMP" | "TEMP"
    ) && !upper.starts_with("DYLD_")
        && !upper.starts_with("LD_")
        && !upper.starts_with("__XPC_")
}

fn resolve_working_directory(
    root: &Path,
    requested: Option<&str>,
    allow_outside: bool,
) -> Result<PathBuf> {
    let value = requested.unwrap_or(".").trim();
    if value.is_empty() || value == "." {
        return Ok(root.to_path_buf());
    }
    let path = Path::new(value);
    if path.is_absolute() {
        let candidate = path
            .canonicalize()
            .context("Invalid shell working directory")?;
        if !candidate.is_dir() {
            bail!("Invalid shell working directory: {value}");
        }
        if !allow_outside && candidate != root && !candidate.starts_with(root) {
            bail!("Shell working directory is outside the current workspace: {value}");
        }
        return Ok(candidate);
    }
    if allow_outside {
        let candidate = root
            .join(path)
            .canonicalize()
            .context("Invalid shell working directory")?;
        if !candidate.is_dir() {
            bail!("Invalid shell working directory: {value}");
        }
        return Ok(candidate);
    }
    let relative = validate_relative_path(value)?;
    let candidate = root
        .join(relative)
        .canonicalize()
        .context("Invalid shell working directory")?;
    if !candidate.is_dir() || !(candidate == root || candidate.starts_with(root)) {
        bail!("Invalid shell working directory: {value}");
    }
    Ok(candidate)
}

fn working_directory_allowed(scope: &WorkspaceRead, root: &Path, cwd: &Path) -> bool {
    if cwd == root {
        // Choosing the workspace root as cwd does not itself grant access to
        // its contents; the OS sandbox still enforces WorkspaceRead below.
        // Rejecting `.` here made otherwise-valid commands fail before launch.
        return true;
    }
    let Ok(relative) = cwd.strip_prefix(root) else {
        return false;
    };
    let relative = relative.to_string_lossy().replace('\\', "/");
    scope.allows(&relative)
}

#[cfg(target_os = "macos")]
fn sandbox_profile(
    policy: &SandboxPolicy,
    root: &Path,
    scratch: &Path,
    terminal_path: Option<&Path>,
    protect_metadata: bool,
) -> Result<String> {
    let mut rules = vec![
        "(version 1)".into(),
        "(deny default)".into(),
        "(import \"system.sb\")".into(),
        "(allow process-exec)".into(),
        "(allow process-fork)".into(),
        "(allow signal (target self))".into(),
        "(allow file-read-metadata file-test-existence)".into(),
    ];
    // Grant terminal ioctls only on this job's already-open slave, not on
    // arbitrary devices. Applications need these for termios and window size.
    if let Some(path) = terminal_path {
        rules.push(format!(
            "(allow file-ioctl (literal \"{}\"))",
            escape_path(path)
        ));
    }
    for tool_root in trusted_tool_roots() {
        rules.push(format!(
            "(allow file-read* file-test-existence file-map-executable (subpath \"{}\"))",
            escape_path(&tool_root)
        ));
    }
    let scratch = scratch
        .canonicalize()
        .unwrap_or_else(|_| scratch.to_path_buf());
    rules.push(format!(
        "(allow file-read-metadata file-test-existence (path-ancestors \"{}\"))",
        escape_path(&scratch)
    ));
    rules.push(format!(
        "(allow file-read* {} file-test-existence (subpath \"{}\"))",
        if policy.scratch_writable {
            "file-write*"
        } else {
            ""
        },
        escape_path(&scratch)
    ));
    match &policy.workspace_read {
        WorkspaceRead::None => {}
        WorkspaceRead::All => add_workspace_rule(
            &mut rules,
            root,
            policy.workspace_writable,
            protect_metadata,
        ),
        WorkspaceRead::Paths(paths) => {
            for path in paths {
                let absolute = root
                    .join(path)
                    .canonicalize()
                    .unwrap_or_else(|_| root.join(path));
                if !absolute.starts_with(root) {
                    bail!("workspace read grant escaped workspace root: {path}");
                }
                add_workspace_rule(
                    &mut rules,
                    &absolute,
                    policy.workspace_writable,
                    protect_metadata,
                );
            }
        }
    }
    Ok(rules.join("\n"))
}

#[cfg(target_os = "macos")]
fn add_workspace_rule(
    rules: &mut Vec<String>,
    path: &Path,
    writable: bool,
    protect_metadata: bool,
) {
    let escaped = escape_path(path);
    rules.push(format!(
        "(allow file-read-metadata file-test-existence (path-ancestors \"{escaped}\"))"
    ));
    rules.push(format!(
        "(allow file-read* file-test-existence file-map-executable (subpath \"{escaped}\"))"
    ));
    if writable && protect_metadata {
        // Any `.git` or `.yeet` component, including nested repositories.
        rules.push(format!(
            "(allow file-write* (require-all (subpath \"{escaped}\") (require-not (regex #\"/\\.(git|yeet)(/|$)\"))))"
        ));
    } else if writable {
        rules.push(format!("(allow file-write* (subpath \"{escaped}\"))"));
    }
}

#[cfg(target_os = "linux")]
fn is_protected_metadata(path: &Path) -> bool {
    path.file_name()
        .is_some_and(|name| name == ".git" || name == ".yeet")
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn sandbox_environment(
    policy: &SandboxPolicy,
    scratch: &Path,
    cwd: &Path,
) -> BTreeMap<String, String> {
    let mut env = BTreeMap::new();
    let mut path_entries = Vec::new();
    for root in trusted_tool_roots() {
        if root.ends_with("bin") || root.ends_with("sbin") {
            path_entries.push(root.display().to_string());
        } else if root == Path::new("/opt/homebrew") || root == Path::new("/usr/local") {
            path_entries.push(root.join("bin").display().to_string());
            path_entries.push(root.join("sbin").display().to_string());
        }
    }
    env.insert("HOME".into(), scratch.display().to_string());
    env.insert("TMPDIR".into(), format!("{}/", scratch.display()));
    env.insert("PATH".into(), path_entries.join(":"));
    env.insert("LANG".into(), "en_US.UTF-8".into());
    env.insert("TERM".into(), "dumb".into());
    env.insert("YEET_SANDBOX".into(), "1".into());
    env.insert("PWD".into(), cwd.display().to_string());
    if let Some(home) = dirs::home_dir() {
        let cargo_home = home.join(".cargo");
        let rustup_home = home.join(".rustup");
        if cargo_home.is_dir() {
            env.insert("CARGO_HOME".into(), cargo_home.display().to_string());
        }
        if rustup_home.is_dir() {
            env.insert("RUSTUP_HOME".into(), rustup_home.display().to_string());
        }
    }
    for (key, value) in &policy.environment {
        if safe_environment_key(key) {
            env.insert(key.clone(), value.clone());
        }
    }
    env
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn trusted_tool_roots() -> Vec<PathBuf> {
    let mut candidates: Vec<PathBuf> = [
        "/bin",
        "/sbin",
        "/usr/bin",
        "/usr/sbin",
        "/usr/libexec",
        "/usr/local",
        "/opt/homebrew",
        "/Applications/Xcode.app",
        "/Library/Developer",
    ]
    .into_iter()
    .map(PathBuf::from)
    .collect();
    if let Some(home) = dirs::home_dir() {
        for path in [
            ".cargo/bin",
            ".cargo/registry",
            ".cargo/git",
            ".rustup",
            ".rustup/toolchains",
            ".local/bin",
            ".bun/bin",
            "Library/pnpm",
        ] {
            candidates.push(home.join(path));
        }
    }
    if let Some(developer) = std::env::var_os("DEVELOPER_DIR") {
        candidates.push(PathBuf::from(developer));
    }
    candidates
        .into_iter()
        .filter(|path| path.exists())
        .collect()
}

#[cfg(target_os = "macos")]
fn escape_path(path: &Path) -> String {
    path.display()
        .to_string()
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
}

#[derive(Debug)]
struct BoundedOutput {
    head: Vec<u8>,
    tail: TailBuffer,
    total_bytes: usize,
    limit: usize,
}

impl BoundedOutput {
    fn new(limit: usize) -> Self {
        let head_limit = limit / 2;
        Self {
            head: Vec::with_capacity(head_limit),
            tail: TailBuffer::new(limit - head_limit),
            total_bytes: 0,
            limit,
        }
    }

    fn push(&mut self, mut bytes: &[u8]) {
        self.total_bytes = self.total_bytes.saturating_add(bytes.len());
        let head_limit = self.limit / 2;
        if self.head.len() < head_limit {
            let take = bytes.len().min(head_limit - self.head.len());
            self.head.extend_from_slice(&bytes[..take]);
            bytes = &bytes[take..];
        }
        self.tail.push(bytes);
    }

    fn into_capture(self) -> CapturedOutput {
        let truncated = self.total_bytes > self.limit;
        let total_bytes = self.total_bytes;
        let tail = self.tail.into_ordered();
        let text = match utf16_bom(&self.head) {
            Some(endian) => {
                // Windows console tools (wmic, reg query, some installers)
                // emit UTF-16 with a BOM into pipes; decoding that as UTF-8
                // would mangle every character.
                let head = utf16_decode(self.head.get(2..).unwrap_or_default(), endian);
                let tail_text = utf16_decode(
                    if (total_bytes - tail.len()) % 2 == 1 {
                        tail.get(1..).unwrap_or_default()
                    } else {
                        &tail
                    },
                    endian,
                );
                if truncated {
                    format!(
                        "{}\n... [{} bytes omitted] ...\n{}",
                        head,
                        total_bytes.saturating_sub(self.head.len() + tail.len()),
                        tail_text
                    )
                } else {
                    format!("{head}{tail_text}")
                }
            }
            None if truncated => {
                let head = utf8_prefix_without_partial_suffix(&self.head);
                let tail = utf8_suffix_without_partial_prefix(&tail);
                let omitted = total_bytes.saturating_sub(head.len() + tail.len());
                format!(
                    "{}\n... [{omitted} bytes omitted] ...\n{}",
                    String::from_utf8_lossy(head),
                    String::from_utf8_lossy(tail)
                )
            }
            None => {
                let mut bytes = self.head;
                bytes.extend_from_slice(&tail);
                String::from_utf8_lossy(&bytes).into_owned()
            }
        };
        CapturedOutput {
            total_bytes,
            truncated,
            text,
        }
    }
}

#[derive(Clone, Copy)]
enum Utf16Endian {
    Le,
    Be,
}

fn utf16_bom(bytes: &[u8]) -> Option<Utf16Endian> {
    if bytes.starts_with(&[0xff, 0xfe]) {
        Some(Utf16Endian::Le)
    } else if bytes.starts_with(&[0xfe, 0xff]) {
        Some(Utf16Endian::Be)
    } else {
        None
    }
}

fn utf16_decode(bytes: &[u8], endian: Utf16Endian) -> String {
    let (units, _) = bytes.as_chunks::<2>();
    let units = units
        .iter()
        .map(|pair| match endian {
            Utf16Endian::Le => u16::from_le_bytes(*pair),
            Utf16Endian::Be => u16::from_be_bytes(*pair),
        })
        .collect::<Vec<_>>();
    String::from_utf16_lossy(&units)
}

#[derive(Debug)]
struct CapturedOutput {
    total_bytes: usize,
    truncated: bool,
    text: String,
}

#[derive(Debug)]
struct TailBuffer {
    bytes: Vec<u8>,
    capacity: usize,
    start: usize,
}

impl TailBuffer {
    fn new(capacity: usize) -> Self {
        Self {
            bytes: Vec::with_capacity(capacity),
            capacity,
            start: 0,
        }
    }

    fn push(&mut self, mut bytes: &[u8]) {
        if self.capacity == 0 || bytes.is_empty() {
            return;
        }
        if self.bytes.len() < self.capacity {
            let take = bytes.len().min(self.capacity - self.bytes.len());
            self.bytes.extend_from_slice(&bytes[..take]);
            bytes = &bytes[take..];
            if bytes.is_empty() {
                return;
            }
        }
        if bytes.len() >= self.capacity {
            self.bytes.clear();
            self.bytes
                .extend_from_slice(&bytes[bytes.len() - self.capacity..]);
            self.start = 0;
            return;
        }
        let first = bytes.len().min(self.capacity - self.start);
        self.bytes[self.start..self.start + first].copy_from_slice(&bytes[..first]);
        if first < bytes.len() {
            self.bytes[..bytes.len() - first].copy_from_slice(&bytes[first..]);
        }
        self.start = (self.start + bytes.len()) % self.capacity;
    }

    fn ordered(&self) -> Vec<u8> {
        let mut bytes = self.bytes.clone();
        if bytes.len() == self.capacity && self.start != 0 {
            bytes.rotate_left(self.start);
        }
        bytes
    }

    fn into_ordered(mut self) -> Vec<u8> {
        if self.bytes.len() == self.capacity && self.start != 0 {
            self.bytes.rotate_left(self.start);
        }
        self.bytes
    }
}

#[cfg(target_os = "macos")]
fn terminal_name(file: &std::fs::File) -> Result<PathBuf> {
    use std::os::fd::AsRawFd;
    use std::os::unix::ffi::OsStrExt;
    let mut buffer = [0u8; 1024];
    let error =
        unsafe { libc::ttyname_r(file.as_raw_fd(), buffer.as_mut_ptr().cast(), buffer.len()) };
    if error != 0 {
        return Err(std::io::Error::from_raw_os_error(error).into());
    }
    let end = buffer
        .iter()
        .position(|byte| *byte == 0)
        .ok_or_else(|| anyhow::anyhow!("PTY name is not terminated"))?;
    Ok(PathBuf::from(std::ffi::OsStr::from_bytes(&buffer[..end])))
}

#[cfg(unix)]
fn open_terminal() -> Result<(std::fs::File, std::fs::File)> {
    use std::os::fd::{AsRawFd, FromRawFd};
    let (mut master, mut slave) = (-1, -1);
    let mut size = libc::winsize {
        ws_row: 24,
        ws_col: 80,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    if unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut size,
        )
    } == -1
    {
        return Err(std::io::Error::last_os_error().into());
    }
    let master = unsafe { std::fs::File::from_raw_fd(master) };
    let slave = unsafe { std::fs::File::from_raw_fd(slave) };
    for file in [&master, &slave] {
        if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) } == -1 {
            return Err(std::io::Error::last_os_error().into());
        }
    }
    Ok((master, slave))
}

#[cfg(unix)]
fn set_nonblocking(file: &impl std::os::fd::AsRawFd) -> std::io::Result<()> {
    let fd = file.as_raw_fd();
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

fn read_bounded_with_progress(
    mut reader: impl Read,
    limit: usize,
    progress: Option<ShellProgress>,
    stream: ShellStream,
) -> BoundedOutput {
    let mut output = BoundedOutput::new(limit);
    let mut buffer = [0_u8; 16 * 1024];
    loop {
        if progress
            .as_ref()
            .is_some_and(|p| p.stop_readers.load(Ordering::Acquire))
        {
            break;
        }
        match reader.read(&mut buffer) {
            Ok(0) => break,
            Ok(read) => {
                let bytes = &buffer[..read];
                if let Some(progress) = progress.as_ref() {
                    progress.push(stream, bytes);
                }
                output.push(bytes);
            }
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(10));
            }
            #[cfg(target_os = "linux")]
            Err(error)
                if matches!(stream, ShellStream::Pty)
                    && error.raw_os_error() == Some(libc::EIO) =>
            {
                break;
            }
            Err(error) => {
                if let Some(log) = progress.as_ref().and_then(|p| p.log.as_ref()) {
                    log.incomplete(error);
                }
                break;
            }
        }
    }
    output
}

fn utf8_prefix_without_partial_suffix(bytes: &[u8]) -> &[u8] {
    match std::str::from_utf8(bytes) {
        Ok(_) => bytes,
        Err(error) if error.error_len().is_none() => &bytes[..error.valid_up_to()],
        // Invalid bytes inside the output are data, not a split UTF-8 boundary.
        Err(_) => bytes,
    }
}

fn utf8_suffix_without_partial_prefix(bytes: &[u8]) -> &[u8] {
    // Only discard leading continuation bytes from a split codepoint. Decode
    // invalid interior bytes lossily rather than throwing away the entire tail.
    let skip = bytes
        .iter()
        .take(3)
        .take_while(|byte| (**byte & 0xc0) == 0x80)
        .count();
    &bytes[skip..]
}

#[cfg(unix)]
fn status_signal(status: &std::process::ExitStatus) -> i32 {
    use std::os::unix::process::ExitStatusExt;
    status.signal().unwrap_or(0)
}
#[cfg(not(unix))]
fn status_signal(_: &std::process::ExitStatus) -> i32 {
    0
}

pub(crate) fn split_shell_segments(command: &str) -> Vec<String> {
    let mut segments = Vec::new();
    let mut current = String::new();
    let mut quote = None;
    let mut escaped = false;
    for ch in command.chars() {
        if escaped {
            current.push(ch);
            escaped = false;
            continue;
        }
        if ch == '\\' {
            escaped = true;
            current.push(ch);
            continue;
        }
        if let Some(active) = quote {
            current.push(ch);
            if ch == active {
                quote = None;
            }
            continue;
        }
        if ch == '\'' || ch == '"' {
            quote = Some(ch);
            current.push(ch);
            continue;
        }
        if matches!(ch, ';' | '|' | '&' | '\n' | '\r') {
            if !current.trim().is_empty() {
                segments.push(current.trim().to_owned());
            }
            current.clear();
        } else {
            current.push(ch);
        }
    }
    if !current.trim().is_empty() {
        segments.push(current.trim().to_owned());
    }
    segments
}

pub fn command_words(segment: &str) -> Vec<String> {
    let mut words = Vec::new();
    let mut current = String::new();
    let mut quote = None;
    let mut escaped = false;
    for ch in segment.chars() {
        if escaped {
            current.push(ch);
            escaped = false;
            continue;
        }
        if ch == '\\' {
            escaped = true;
            continue;
        }
        if let Some(active) = quote {
            if ch == active {
                quote = None;
            } else {
                current.push(ch);
            }
            continue;
        }
        if ch == '\'' || ch == '"' {
            quote = Some(ch);
            continue;
        }
        if ch.is_whitespace() {
            if !current.is_empty() {
                words.push(std::mem::take(&mut current));
            }
        } else {
            current.push(ch);
        }
    }
    if !current.is_empty() {
        words.push(current);
    }
    words
}

fn is_assignment(word: &str) -> bool {
    let Some((name, _)) = word.split_once('=') else {
        return false;
    };
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    (first == '_' || first.is_ascii_alphabetic())
        && chars.all(|ch| ch == '_' || ch.is_ascii_alphanumeric())
}
```

#### `src/shell/environment.rs`
```rust
//! Process environment for model-run commands: no pagers, prompts or
//! animations, and the user's login `PATH` when Yeet itself was started
//! without one (for example from Finder or the Dock).

/// Variables that keep tools from paging, prompting, or drawing progress
/// animations when nobody is at the terminal. PTY jobs are interactive, so
/// they keep their terminal type and may still prompt.
pub(crate) fn non_interactive_environment(pty: bool) -> Vec<(&'static str, &'static str)> {
    let mut variables = vec![
        ("PAGER", "cat"),
        ("GIT_PAGER", "cat"),
        ("GH_PAGER", "cat"),
        ("MANPAGER", "cat"),
        ("NO_COLOR", "1"),
        ("PIP_PROGRESS_BAR", "off"),
        ("TQDM_DISABLE", "1"),
        ("YEET_AGENT", "1"),
    ];
    if !pty {
        variables.extend([
            ("TERM", "dumb"),
            ("GIT_TERMINAL_PROMPT", "0"),
            // Keeps the prepared message instead of waiting on an editor.
            ("GIT_EDITOR", "true"),
        ]);
    }
    variables
}

/// The `PATH` for an unsandboxed command: the user's login-shell entries
/// first, then any entries of Yeet's own `PATH` they lack. `None` keeps the
/// inherited `PATH` unchanged.
pub(crate) fn command_path() -> Option<String> {
    let login = login_shell_path()?;
    let current = std::env::var("PATH").unwrap_or_default();
    Some(merge_paths(login, &current))
}

fn merge_paths(login: &str, current: &str) -> String {
    let mut entries: Vec<&str> = Vec::new();
    for entry in login.split(':').chain(current.split(':')) {
        if !entry.is_empty() && !entries.contains(&entry) {
            entries.push(entry);
        }
    }
    entries.join(":")
}

/// The login shell's `PATH`, captured once per process. Set
/// `YEET_SHELL_LOGIN_PATH=0` to skip the capture.
fn login_shell_path() -> Option<&'static str> {
    static PATH: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    PATH.get_or_init(capture_login_path).as_deref()
}

#[cfg(any(test, not(unix)))]
fn capture_login_path() -> Option<String> {
    // Tests stay independent of the developer's shell startup files.
    None
}

#[cfg(all(unix, not(test)))]
fn capture_login_path() -> Option<String> {
    use std::{
        io::Read,
        process::{Command, Stdio},
        time::Duration,
    };
    const MARKER: &str = "__YEET_LOGIN_PATH__";
    const DEADLINE: Duration = Duration::from_secs(5);
    if std::env::var("YEET_SHELL_LOGIN_PATH").is_ok_and(|value| value == "0") {
        return None;
    }
    let shell = user_shell()?;
    let name = std::path::Path::new(&shell)
        .file_name()?
        .to_str()?
        .to_owned();
    if !matches!(name.as_str(), "zsh" | "bash" | "sh" | "ksh" | "dash") {
        return None;
    }
    // Interactive login, so both profile files and rc files (where nvm,
    // pyenv and similar tools usually live) contribute. Startup noise is
    // ignored by reading only between the markers.
    let mut command = Command::new(&shell);
    command
        .args(["-l", "-i", "-c"])
        .arg(format!("printf '\\n{MARKER}%s{MARKER}\\n' \"$PATH\""))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    crate::platform::configure_process_group(&mut command);
    let mut child = command.spawn().ok()?;
    let mut stdout = child.stdout.take()?;
    let (sender, receiver) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut text = String::new();
        let _ = stdout.read_to_string(&mut text);
        let _ = sender.send(text);
    });
    let output = receiver.recv_timeout(DEADLINE).ok();
    if output.is_none() || child.try_wait().ok().flatten().is_none() {
        // A startup file that never returns (or a daemon holding stdout)
        // must not stall the first command.
        unsafe { libc::killpg(child.id() as libc::pid_t, libc::SIGKILL) };
    }
    let _ = child.wait();
    let output = output?;
    let path = output.split(MARKER).nth(1)?.trim();
    (!path.is_empty() && !path.contains('\0')).then(|| path.to_owned())
}

#[cfg(all(unix, not(test)))]
fn user_shell() -> Option<String> {
    if let Some(shell) = std::env::var("SHELL")
        .ok()
        .filter(|value| !value.is_empty())
    {
        return Some(shell);
    }
    // Apps started by launchd do not always inherit SHELL.
    let entry = unsafe { libc::getpwuid(libc::getuid()) };
    if entry.is_null() {
        return None;
    }
    let shell = unsafe { std::ffi::CStr::from_ptr((*entry).pw_shell) };
    shell
        .to_str()
        .ok()
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
}
```

#### `src/shell/log.rs`
```rust
//! Bounded disk-backed shell transcripts, shared by readers and job snapshots.

use std::{
    collections::BTreeMap,
    fs::File,
    io::{Read, Seek, SeekFrom, Write},
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

use anyhow::{Result, bail};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde::Serialize;

pub const SHELL_LOG_LIMIT: usize = 64 * 1024 * 1024;
pub const SESSION_SHELL_LOG_LIMIT: usize = 512 * 1024 * 1024;

#[derive(Clone)]
pub struct ShellOutputLog {
    inner: Arc<Mutex<LogState>>,
    changed: Arc<Condvar>,
    budget: Arc<AtomicUsize>,
}

struct LogState {
    file: File,
    bytes: usize,
    truncated: bool,
    error: Option<String>,
    finished: bool,
    spans: Vec<LogSpan>,
    release_budget: Option<Arc<AtomicUsize>>,
}

impl Drop for LogState {
    fn drop(&mut self) {
        if let Some(budget) = &self.release_budget {
            budget.fetch_sub(self.bytes, Ordering::AcqRel);
        }
    }
}

struct LogSpan {
    start: usize,
    end: usize,
    stream: &'static str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShellEventPage {
    pub events: Vec<ShellOutputEvent>,
    pub next_offset: usize,
    pub total_bytes: usize,
    pub finished: bool,
    pub truncated: bool,
    pub has_more: bool,
    pub capture_complete: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub capture_error: Option<String>,
}

/// Decoded model output. Cursors count retained raw bytes, exactly as the raw
/// terminal protocol does; decoding state is reconstructed from the log.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShellTextPage {
    pub chunks: Vec<ShellTextChunk>,
    pub offset: usize,
    pub next_offset: usize,
    pub total_bytes: usize,
    pub has_more: bool,
    pub finished: bool,
    pub truncated: bool,
    pub capture_complete: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub capture_error: Option<String>,
}

#[derive(Serialize)]
pub struct ShellTextChunk {
    pub stream: &'static str,
    pub content: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShellOutputEvent {
    pub offset: usize,
    pub next_offset: usize,
    pub stream: &'static str,
    /// Raw bytes, so clients can incrementally decode UTF-8 and terminal escapes.
    pub data_base64: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShellLogSnapshot {
    pub bytes: usize,
    pub truncated: bool,
    pub complete: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShellLogPage {
    pub content: String,
    pub offset: usize,
    pub next_offset: usize,
    pub total_bytes: usize,
    pub has_more: bool,
    pub finished: bool,
    pub truncated: bool,
}

impl ShellOutputLog {
    pub fn new(file: File, budget: Arc<AtomicUsize>) -> Self {
        Self::with_lifetime(file, budget, false)
    }

    /// Anonymous transcripts release their session budget when the last reader
    /// and job reference goes away. Persistent artifacts remain charged.
    pub fn new_ephemeral(file: File, budget: Arc<AtomicUsize>) -> Self {
        Self::with_lifetime(file, budget, true)
    }

    fn with_lifetime(file: File, budget: Arc<AtomicUsize>, ephemeral: bool) -> Self {
        Self {
            inner: Arc::new(Mutex::new(LogState {
                file,
                bytes: 0,
                truncated: false,
                error: None,
                finished: false,
                spans: Vec::new(),
                release_budget: ephemeral.then(|| budget.clone()),
            })),
            changed: Arc::new(Condvar::new()),
            budget,
        }
    }

    // Failure to spool must never stop draining the child's pipes: that can
    // deadlock the child. Surface loss in metadata while retaining live tails.
    pub(super) fn push(&self, stream: &'static str, bytes: &[u8]) {
        let mut state = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        if state.finished || state.error.is_some() || state.truncated {
            state.truncated |= !bytes.is_empty();
            return;
        }
        // Bound index memory independently of output size. Once a stream
        // transition cannot be indexed, stop recording rather than mislabel it.
        if state.spans.len() >= 65_536
            && state.spans.last().is_some_and(|span| span.stream != stream)
        {
            state.truncated = true;
            self.changed.notify_all();
            return;
        }
        let requested = bytes.len().min(SHELL_LOG_LIMIT.saturating_sub(state.bytes));
        let mut reserved = 0;
        let _ = self
            .budget
            .try_update(Ordering::AcqRel, Ordering::Acquire, |used| {
                reserved = requested.min(SESSION_SHELL_LOG_LIMIT.saturating_sub(used));
                Some(used + reserved)
            });
        state.truncated |= reserved < bytes.len();
        let mut written = 0;
        while written < reserved {
            match state.file.write(&bytes[written..reserved]) {
                Ok(0) => {
                    state.error = Some("Shell log write returned zero bytes".into());
                    break;
                }
                Ok(count) => written += count,
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(error) => {
                    state.error = Some(error.to_string());
                    break;
                }
            }
        }
        let start = state.bytes;
        state.bytes += written;
        let end = state.bytes;
        if written != 0 {
            if let Some(span) = state.spans.last_mut().filter(|span| span.stream == stream) {
                span.end = end;
            } else {
                state.spans.push(LogSpan { start, end, stream });
            }
        }
        state.truncated |= written < reserved;
        self.budget.fetch_sub(reserved - written, Ordering::AcqRel);
        self.changed.notify_all();
    }

    /// Wait without polling the producer. Cancellation only cancels this read,
    /// not the job. Offsets and payloads remain identical to immediate reads.
    pub fn wait_events(
        &self,
        offset: usize,
        max_bytes: usize,
        wait: Duration,
        cancel: &AtomicBool,
    ) -> Result<ShellEventPage> {
        self.wait_available(offset, wait, cancel)?;
        self.events(offset, max_bytes)
    }

    pub fn wait_text(
        &self,
        offset: usize,
        max_bytes: usize,
        wait: Duration,
        cancel: &AtomicBool,
    ) -> Result<ShellTextPage> {
        self.wait_available(offset, wait, cancel)?;
        self.text(offset, max_bytes)
    }

    fn wait_available(&self, offset: usize, wait: Duration, cancel: &AtomicBool) -> Result<()> {
        let deadline = Instant::now() + wait.min(Duration::from_secs(30));
        let mut state = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        loop {
            if offset > state.bytes {
                bail!(
                    "Shell output offset {offset} is past {} stored bytes",
                    state.bytes
                );
            }
            // Once recording is truncated (or a spool error occurs), no more
            // bytes will be added. Keep long-polling for completion rather
            // than returning empty pages in a tight loop for a live process.
            if offset < state.bytes || state.finished {
                break;
            }
            if cancel.load(Ordering::Acquire) {
                bail!("Shell output wait cancelled; the job is still running");
            }
            let now = Instant::now();
            if now >= deadline {
                break;
            }
            let (next, _) = self
                .changed
                .wait_timeout(state, (deadline - now).min(Duration::from_millis(250)))
                .unwrap_or_else(|p| p.into_inner());
            state = next;
        }
        Ok(())
    }

    pub fn events(&self, offset: usize, max_bytes: usize) -> Result<ShellEventPage> {
        let mut state = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        if offset > state.bytes {
            bail!(
                "Shell output offset {offset} is past {} stored bytes",
                state.bytes
            );
        }
        let total = state.bytes;
        let end = total.min(offset.saturating_add(max_bytes.clamp(1, 8192)));
        let spans: Vec<_> = state
            .spans
            .iter()
            .filter(|span| span.end > offset && span.start < end)
            .map(|span| (span.start.max(offset), span.end.min(end), span.stream))
            .take(128)
            .collect();
        let result = (|| -> Result<Vec<ShellOutputEvent>> {
            let mut events = Vec::with_capacity(spans.len());
            for (start, end, stream) in spans {
                state.file.seek(SeekFrom::Start(start as u64))?;
                let mut bytes = vec![0; end - start];
                state.file.read_exact(&mut bytes)?;
                events.push(ShellOutputEvent {
                    offset: start,
                    next_offset: end,
                    stream,
                    data_base64: STANDARD.encode(bytes),
                });
            }
            Ok(events)
        })();
        state.file.seek(SeekFrom::Start(total as u64))?;
        let events = result?;
        let next_offset = events.last().map_or(offset, |event| event.next_offset);
        Ok(ShellEventPage {
            events,
            next_offset,
            total_bytes: total,
            finished: state.finished,
            truncated: state.truncated,
            has_more: next_offset < total,
            capture_complete: !state.truncated && state.error.is_none(),
            capture_error: state.error.clone(),
        })
    }

    /// Decode each stream separately, retaining split UTF-8 scalars across
    /// chunks, pages, and interleaved stdout/stderr. At most three earlier bytes
    /// per stream are needed. The bounded span index is scanned, but previous
    /// raw transcript bytes are not reread beyond these decoder prefixes.
    pub fn text(&self, offset: usize, max_bytes: usize) -> Result<ShellTextPage> {
        let mut state = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        if offset > state.bytes {
            bail!(
                "Shell output offset {offset} is past {} stored bytes",
                state.bytes
            );
        }
        let total = state.bytes;
        let end = total.min(offset.saturating_add(max_bytes.clamp(1, 8192)));
        let spans: Vec<_> = state
            .spans
            .iter()
            .filter(|span| span.end > offset && span.start < end)
            .map(|span| (span.start.max(offset), span.end.min(end), span.stream))
            .take(128)
            .collect();
        let next_offset = spans.last().map_or(offset, |(_, end, _)| *end);
        let final_page =
            next_offset == total && (state.finished || state.truncated || state.error.is_some());
        let result = (|| -> Result<Vec<ShellTextChunk>> {
            let mut decoders = BTreeMap::new();
            // Include streams absent from this page so a final incomplete scalar
            // can be flushed even if the last bytes belonged to another stream.
            let streams: Vec<_> = state
                .spans
                .iter()
                .map(|span| span.stream)
                .collect::<std::collections::BTreeSet<_>>()
                .into_iter()
                .collect();
            for stream in streams {
                decoders.insert(stream, pending_utf8_before(&mut state, stream, offset)?);
            }
            let mut chunks = Vec::new();
            for (start, end, stream) in spans {
                state.file.seek(SeekFrom::Start(start as u64))?;
                let mut bytes = vec![0; end - start];
                state.file.read_exact(&mut bytes)?;
                let content = decode_utf8(decoders.entry(stream).or_default(), &bytes, false);
                append_text_chunk(&mut chunks, stream, content);
            }
            if final_page {
                for (stream, pending) in &mut decoders {
                    append_text_chunk(&mut chunks, stream, decode_utf8(pending, &[], true));
                }
            }
            Ok(chunks)
        })();
        // Reading the prefix and the page shares the append handle.
        state.file.seek(SeekFrom::Start(total as u64))?;
        let chunks = result?;
        Ok(ShellTextPage {
            chunks,
            offset,
            next_offset,
            total_bytes: total,
            has_more: next_offset < total,
            finished: state.finished,
            truncated: state.truncated,
            capture_complete: !state.truncated && state.error.is_none(),
            capture_error: state.error.clone(),
        })
    }

    pub fn finish(&self) {
        self.inner
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .finished = true;
        self.changed.notify_all();
    }

    pub(super) fn incomplete(&self, error: impl ToString) {
        let mut state = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        state.truncated = true;
        state.error.get_or_insert_with(|| error.to_string());
        self.changed.notify_all();
    }

    pub fn snapshot(&self) -> ShellLogSnapshot {
        let state = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        ShellLogSnapshot {
            bytes: state.bytes,
            truncated: state.truncated,
            complete: state.finished && !state.truncated && state.error.is_none(),
            error: state.error.clone(),
        }
    }

    /// Offsets are raw bytes, not characters. A snapshot has a fixed endpoint
    /// even while a command is continuously appending to the transcript.
    pub fn read(&self, offset: usize, max_bytes: usize) -> Result<ShellLogPage> {
        let mut state = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        if offset > state.bytes {
            bail!(
                "Shell output offset {offset} is past {} stored bytes",
                state.bytes
            );
        }
        let end = state.bytes;
        let length = max_bytes.clamp(1, 8192).min(end - offset);
        let mut bytes = vec![0; length];
        state.file.seek(SeekFrom::Start(offset as u64))?;
        let result = state.file.read_exact(&mut bytes);
        // Restore the append cursor even on a failed read.
        state.file.seek(SeekFrom::Start(end as u64))?;
        result?;
        // Don't split a valid UTF-8 suffix between pages. Invalid interior
        // bytes are still presented lossily and offsets always count bytes.
        if offset + length < end && length >= 4 {
            for trailing in 1..=3 {
                let start = length - trailing;
                if matches!(bytes[start], 0xc2..=0xf4)
                    && std::str::from_utf8(&bytes[start..])
                        .is_err_and(|error| error.error_len().is_none())
                {
                    bytes.truncate(start);
                    break;
                }
            }
        }
        let next_offset = offset + bytes.len();
        Ok(ShellLogPage {
            content: String::from_utf8_lossy(&bytes).into_owned(),
            offset,
            next_offset,
            total_bytes: end,
            has_more: next_offset < end,
            finished: state.finished,
            truncated: state.truncated,
        })
    }
}

fn pending_utf8_before(state: &mut LogState, stream: &str, offset: usize) -> Result<Vec<u8>> {
    let mut remaining = 3;
    let mut ranges = Vec::new();
    for span in state
        .spans
        .iter()
        .rev()
        .filter(|span| span.stream == stream && span.start < offset)
    {
        let end = span.end.min(offset);
        let start = span.start.max(end.saturating_sub(remaining));
        ranges.push((start, end));
        remaining -= end - start;
        if remaining == 0 {
            break;
        }
    }
    let mut tail = Vec::with_capacity(3);
    for (start, end) in ranges.into_iter().rev() {
        state.file.seek(SeekFrom::Start(start as u64))?;
        let mut bytes = vec![0; end - start];
        state.file.read_exact(&mut bytes)?;
        tail.extend_from_slice(&bytes);
    }
    for start in 0..tail.len() {
        if matches!(tail[start], 0xc2..=0xf4)
            && std::str::from_utf8(&tail[start..])
                .is_err_and(|error| error.valid_up_to() == 0 && error.error_len().is_none())
        {
            return Ok(tail[start..].to_vec());
        }
    }
    Ok(Vec::new())
}

fn decode_utf8(pending: &mut Vec<u8>, bytes: &[u8], finished: bool) -> String {
    pending.extend_from_slice(bytes);
    let mut content = String::new();
    let mut consumed = 0;
    while consumed < pending.len() {
        match std::str::from_utf8(&pending[consumed..]) {
            Ok(text) => {
                content.push_str(text);
                consumed = pending.len();
            }
            Err(error) => {
                let valid_end = consumed + error.valid_up_to();
                content.push_str(std::str::from_utf8(&pending[consumed..valid_end]).unwrap());
                consumed = valid_end;
                match error.error_len() {
                    Some(length) => {
                        content.push('\u{fffd}');
                        consumed += length;
                    }
                    None => break,
                }
            }
        }
    }
    pending.drain(..consumed);
    if finished && !pending.is_empty() {
        content.push('\u{fffd}');
        pending.clear();
    }
    content
}

fn append_text_chunk(chunks: &mut Vec<ShellTextChunk>, stream: &'static str, content: String) {
    if content.is_empty() {
        return;
    }
    if let Some(last) = chunks.last_mut().filter(|chunk| chunk.stream == stream) {
        last.content.push_str(&content);
    } else {
        chunks.push(ShellTextChunk { stream, content });
    }
}
```

#### `src/shell/parse.rs`
```rust
//! Bash syntax tree for permission checks: every simple command in a script,
//! wherever it sits (pipelines, `&&` lists, subshells, `if` bodies, command
//! and process substitutions), with its words unquoted. A hand-split command
//! line misses commands such as `echo $(rm x)` or `if true; then rm x; fi`.

use tree_sitter::{Node, Parser};

#[derive(Debug, Default)]
pub(crate) struct Script {
    pub commands: Vec<SimpleCommand>,
    /// The parser could not read part of the text (unsupported or broken
    /// syntax), so `commands` may be missing some.
    pub incomplete: bool,
    /// A redirection writes somewhere other than `/dev/null` or another
    /// file descriptor.
    pub writes_files: bool,
}

#[derive(Debug, Default)]
pub(crate) struct SimpleCommand {
    /// Leading `NAME=value` assignments, as written.
    pub assignments: Vec<String>,
    /// The command name followed by its arguments, unquoted.
    pub words: Vec<Word>,
    /// Heredoc or here-string text fed to the command's standard input.
    pub stdin: Option<String>,
}

#[derive(Debug)]
pub(crate) struct Word {
    pub text: String,
    /// No parameter, command or arithmetic expansion: the text is exactly
    /// what the command receives (globs aside).
    pub literal: bool,
}

impl SimpleCommand {
    pub fn texts(&self) -> Vec<String> {
        self.words.iter().map(|word| word.text.clone()).collect()
    }
}

pub(crate) fn parse(source: &str) -> Script {
    thread_local! {
        static PARSER: std::cell::RefCell<Option<Parser>> = const { std::cell::RefCell::new(None) };
    }
    let tree = PARSER.with(|cell| {
        let mut slot = cell.borrow_mut();
        if slot.is_none() {
            let mut parser = Parser::new();
            parser
                .set_language(&tree_sitter_bash::LANGUAGE.into())
                .ok()?;
            *slot = Some(parser);
        }
        slot.as_mut()?.parse(source, None)
    });
    let Some(tree) = tree else {
        return Script {
            incomplete: true,
            ..Script::default()
        };
    };
    let root = tree.root_node();
    let mut script = Script {
        incomplete: root.has_error(),
        ..Script::default()
    };
    collect(root, source.as_bytes(), &mut script);
    script
}

fn collect(node: Node, source: &[u8], script: &mut Script) {
    match node.kind() {
        "command" => script.commands.push(simple_command(node, source)),
        "redirected_statement" => {
            // A heredoc or here-string feeds the statement's own command.
            let stdin = stdin_text(node, source);
            let first = script.commands.len();
            let mut cursor = node.walk();
            for child in node.named_children(&mut cursor) {
                collect(child, source, script);
            }
            if let (Some(text), Some(command)) = (stdin, script.commands.get_mut(first)) {
                command.stdin.get_or_insert(text);
            }
            return;
        }
        "file_redirect" if redirect_writes_file(node, source) => script.writes_files = true,
        _ => {}
    }
    // Children of a command hold its substitutions, which are commands too.
    let mut cursor = node.walk();
    for child in node.named_children(&mut cursor) {
        collect(child, source, script);
    }
}

fn simple_command(node: Node, source: &[u8]) -> SimpleCommand {
    let mut command = SimpleCommand::default();
    let mut cursor = node.walk();
    for child in node.named_children(&mut cursor) {
        match child.kind() {
            "variable_assignment" if command.words.is_empty() => {
                command.assignments.push(text(child, source).to_owned());
            }
            "file_redirect" | "heredoc_redirect" | "herestring_redirect" => {
                if child.kind() == "herestring_redirect" {
                    command.stdin = herestring(child, source);
                }
            }
            "command_name" => match child.named_child(0) {
                Some(name) => command.words.push(word(name, source)),
                None => command.words.push(word(child, source)),
            },
            _ => command.words.push(word(child, source)),
        }
    }
    command
}

fn stdin_text(statement: Node, source: &[u8]) -> Option<String> {
    let mut cursor = statement.walk();
    for child in statement.children_by_field_name("redirect", &mut cursor) {
        match child.kind() {
            "heredoc_redirect" => {
                let mut inner = child.walk();
                if let Some(body) = child
                    .named_children(&mut inner)
                    .find(|part| part.kind() == "heredoc_body")
                {
                    return Some(text(body, source).to_owned());
                }
            }
            "herestring_redirect" => return herestring(child, source),
            _ => {}
        }
    }
    None
}

fn herestring(node: Node, source: &[u8]) -> Option<String> {
    node.named_child(0).map(|value| word(value, source).text)
}

fn redirect_writes_file(node: Node, source: &[u8]) -> bool {
    let operator = (0..node.child_count())
        .filter_map(|index| node.child(index))
        .find(|child| !child.is_named())
        .map(|child| text(child, source))
        .unwrap_or("");
    if !operator.contains('>') {
        return false;
    }
    let Some(destination) = node.child_by_field_name("destination") else {
        return true;
    };
    let target = word(destination, source);
    if !target.literal {
        return true;
    }
    let duplicates_descriptor = matches!(operator, ">&" | "<&")
        && (target.text == "-" || target.text.chars().all(|ch| ch.is_ascii_digit()));
    !(duplicates_descriptor || target.text == "/dev/null")
}

/// The value a word node passes to its command.
fn word(node: Node, source: &[u8]) -> Word {
    match node.kind() {
        "word" | "number" => Word {
            text: unescape(text(node, source)),
            literal: true,
        },
        "raw_string" => Word {
            text: strip_pair(text(node, source), "'", "'").to_owned(),
            literal: true,
        },
        "ansi_c_string" => Word {
            text: strip_pair(text(node, source), "$'", "'").to_owned(),
            literal: true,
        },
        "string" | "translated_string" | "concatenation" => {
            let mut value = String::new();
            let mut literal = true;
            let mut cursor = node.walk();
            for part in node.named_children(&mut cursor) {
                if part.kind() == "string_content" {
                    value.push_str(&unescape_double_quoted(text(part, source)));
                } else {
                    let inner = word(part, source);
                    literal &= inner.literal;
                    value.push_str(&inner.text);
                }
            }
            Word {
                text: value,
                literal,
            }
        }
        _ => Word {
            text: text(node, source).to_owned(),
            literal: false,
        },
    }
}

fn text<'a>(node: Node, source: &'a [u8]) -> &'a str {
    node.utf8_text(source).unwrap_or("")
}

fn strip_pair<'a>(value: &'a str, open: &str, close: &str) -> &'a str {
    value
        .strip_prefix(open)
        .and_then(|rest| rest.strip_suffix(close))
        .unwrap_or(value)
}

fn unescape(value: &str) -> String {
    let mut output = String::with_capacity(value.len());
    let mut chars = value.chars();
    while let Some(ch) = chars.next() {
        if ch == '\\' {
            if let Some(next) = chars.next()
                && next != '\n'
            {
                output.push(next);
            }
        } else {
            output.push(ch);
        }
    }
    output
}

fn unescape_double_quoted(value: &str) -> String {
    let mut output = String::with_capacity(value.len());
    let mut chars = value.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\\'
            && let Some(&next) = chars.peek()
            && matches!(next, '"' | '\\' | '$' | '`' | '\n')
        {
            chars.next();
            if next != '\n' {
                output.push(next);
            }
        } else {
            output.push(ch);
        }
    }
    output
}
```

#### `src/shell/policy.rs`
```rust
//! Conservative shell command classification for permission checks.
//!
//! Commands are read from the bash syntax tree, so ones hidden inside
//! substitutions, subshells, control flow, heredocs fed to a shell, `eval`,
//! `xargs` and `find -exec` are classified too. When the parser cannot read
//! part of a command, the older word splitter also runs over it.

use std::{collections::BTreeSet, path::Path};

use super::{command_words, is_assignment, parse, split_shell_segments};

const MAX_NESTED_SHELL_POLICY_DEPTH: usize = 32;

const WRITE_EXECUTABLES: &[&str] = &[
    "rm",
    "mv",
    "cp",
    "mkdir",
    "rmdir",
    "touch",
    "truncate",
    "tee",
    "install",
    "ln",
    "chmod",
    "chown",
    "chgrp",
    "chflags",
    "xattr",
    "patch",
    "ed",
    "ex",
    "vi",
    "vim",
    "nvim",
    "nano",
    "emacs",
    "del",
    "erase",
    "copy",
    "move",
    "md",
    "rd",
    "ren",
    "rename",
    "remove-item",
    "move-item",
    "copy-item",
    "new-item",
    "set-content",
    "add-content",
    "clear-content",
    "rename-item",
    "set-item",
    "out-file",
];

const GIT_MUTATING: &[&str] = &[
    "add",
    "am",
    "apply",
    "branch",
    "checkout",
    "cherry-pick",
    "clean",
    "clone",
    "commit",
    "config",
    "fetch",
    "gc",
    "init",
    "merge",
    "mv",
    "pull",
    "push",
    "rebase",
    "reset",
    "restore",
    "revert",
    "rm",
    "stash",
    "submodule",
    "switch",
    "tag",
    "worktree",
];

const DEPENDENCY_TOOLS: &[&str] = &[
    "npm", "pnpm", "yarn", "bun", "cargo", "pip", "pip3", "gem", "brew",
];

const DEPENDENCY_MUTATING: &[&str] = &[
    "add",
    "install",
    "uninstall",
    "remove",
    "rm",
    "update",
    "upgrade",
    "link",
    "unlink",
    "publish",
    "pack",
    "prune",
    "dedupe",
];

/// The first operation in `command` that needs the user's approval before
/// it runs in the sandbox, such as `rm` or `git commit`.
pub fn restricted_operation(command: &str) -> Option<String> {
    restricted_operation_inner(command, 0)
}

fn restricted_operation_inner(command: &str, depth: usize) -> Option<String> {
    if depth >= MAX_NESTED_SHELL_POLICY_DEPTH {
        // Treat excessively nested shell wrappers conservatively instead of
        // recursively walking an attacker- or model-controlled command until
        // the MCP stdio process exhausts its main-thread stack.
        return Some("nested shell command".into());
    }
    let script = parse::parse(command);
    for simple in &script.commands {
        if let Some(operation) = classify_words(&simple.texts(), simple.stdin.as_deref(), depth) {
            return Some(operation);
        }
    }
    if script.incomplete {
        // PowerShell, cmd and unusual syntax may not parse as bash.
        for segment in split_shell_segments(command) {
            if let Some(operation) = classify_words(&command_words(&segment), None, depth) {
                return Some(operation);
            }
        }
    }
    None
}

/// Words that run the rest of the command line, and their options that take
/// a separate value.
fn wrapper_value_options(name: &str) -> Option<&'static [&'static str]> {
    Some(match name {
        "command" | "exec" | "nohup" | "time" | "builtin" => &[],
        "env" => &["-u", "-C", "--unset", "--chdir"],
        "nice" => &["-n"],
        "sudo" | "doas" => &["-u", "-g", "-C", "-D", "-h", "-p", "-U"],
        "timeout" => &["-s", "-k", "--signal", "--kill-after"],
        "xargs" => &["-I", "-n", "-L", "-P", "-d", "-E", "-s", "-a"],
        "stdbuf" => &["-i", "-o", "-e"],
        _ => return None,
    })
}

/// The executable that `words` runs, after leading assignments and wrappers
/// such as `env`, `sudo`, `timeout 60` or `xargs -n1`.
fn executable_index(words: &[String]) -> Option<usize> {
    let mut index = 0;
    while index < words.len() && is_assignment(&words[index]) {
        index += 1;
    }
    loop {
        let name = executable_name(words.get(index)?);
        let Some(value_options) = wrapper_value_options(&name) else {
            return Some(index);
        };
        // `command -v x` and `type x` only look the name up.
        if name == "command" && words.get(index + 1).is_some_and(|w| w == "-v" || w == "-V") {
            return None;
        }
        index += 1;
        let mut positional_left = usize::from(name == "timeout");
        while let Some(word) = words.get(index) {
            if value_options.contains(&word.as_str()) {
                index += 2;
            } else if (word.starts_with('-') && word.len() > 1)
                || (name == "env" && is_assignment(word))
            {
                index += 1;
            } else if positional_left > 0 {
                positional_left -= 1;
                index += 1;
            } else {
                break;
            }
        }
    }
}

fn executable_name(word: &str) -> String {
    Path::new(word)
        .file_name()
        .and_then(|v| v.to_str())
        .unwrap_or(word)
        .to_ascii_lowercase()
}

fn classify_words(words: &[String], stdin: Option<&str>, depth: usize) -> Option<String> {
    let index = executable_index(words)?;
    let executable = executable_name(&words[index]);
    let rest = &words[index + 1..];
    let nested = |script: &str| restricted_operation_inner(script, depth + 1);
    if WRITE_EXECUTABLES.contains(&executable.as_str()) {
        return Some(executable);
    }
    match executable.as_str() {
        "sed"
            if rest.iter().any(|word| {
                word == "--in-place"
                    || word.starts_with("--in-place=")
                    || (word.starts_with('-') && !word.starts_with("--") && word[1..].contains('i'))
            }) =>
        {
            return Some("sed -i".into());
        }
        "git" => {
            if rest.len() == 2
                && rest[0].eq_ignore_ascii_case("branch")
                && rest[1].eq_ignore_ascii_case("--show-current")
            {
                return None;
            }
            let mut skip_next = false;
            for word in rest {
                if skip_next {
                    skip_next = false;
                    continue;
                }
                if matches!(
                    word.as_str(),
                    "-c" | "-C" | "--git-dir" | "--work-tree" | "--namespace" | "--exec-path"
                ) {
                    skip_next = true;
                    continue;
                }
                if word.starts_with('-') {
                    continue;
                }
                if GIT_MUTATING.contains(&word.to_ascii_lowercase().as_str()) {
                    return Some(format!("git {word}"));
                }
                break;
            }
        }
        "find" => {
            if rest.iter().any(|word| word == "-delete") {
                return Some("find -delete".into());
            }
            let mut words = rest.iter();
            while words.any(|word| matches!(word.as_str(), "-exec" | "-execdir" | "-ok" | "-okdir"))
            {
                let action: Vec<String> = words
                    .by_ref()
                    .take_while(|word| !matches!(word.as_str(), ";" | "+"))
                    .cloned()
                    .collect();
                if let Some(operation) = classify_words(&action, None, depth + 1) {
                    return Some(operation);
                }
            }
        }
        "eval" => return nested(&rest.join(" ")),
        "sh" | "bash" | "zsh" | "dash" | "ksh" => {
            let inline = rest
                .windows(2)
                .find(|pair| {
                    pair[0].starts_with('-') && !pair[0].starts_with("--") && pair[0].contains('c')
                })
                .map(|pair| pair[1].as_str());
            match inline {
                Some(script) => return nested(script),
                // A script read from standard input, such as a heredoc.
                None if rest.iter().all(|word| word.starts_with('-')) => {
                    return stdin.and_then(nested);
                }
                None => {}
            }
        }
        "cmd" | "cmd.exe" => {
            for pair in rest.windows(2) {
                if matches!(pair[0].to_ascii_lowercase().as_str(), "/c" | "/k")
                    && let Some(value) = nested(&pair[1])
                {
                    return Some(value);
                }
            }
        }
        "powershell" | "powershell.exe" | "pwsh" | "pwsh.exe" => {
            for pair in rest.windows(2) {
                let flag = pair[0].to_ascii_lowercase();
                if matches!(flag.as_str(), "-c" | "-command")
                    && let Some(value) = nested(&pair[1])
                {
                    return Some(value);
                }
                // An encoded command hides its script text from naive
                // inspection; decode it and classify the payload.
                if matches!(flag.as_str(), "-e" | "-ec" | "-encodedcommand")
                    && let Some(script) = decode_powershell_command(&pair[1])
                    && let Some(value) = nested(&script)
                {
                    return Some(value);
                }
            }
        }
        _ => {}
    }
    if DEPENDENCY_TOOLS.contains(&executable.as_str())
        && let Some(subcommand) = rest.iter().find(|word| !word.starts_with('-'))
        && DEPENDENCY_MUTATING.contains(&subcommand.to_ascii_lowercase().as_str())
    {
        return Some(format!("{executable} {subcommand}"));
    }
    None
}

/// Whether `command` only reads: every command in it is a known reader and
/// nothing is redirected into a file. Such commands leave cached workspace
/// state valid.
pub fn is_read_only_inspection(command: &str) -> bool {
    let script = parse::parse(command);
    !script.incomplete
        && !script.writes_files
        && !script.commands.is_empty()
        && script
            .commands
            .iter()
            .all(|simple| is_reader(&simple.texts()))
}

fn is_reader(words: &[String]) -> bool {
    let mut index = 0;
    while index < words.len() && is_assignment(&words[index]) {
        index += 1;
    }
    let Some(first) = words.get(index) else {
        return true;
    };
    let name = executable_name(first);
    let rest = &words[index + 1..];
    let has = |flags: &[&str]| rest.iter().any(|word| flags.contains(&word.as_str()));
    match name.as_str() {
        "cat" | "head" | "tail" | "grep" | "rg" | "ls" | "tree" | "pwd" | "stat" | "wc"
        | "file" | "ps" | "pgrep" | "lsof" | "shasum" | "sha256sum" | "md5" | "which" | "test"
        | "[" | "uname" | "sw_vers" | "echo" | "printf" | "true" | "type" => true,
        "sed" => !rest
            .iter()
            .any(|word| word.starts_with("--in-place") || word.starts_with("-i")),
        "awk" => !rest.iter().any(|word| word.contains("system(")),
        "find" => !has(&[
            "-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf",
            "-fls",
        ]),
        "git" => matches!(
            rest.first().map(String::as_str),
            Some(
                "status" | "diff" | "log" | "show" | "rev-parse" | "ls-files" | "ls-tree" | "grep"
            )
        ),
        "command" => rest.first().is_some_and(|word| word == "-v"),
        _ => false,
    }
}

/// Whether `command` may run outside the sandbox without asking because the
/// user allowed it: every command in it starts with one of `rules` (written
/// literally) or is a plain output filter such as `tail`, nothing is
/// redirected into a file, and no assignment changes how programs load.
pub fn allowed_by_command_rules(command: &str, rules: &BTreeSet<Vec<String>>) -> bool {
    if rules.is_empty() {
        return false;
    }
    let script = parse::parse(command);
    if script.incomplete || script.writes_files || script.commands.is_empty() {
        return false;
    }
    script.commands.iter().all(|simple| {
        simple.assignments.iter().all(|assignment| {
            let name = assignment.split('=').next().unwrap_or_default();
            HARMLESS_ASSIGNMENTS.contains(&name)
        }) && (is_output_filter(&simple.texts())
            || rules.iter().any(|rule| {
                rule.len() <= simple.words.len()
                    && rule
                        .iter()
                        .zip(&simple.words)
                        .all(|(expected, word)| word.literal && word.text == *expected)
            }))
    })
}

const HARMLESS_ASSIGNMENTS: &[&str] = &[
    "RUST_LOG",
    "RUST_BACKTRACE",
    "NODE_ENV",
    "CI",
    "NO_COLOR",
    "FORCE_COLOR",
    "TZ",
    "DEBUG",
];

/// Commands that only reshape text they are given, for pipelines such as
/// `cargo test 2>&1 | tail -30`. None of them write files or run programs.
fn is_output_filter(words: &[String]) -> bool {
    let Some((name, rest)) = words.split_first() else {
        return false;
    };
    match name.as_str() {
        "cat" | "head" | "tail" | "grep" | "wc" | "cut" | "tr" | "nl" | "echo" | "printf"
        | "true" | "false" | "pwd" | "ls" => true,
        "sort" => !rest
            .iter()
            .any(|word| word.starts_with("-o") || word.starts_with("--output")),
        _ => false,
    }
}

/// Why a proposed allowed-command prefix is too broad to save, if it is:
/// one that lets the model run arbitrary code with no further prompt.
pub fn command_rule_problem(rule: &[String]) -> Option<String> {
    let first = executable_name(rule.first()?);
    if wrapper_value_options(&first).is_some()
        || matches!(
            first.as_str(),
            "sh" | "bash"
                | "zsh"
                | "dash"
                | "ksh"
                | "fish"
                | "csh"
                | "tcsh"
                | "eval"
                | "su"
                | "osascript"
                | "cmd"
                | "cmd.exe"
                | "pwsh"
                | "powershell"
                | "powershell.exe"
        )
    {
        return Some(format!(
            "`{first}` runs any other command; allow the specific command instead"
        ));
    }
    let interpreter = matches!(
        first.as_str(),
        "python"
            | "python3"
            | "node"
            | "ruby"
            | "perl"
            | "php"
            | "lua"
            | "deno"
            | "bun"
            | "npx"
            | "pnpx"
            | "bunx"
            | "uvx"
            | "pipx"
    );
    if interpreter && rule.get(1).is_none_or(|word| word.starts_with('-')) {
        return Some(format!(
            "`{first}` alone runs arbitrary code; include the script or subcommand, such as `{first} test`"
        ));
    }
    None
}

fn decode_powershell_command(encoded: &str) -> Option<String> {
    use base64::Engine;
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(encoded.trim())
        .ok()?;
    if bytes.len() % 2 != 0 {
        return None;
    }
    let (units, _) = bytes.as_chunks::<2>();
    let units = units
        .iter()
        .map(|pair| u16::from_le_bytes(*pair))
        .collect::<Vec<_>>();
    String::from_utf16(&units).ok()
}
```

#### `src/shell/selection.rs`
```rust
use anyhow::{Result, bail};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    process::Command,
    sync::{Mutex, OnceLock},
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ShellKind {
    Bash,
    Zsh,
    Sh,
    Powershell,
    Cmd,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LaunchSpec {
    pub executable: PathBuf,
    pub args: Vec<String>,
    /// Windows: place `args` on the command line verbatim instead of applying
    /// MSVCRT argument quoting. Cmd and PowerShell parse their command lines
    /// with their own rules and must receive script text unescaped.
    #[serde(default)]
    pub verbatim: bool,
}
impl LaunchSpec {
    pub fn command(&self) -> Command {
        let mut command = Command::new(&self.executable);
        #[cfg(windows)]
        if self.verbatim {
            use std::os::windows::process::CommandExt;
            for arg in &self.args {
                command.raw_arg(arg);
            }
            return command;
        }
        let _ = &self.verbatim;
        command.args(&self.args);
        command
    }

    /// Windows caps process command lines at 32,767 UTF-16 code units. Keep
    /// headroom for quoting and refuse oversized launches with an actionable
    /// error instead of a raw CreateProcess failure.
    #[cfg(windows)]
    pub fn ensure_command_line_fits(&self, context: &str) -> Result<()> {
        let mut units = self.executable.to_string_lossy().encode_utf16().count() + 3;
        for arg in &self.args {
            units += arg.encode_utf16().count() + 3;
        }
        if units > 30_000 {
            bail!(
                "{} is too long for a Windows process command line ({} UTF-16 units, limit 30,000). Write the script to a file and run it with a short command instead.",
                context,
                units
            );
        }
        Ok(())
    }
}

#[derive(Debug, Clone)]
pub struct SelectedShell {
    pub kind: ShellKind,
    pub executable: PathBuf,
}

fn executable(path: &Path) -> bool {
    let Ok(meta) = path.metadata() else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}
fn find(name: &str) -> Option<PathBuf> {
    find_in(name, |_| true)
}

#[cfg(windows)]
fn is_store_shim_dir(dir: &Path) -> bool {
    // The Microsoft Store `WindowsApps` folder hosts executable alias stubs
    // that open the Store when the real app is not installed.
    dir.components().any(|c| {
        c.as_os_str()
            .to_string_lossy()
            .eq_ignore_ascii_case("windowsapps")
    })
}

/// PATH scan that skips executable-alias shim directories: the Microsoft Store
/// `WindowsApps` folder (whose stubs open the Store when the app is missing)
/// and the system directories hosting the WSL `bash.exe` launcher, which is
/// not Git Bash.
#[cfg(windows)]
fn find_real(name: &str) -> Option<PathBuf> {
    find_in(name, |dir| !is_alias_shim_dir(dir))
}

fn find_in(name: &str, accept: impl Fn(&Path) -> bool) -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    std::env::split_paths(&path)
        .filter(|p| p.is_absolute() && accept(p))
        .map(|p| p.join(name))
        .find(|p| executable(p))
}

#[cfg(windows)]
fn is_alias_shim_dir(dir: &Path) -> bool {
    if is_store_shim_dir(dir) {
        return true;
    }
    let Some(root) = std::env::var_os("SystemRoot") else {
        return false;
    };
    let dir = dir.to_string_lossy().to_ascii_lowercase();
    ["system32", "syswow64"].iter().any(|suffix| {
        dir == PathBuf::from(&root)
            .join(suffix)
            .to_string_lossy()
            .to_ascii_lowercase()
    })
}

/// Known Git for Windows layouts: machine installs under Program Files,
/// per-user installs under LocalAppData, and Scoop installs.
#[cfg(windows)]
fn git_bash_candidates() -> Vec<PathBuf> {
    let mut candidates = Vec::new();
    let mut push = |base: &Path| {
        for suffix in [
            ["Git", "bin", "bash.exe"].as_slice(),
            ["Programs", "Git", "bin", "bash.exe"].as_slice(),
        ] {
            let mut path = base.to_path_buf();
            path.extend(suffix);
            candidates.push(path);
        }
    };
    for base in [
        std::env::var_os("ProgramFiles"),
        std::env::var_os("ProgramFiles(x86)"),
        std::env::var_os("LOCALAPPDATA"),
    ]
    .into_iter()
    .flatten()
    {
        push(&PathBuf::from(base));
    }
    for base in [
        dirs::home_dir().map(|home| home.join("scoop").join("apps")),
        std::env::var_os("ProgramData").map(|data| PathBuf::from(data).join("scoop").join("apps")),
    ]
    .into_iter()
    .flatten()
    {
        candidates.push(
            base.join("git")
                .join("current")
                .join("bin")
                .join("bash.exe"),
        );
    }
    candidates
}

#[cfg(windows)]
fn windows_system(name: &str) -> Option<PathBuf> {
    let root = std::env::var_os("SystemRoot")?;
    Some(PathBuf::from(root).join("System32").join(name))
}

/// Resolves a direct `executable` the way Windows command lookup would
/// (PATH plus PATHEXT), returning the concrete path to launch. Batch files
/// are rejected with an explicit error: cmd re-expands their arguments
/// (`%*`), so arbitrary arguments cannot be passed safely without a shell
/// script of the caller's own.
#[cfg(windows)]
pub fn resolve_windows_executable(name: &str) -> Result<PathBuf> {
    let path = Path::new(name);
    let mut batch_fallback = None;
    let mut consider = |candidate: PathBuf| -> Option<PathBuf> {
        if !executable(&candidate) {
            return None;
        }
        let extension = candidate
            .extension()
            .map(|e| e.to_string_lossy().to_ascii_lowercase());
        match extension.as_deref() {
            Some("exe") | Some("com") => Some(candidate),
            Some("bat") | Some("cmd") => {
                batch_fallback.get_or_insert(candidate);
                None
            }
            _ => None,
        }
    };
    let exts = std::env::var_os("PATHEXT").unwrap_or_else(|| ".COM;.EXE;.BAT;.CMD".into());
    let exts = std::env::split_paths(&exts)
        .map(|ext| ext.to_string_lossy().into_owned())
        .collect::<Vec<_>>();
    let found = if name.contains(['\\', '/']) || path.is_absolute() {
        let mut found = None;
        for candidate in path.with_extension_candidates(&exts) {
            if let Some(resolved) = consider(candidate) {
                found = Some(resolved);
                break;
            }
        }
        found
    } else {
        std::env::var_os("PATH")
            .into_iter()
            .flat_map(|path| std::env::split_paths(&path).collect::<Vec<_>>())
            .filter(|dir| dir.is_absolute() && !is_store_shim_dir(dir))
            .flat_map(|dir| dir.join(name).with_extension_candidates(&exts))
            .find_map(&mut consider)
    };
    if let Some(found) = found {
        return Ok(found);
    }
    if let Some(batch) = batch_fallback {
        bail!(
            "'{}' resolves to the Windows batch file '{}', which cannot take arbitrary arguments safely. Run it through a shell command instead (for example command: \"{} ...\"), or point executable at an .exe.",
            name,
            batch.display(),
            name
        );
    }
    bail!("Executable '{name}' was not found on PATH")
}

/// The candidate path itself plus PATHEXT-suffixed variants, in lookup order.
#[cfg(windows)]
trait ExtensionCandidates {
    fn with_extension_candidates(&self, exts: &[String]) -> Vec<PathBuf>;
}
#[cfg(windows)]
impl ExtensionCandidates for Path {
    fn with_extension_candidates(&self, exts: &[String]) -> Vec<PathBuf> {
        // Windows appends PATHEXT suffixes only to extension-less names.
        if self.extension().is_some() {
            return vec![self.to_path_buf()];
        }
        let mut candidates = Vec::with_capacity(exts.len() + 1);
        for ext in exts {
            let ext = ext.trim_start_matches('.');
            if !ext.is_empty() {
                candidates.push(self.with_extension(ext));
            }
        }
        candidates.push(self.to_path_buf());
        candidates
    }
}

fn discover(kind: ShellKind) -> Option<PathBuf> {
    #[cfg(windows)]
    {
        match kind {
            ShellKind::Bash => {
                // Probe known Git for Windows locations first, so the PATH
                // scan cannot mistake the WSL or Store bash launcher for
                // Git Bash.
                git_bash_candidates()
                    .into_iter()
                    .find(|p| executable(p))
                    .or_else(|| find_real("bash.exe"))
            }
            ShellKind::Powershell => find_real("pwsh.exe")
                .or_else(|| {
                    let root = std::env::var_os("SystemRoot")?;
                    let path = PathBuf::from(root)
                        .join("System32")
                        .join("WindowsPowerShell")
                        .join("v1.0")
                        .join("powershell.exe");
                    executable(&path).then_some(path)
                })
                .or_else(|| find_real("powershell.exe")),
            ShellKind::Cmd => windows_system("cmd.exe")
                .filter(|path| executable(path))
                .or_else(|| find("cmd.exe")),
            ShellKind::Zsh => find_real("zsh.exe"),
            ShellKind::Sh => find_real("sh.exe"),
        }
    }
    #[cfg(not(windows))]
    {
        let name = match kind {
            ShellKind::Bash => "bash",
            ShellKind::Zsh => "zsh",
            ShellKind::Sh => "sh",
            ShellKind::Powershell => "pwsh",
            ShellKind::Cmd => return None,
        };
        find(name).or_else(|| {
            let p = Path::new("/bin").join(name);
            executable(&p).then_some(p)
        })
    }
}
fn preferred() -> &'static [ShellKind] {
    #[cfg(windows)]
    {
        &[ShellKind::Bash, ShellKind::Powershell, ShellKind::Cmd]
    }
    #[cfg(target_os = "macos")]
    {
        &[ShellKind::Bash, ShellKind::Zsh, ShellKind::Sh]
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        &[ShellKind::Bash, ShellKind::Sh]
    }
}
pub fn select(request: &str) -> Result<SelectedShell> {
    let kinds: &[ShellKind] = match request {
        "auto" => preferred(),
        "bash" => &[ShellKind::Bash],
        "zsh" => &[ShellKind::Zsh],
        "sh" => &[ShellKind::Sh],
        "powershell" => &[ShellKind::Powershell],
        "cmd" => &[ShellKind::Cmd],
        _ => bail!("shell must be auto, bash, zsh, sh, powershell, or cmd"),
    };
    static CACHE: OnceLock<Mutex<HashMap<ShellKind, Option<PathBuf>>>> = OnceLock::new();
    let mut cache = CACHE
        .get_or_init(Default::default)
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if let Some(selected) = choose(kinds, |kind| {
        cache.entry(kind).or_insert_with(|| discover(kind)).clone()
    }) {
        return Ok(selected);
    }
    bail!("Requested shell '{request}' is unavailable")
}
fn choose(
    kinds: &[ShellKind],
    mut discover: impl FnMut(ShellKind) -> Option<PathBuf>,
) -> Option<SelectedShell> {
    kinds
        .iter()
        .find_map(|&kind| discover(kind).map(|executable| SelectedShell { kind, executable }))
}
#[cfg(windows)]
fn powershell_utf8_script(script: &str) -> String {
    // Emit UTF-8 regardless of the console code page so Unicode output
    // decodes; tolerate hosts without a console.
    format!(
        "try {{ [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) }} catch {{ }}\n$OutputEncoding = [System.Text.UTF8Encoding]::new($false)\n{script}"
    )
}

#[cfg(windows)]
fn encode_powershell_script(script: &str) -> String {
    use base64::Engine;
    let bytes: Vec<u8> = script.encode_utf16().flat_map(u16::to_le_bytes).collect();
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

impl SelectedShell {
    pub fn launch(&self, script: &str, load_config: bool, login: bool) -> LaunchSpec {
        let mut args = Vec::new();
        match self.kind {
            ShellKind::Bash => {
                if !load_config {
                    args.extend(["--noprofile".into(), "--norc".into()]);
                }
                if login {
                    args.push("-l".into());
                }
                args.extend(["-c".into(), script.into()]);
            }
            ShellKind::Zsh => {
                if !load_config {
                    args.push("-f".into());
                }
                if login {
                    args.push("-l".into());
                }
                args.extend(["-c".into(), script.into()]);
            }
            ShellKind::Sh => {
                if login {
                    args.push("-l".into());
                }
                args.extend(["-c".into(), script.into()]);
            }
            ShellKind::Powershell => {
                if !load_config {
                    args.push("-NoProfile".into());
                }
                args.push("-NonInteractive".into());
                #[cfg(windows)]
                {
                    // PowerShell reparses its command line with its own rules,
                    // so any script text containing quotes can be mangled as
                    // -Command. An encoded script is quote-proof and Unicode
                    // safe for both powershell.exe and pwsh.exe.
                    args.push("-EncodedCommand".into());
                    args.push(encode_powershell_script(&powershell_utf8_script(script)));
                }
                #[cfg(not(windows))]
                {
                    args.extend(["-Command".into(), script.into()]);
                }
            }
            ShellKind::Cmd => {
                args.extend(["/D".into(), "/V:OFF".into(), "/S".into(), "/C".into()]);
                #[cfg(windows)]
                {
                    // chcp 65001 makes cmd's internal commands emit UTF-8 so
                    // Unicode output decodes correctly; a console-less host
                    // keeps its code page and the error stays silenced. The
                    // script rides the command line verbatim inside one quote
                    // pair, which cmd /S strips positionally, so embedded
                    // quotes survive untouched. Delayed expansion starts off
                    // so ordinary scripts preserve literal exclamation marks.
                    args.push(format!("\"chcp 65001 >nul 2>&1 & {script}\""));
                }
                #[cfg(not(windows))]
                {
                    args.push(script.into());
                }
            }
        }
        LaunchSpec {
            executable: self.executable.clone(),
            args,
            // Cmd reparses its command line itself, so its script argument is
            // placed verbatim; every other shell consumes argv entries.
            verbatim: cfg!(windows) && self.kind == ShellKind::Cmd,
        }
    }
    /// AppContainer cannot write the host's private report file. Its backend
    /// captures output after termination, so emit a nonce-delimited trailer.
    #[cfg(windows)]
    pub fn wrap_cwd_trailer(&self, script: &str, marker: &str) -> String {
        match self.kind {
            ShellKind::Cmd => format!(
                r#"setlocal EnableDelayedExpansion & setlocal DisableDelayedExpansion & {script} & endlocal & set "__yeet_status=!errorlevel!" & echo. & echo {marker} & cd & exit /b !__yeet_status!"#
            ),
            ShellKind::Powershell => format!(
                "{script}\n; $__yeet_ok = $?; $__yeet_code = $LASTEXITCODE; [Console]::Out.WriteLine(); [Console]::Out.WriteLine('{marker}'); [Console]::Out.WriteLine((Get-Location).ProviderPath); if ($null -ne $__yeet_code) {{ exit $__yeet_code }} elseif (!$__yeet_ok) {{ exit 1 }}"
            ),
            ShellKind::Bash | ShellKind::Zsh | ShellKind::Sh => format!(
                "{script}\n__yeet_status=$?\nprintf '\n%s\n' '{marker}'\ncommand pwd -W\nexit $__yeet_status"
            ),
        }
    }
    pub fn wrap_cwd(&self, script: &str, path: &Path) -> Option<String> {
        let p = path.to_str()?;
        match self.kind {
            ShellKind::Bash | ShellKind::Zsh | ShellKind::Sh => {
                let pwd = if cfg!(windows) {
                    "command pwd -W"
                } else {
                    "pwd -P"
                };
                Some(format!(
                    "{script}\n__yeet_status=$?\nprintf '%s' \"$({pwd})\" > '{}'\nexit $__yeet_status",
                    p.replace('\'', "'\\''")
                ))
            }
            ShellKind::Powershell => Some(format!(
                "{script}\n; $__yeet_ok = $?; $__yeet_code = $LASTEXITCODE; [IO.File]::WriteAllText('{}', (Get-Location).ProviderPath); if ($null -ne $__yeet_code) {{ exit $__yeet_code }} elseif (!$__yeet_ok) {{ exit 1 }}",
                p.replace('\'', "''")
            )),
            // The report path is supplied via an environment variable rather
            // than interpolated into cmd syntax (where %, &, and quotes are
            // special). Enable delayed expansion only after the script, so
            // literal exclamation marks in user commands remain untouched.
            // ENDLOCAL restores the outer expansion mode without changing the
            // command's errorlevel.
            ShellKind::Cmd => Some(format!(
                r#"setlocal EnableDelayedExpansion & setlocal DisableDelayedExpansion & {script} & endlocal & set "__yeet_status=!errorlevel!" & cd > "%YEET_INTERNAL_CWD_REPORT%" & exit /b !__yeet_status!"#
            )),
        }
    }
}
```

#### `src/sandbox.rs`
```rust
//! Compatibility re-export for sandbox policy APIs now owned by Harness.
pub use crate::harness::sandbox::*;
```

#### `Harness/sandbox.rs`
```rust
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Component, Path, PathBuf},
};

use anyhow::{Context, Result, anyhow, bail};
use serde::{Deserialize, Serialize};

use crate::platform::{replace_file, set_private_directory, set_private_file};

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum SandboxMode {
    #[default]
    Sandboxed,
    Unlimited,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WorkspaceRead {
    None,
    All,
    Paths(BTreeSet<String>),
}

impl WorkspaceRead {
    pub fn allows(&self, path: &str) -> bool {
        match self {
            Self::None => false,
            Self::All => true,
            Self::Paths(paths) => paths
                .iter()
                .any(|root| path == root || path.starts_with(&format!("{root}/"))),
        }
    }

    pub fn restricted_to(&self, other: &Self) -> Self {
        match (self, other) {
            (Self::None, _) | (_, Self::None) => Self::None,
            (Self::All, rhs) => rhs.clone(),
            (lhs, Self::All) => lhs.clone(),
            (Self::Paths(lhs), Self::Paths(rhs)) => {
                let mut result = BTreeSet::new();
                for left in lhs {
                    for right in rhs {
                        if relative_contains(left, right) {
                            result.insert(right.clone());
                        } else if relative_contains(right, left) {
                            result.insert(left.clone());
                        }
                    }
                }
                if result.is_empty() {
                    Self::None
                } else {
                    Self::Paths(result)
                }
            }
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
pub struct NetworkEndpoint {
    pub host: String,
    pub port: Option<u16>,
}

impl NetworkEndpoint {
    pub fn new(host: &str, port: Option<u16>) -> Result<Self> {
        let host = host.to_ascii_lowercase();
        validate_host(&host)?;
        Ok(Self { host, port })
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SandboxLimits {
    pub wall_time_seconds: u64,
    pub max_stdout_bytes: usize,
    pub max_stderr_bytes: usize,
    pub max_memory_bytes: u64,
    pub max_processes: usize,
}

impl Default for SandboxLimits {
    fn default() -> Self {
        Self {
            // Foreground waits already yield to a job handle, so the sandbox
            // does not need a short deadline; builds and test suites run long.
            wall_time_seconds: 86_400,
            max_stdout_bytes: 1_048_576,
            max_stderr_bytes: 1_048_576,
            max_memory_bytes: 536_870_912,
            max_processes: 32,
        }
    }
}

impl SandboxLimits {
    /// The built-in limits before November 2026. Saved policies still holding
    /// exactly these were never tuned by the user, so they load as the current
    /// defaults instead of killing sandboxed commands after 30 seconds.
    fn legacy_default() -> Self {
        Self {
            wall_time_seconds: 30,
            ..Self::default()
        }
    }

    pub fn validate(&self) -> Result<()> {
        if !(1..=86_400).contains(&self.wall_time_seconds) {
            bail!("invalid wallTimeSeconds");
        }
        if !(1..=67_108_864).contains(&self.max_stdout_bytes) {
            bail!("invalid maxStdoutBytes");
        }
        if !(1..=67_108_864).contains(&self.max_stderr_bytes) {
            bail!("invalid maxStderrBytes");
        }
        if !(67_108_864..=34_359_738_368).contains(&self.max_memory_bytes) {
            bail!("invalid maxMemoryBytes");
        }
        if !(1..=1024).contains(&self.max_processes) {
            bail!("invalid maxProcesses");
        }
        Ok(())
    }

    pub fn restricted_to(&self, other: &Self) -> Self {
        Self {
            wall_time_seconds: self.wall_time_seconds.min(other.wall_time_seconds),
            max_stdout_bytes: self.max_stdout_bytes.min(other.max_stdout_bytes),
            max_stderr_bytes: self.max_stderr_bytes.min(other.max_stderr_bytes),
            max_memory_bytes: self.max_memory_bytes.min(other.max_memory_bytes),
            max_processes: self.max_processes.min(other.max_processes),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SandboxPolicy {
    pub mode: SandboxMode,
    pub auto_approve: bool,
    pub workspace_read: WorkspaceRead,
    pub workspace_writable: bool,
    pub scratch_writable: bool,
    pub network_allow: BTreeSet<NetworkEndpoint>,
    pub environment: BTreeMap<String, String>,
    pub secret_ids: BTreeSet<String>,
    pub limits: SandboxLimits,
    /// Command prefixes the user allowed to run outside the sandbox without
    /// asking, such as `["cargo", "build"]`.
    pub allowed_commands: BTreeSet<Vec<String>>,
}

impl Default for SandboxPolicy {
    fn default() -> Self {
        Self {
            mode: SandboxMode::Sandboxed,
            auto_approve: false,
            workspace_read: WorkspaceRead::None,
            workspace_writable: false,
            scratch_writable: true,
            network_allow: BTreeSet::new(),
            environment: BTreeMap::new(),
            secret_ids: BTreeSet::new(),
            limits: SandboxLimits::default(),
            allowed_commands: BTreeSet::new(),
        }
    }
}

impl SandboxPolicy {
    /// Unrestricted execution; used when no sandbox policy has been saved.
    pub fn unlimited() -> Self {
        Self {
            mode: SandboxMode::Unlimited,
            auto_approve: true,
            workspace_read: WorkspaceRead::All,
            ..Self::default()
        }
    }

    pub fn restricted_to(&self, other: &Self) -> Self {
        let network_allow = self
            .network_allow
            .iter()
            .filter_map(|lhs| {
                other.network_allow.iter().find_map(|rhs| {
                    if lhs.host != rhs.host {
                        return None;
                    }
                    match (lhs.port, rhs.port) {
                        (None, None) => Some(lhs.clone()),
                        (None, Some(_)) => Some(rhs.clone()),
                        (Some(_), None) => Some(lhs.clone()),
                        (Some(a), Some(b)) if a == b => Some(lhs.clone()),
                        _ => None,
                    }
                })
            })
            .collect();
        let environment = self
            .environment
            .iter()
            .filter(|(key, value)| other.environment.get(*key) == Some(*value))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
        Self {
            mode: if self.mode == SandboxMode::Unlimited && other.mode == SandboxMode::Unlimited {
                SandboxMode::Unlimited
            } else {
                SandboxMode::Sandboxed
            },
            auto_approve: self.auto_approve && other.auto_approve,
            workspace_read: self.workspace_read.restricted_to(&other.workspace_read),
            workspace_writable: self.workspace_writable && other.workspace_writable,
            scratch_writable: self.scratch_writable && other.scratch_writable,
            network_allow,
            environment,
            secret_ids: self
                .secret_ids
                .intersection(&other.secret_ids)
                .cloned()
                .collect(),
            limits: self.limits.restricted_to(&other.limits),
            allowed_commands: self
                .allowed_commands
                .intersection(&other.allowed_commands)
                .cloned()
                .collect(),
        }
    }

    pub fn normalize_network(&mut self) {
        let wildcards: BTreeSet<String> = self
            .network_allow
            .iter()
            .filter(|endpoint| endpoint.port.is_none())
            .map(|endpoint| endpoint.host.clone())
            .collect();
        self.network_allow
            .retain(|endpoint| endpoint.port.is_none() || !wildcards.contains(&endpoint.host));
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct PolicyDocument {
    version: u64,
    #[serde(default)]
    mode: SandboxMode,
    #[serde(default)]
    auto_approve: bool,
    workspace_read: WorkspaceReadDocument,
    scratch_writable: bool,
    network_allow: Vec<NetworkEndpointDocument>,
    environment: BTreeMap<String, String>,
    #[serde(rename = "secretIDs", alias = "secretIds")]
    secret_ids: Vec<String>,
    limits: SandboxLimits,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    allowed_commands: Vec<Vec<String>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct WorkspaceReadDocument {
    mode: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    paths: Option<Vec<String>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct NetworkEndpointDocument {
    host: String,
    port: Option<u16>,
}

impl TryFrom<PolicyDocument> for SandboxPolicy {
    type Error = anyhow::Error;
    fn try_from(document: PolicyDocument) -> Result<Self> {
        if document.version != 1 {
            bail!("Unsupported sandbox policy version: {}", document.version);
        }
        let workspace_read = match document.workspace_read.mode.as_str() {
            "none" => {
                if document.workspace_read.paths.is_some() {
                    bail!("workspaceRead.paths is only valid for paths mode");
                }
                WorkspaceRead::None
            }
            "all" => {
                if document.workspace_read.paths.is_some() {
                    bail!("workspaceRead.paths is only valid for paths mode");
                }
                WorkspaceRead::All
            }
            "paths" => {
                let paths = document
                    .workspace_read
                    .paths
                    .ok_or_else(|| anyhow!("workspaceRead.paths is required"))?;
                if paths.is_empty() {
                    bail!("workspaceRead.paths must contain at least one path");
                }
                let mut validated = BTreeSet::new();
                for path in paths {
                    validated.insert(validate_relative_path(&path)?);
                }
                WorkspaceRead::Paths(validated)
            }
            other => bail!("invalid workspaceRead.mode: {other}"),
        };
        let mut network_allow = BTreeSet::new();
        for endpoint in document.network_allow {
            network_allow.insert(NetworkEndpoint::new(&endpoint.host, endpoint.port)?);
        }
        validate_environment(&document.environment)?;
        for id in &document.secret_ids {
            validate_secret_id(id)?;
        }
        document.limits.validate()?;
        for rule in &document.allowed_commands {
            validate_command_rule(rule)?;
        }
        let limits = if document.limits == SandboxLimits::legacy_default() {
            SandboxLimits::default()
        } else {
            document.limits
        };
        let mut policy = Self {
            mode: document.mode,
            auto_approve: document.auto_approve,
            workspace_read,
            workspace_writable: false,
            scratch_writable: document.scratch_writable,
            network_allow,
            environment: document.environment,
            secret_ids: document.secret_ids.into_iter().collect(),
            limits,
            allowed_commands: document.allowed_commands.into_iter().collect(),
        };
        policy.normalize_network();
        Ok(policy)
    }
}

impl From<&SandboxPolicy> for PolicyDocument {
    fn from(policy: &SandboxPolicy) -> Self {
        let workspace_read = match &policy.workspace_read {
            WorkspaceRead::None => WorkspaceReadDocument {
                mode: "none".into(),
                paths: None,
            },
            WorkspaceRead::All => WorkspaceReadDocument {
                mode: "all".into(),
                paths: None,
            },
            WorkspaceRead::Paths(paths) if paths.is_empty() => WorkspaceReadDocument {
                mode: "none".into(),
                paths: None,
            },
            WorkspaceRead::Paths(paths) => WorkspaceReadDocument {
                mode: "paths".into(),
                paths: Some(paths.iter().cloned().collect()),
            },
        };
        Self {
            version: 1,
            mode: policy.mode,
            auto_approve: policy.auto_approve,
            workspace_read,
            scratch_writable: policy.scratch_writable,
            network_allow: policy
                .network_allow
                .iter()
                .map(|e| NetworkEndpointDocument {
                    host: e.host.clone(),
                    port: e.port,
                })
                .collect(),
            environment: policy.environment.clone(),
            secret_ids: policy.secret_ids.iter().cloned().collect(),
            limits: policy.limits.clone(),
            allowed_commands: policy.allowed_commands.iter().cloned().collect(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct SandboxStore {
    pub workspace_root: PathBuf,
}

impl SandboxStore {
    pub fn new(workspace_root: impl Into<PathBuf>) -> Result<Self> {
        let root = workspace_root.into();
        let root = root.canonicalize().with_context(|| {
            format!(
                "Sandbox workspace root is not a directory: {}",
                root.display()
            )
        })?;
        if !root.is_dir() {
            bail!(
                "Sandbox workspace root is not a directory: {}",
                root.display()
            );
        }
        Ok(Self {
            workspace_root: root,
        })
    }

    pub fn directory(&self) -> PathBuf {
        self.workspace_root.join(".yeet")
    }
    pub fn path(&self) -> PathBuf {
        self.directory().join("sandbox.json")
    }

    pub fn load(&self) -> Result<SandboxPolicy> {
        let directory = self.directory();
        if !directory.exists() {
            return Ok(SandboxPolicy::unlimited());
        }
        reject_symlink(&directory)?;
        let path = self.path();
        if !path.exists() {
            return Ok(SandboxPolicy::unlimited());
        }
        reject_symlink(&path)?;
        let data = fs::read(&path)?;
        let document: PolicyDocument = serde_json::from_slice(&data)
            .context("Invalid sandbox policy: document does not match version 1 schema")?;
        document.try_into()
    }

    pub fn save(&self, policy: &SandboxPolicy) -> Result<()> {
        policy.limits.validate()?;
        validate_environment(&policy.environment)?;
        for id in &policy.secret_ids {
            validate_secret_id(id)?;
        }
        for rule in &policy.allowed_commands {
            validate_command_rule(rule)?;
        }
        let directory = self.directory();
        if directory.exists() {
            reject_symlink(&directory)?;
        }
        fs::create_dir_all(&directory)?;
        set_private_directory(&directory)?;
        let path = self.path();
        if path.exists() {
            reject_symlink(&path)?;
        }
        let tmp = directory.join(format!(
            ".sandbox.json.{}.{}.tmp",
            std::process::id(),
            uuid::Uuid::new_v4()
        ));
        let mut data = serde_json::to_vec_pretty(&PolicyDocument::from(policy))?;
        data.push(b'\n');
        fs::write(&tmp, data)?;
        set_private_file(&tmp)?;
        replace_file(&tmp, &path)?;
        set_private_file(&path)?;
        Ok(())
    }

    pub fn reset(&self) -> Result<()> {
        let path = self.path();
        if path.exists() {
            reject_symlink(&path)?;
            fs::remove_file(path)?;
        }
        Ok(())
    }

    pub fn render(&self, policy: &SandboxPolicy) -> Result<String> {
        Ok(serde_json::to_string_pretty(&PolicyDocument::from(policy))?)
    }
}

pub fn validate_relative_path(value: &str) -> Result<String> {
    if value.is_empty()
        || value.len() > 4096
        || value.contains('\0')
        || value.contains('\\')
        || value.starts_with('/')
        || value.ends_with('/')
    {
        bail!("invalid workspace-relative path: {value}");
    }
    let path = Path::new(value);
    if path
        .components()
        .any(|component| !matches!(component, Component::Normal(_)))
    {
        bail!("invalid workspace-relative path: {value}");
    }
    Ok(value.to_owned())
}

/// The shape of an allowed command prefix: one to eight non-empty words.
pub fn validate_command_rule(rule: &[String]) -> Result<()> {
    if rule.is_empty() || rule.len() > 8 {
        bail!("An allowed command needs one to eight words");
    }
    if rule
        .iter()
        .any(|word| word.is_empty() || word.len() > 256 || word.contains(['\0', '\n', '\r']))
    {
        bail!("Allowed command words must be non-empty single-line text");
    }
    Ok(())
}

pub fn validate_environment(values: &BTreeMap<String, String>) -> Result<()> {
    for (key, value) in values {
        let mut bytes = key.bytes();
        let Some(first) = bytes.next() else {
            bail!("invalid environment key: {key}");
        };
        if !(first == b'_' || first.is_ascii_alphabetic())
            || !bytes.all(|byte| byte == b'_' || byte.is_ascii_alphanumeric())
        {
            bail!("invalid environment key: {key}");
        }
        if value.contains('\0') {
            bail!("invalid environment value for {key}");
        }
    }
    Ok(())
}

pub fn validate_secret_id(value: &str) -> Result<()> {
    if value.is_empty()
        || value.len() > 128
        || !value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_'))
    {
        bail!("invalid secret id: {value}");
    }
    Ok(())
}

fn validate_host(host: &str) -> Result<()> {
    if host.is_empty() || host.len() > 253 || host.starts_with('.') || host.ends_with('.') {
        bail!("invalid network host: {host}");
    }
    for label in host.split('.') {
        let bytes = label.as_bytes();
        if bytes.is_empty()
            || bytes.len() > 63
            || !bytes[0].is_ascii_alphanumeric()
            || !bytes[bytes.len() - 1].is_ascii_alphanumeric()
            || !bytes
                .iter()
                .all(|b| b.is_ascii_alphanumeric() || *b == b'-')
        {
            bail!("invalid network host: {host}");
        }
    }
    Ok(())
}

fn relative_contains(root: &str, path: &str) -> bool {
    path == root || path.starts_with(&format!("{root}/"))
}

fn reject_symlink(path: &Path) -> Result<()> {
    let metadata = fs::symlink_metadata(path)?;
    if metadata.file_type().is_symlink() {
        bail!("Refusing sandbox policy symlink: {}", path.display());
    }
    Ok(())
}
```

#### `src/edit.rs`
```rust
use std::{
    io::{BufRead, BufReader, BufWriter, Write},
    path::{Path, PathBuf},
    process::{ChildStdin, ChildStdout, Stdio},
};

use anyhow::{Context, Result, anyhow, bail};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use uuid::Uuid;

use crate::{
    core::{RuntimeEntry, runtime_command},
    platform::TrackedChild,
};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReadResult {
    pub path: String,
    pub snapshot: String,
    pub start_line: usize,
    pub end_line: usize,
    pub total_lines: usize,
    pub content: String,
    pub numbered: String,
    pub anchored: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchMatch {
    pub path: String,
    pub line: usize,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchResult {
    pub matches: Vec<SearchMatch>,
    pub files_scanned: usize,
    pub truncated: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkspaceEntry {
    pub path: String,
    pub kind: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ListFilesResult {
    pub entries: Vec<WorkspaceEntry>,
    pub truncated: bool,
    pub result_limit_reached: bool,
    pub depth_limited: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Diagnostic {
    pub path: String,
    pub severity: String,
    pub message: String,
    pub line: Option<usize>,
    pub column: Option<usize>,
    pub source: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileApplyResult {
    pub path: String,
    pub destination: Option<String>,
    pub operation: String,
    pub snapshot: Option<String>,
    pub revision: Option<String>,
    #[serde(default)]
    pub seen_ranges: Vec<SeenRange>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub match_modes: Vec<Value>,
    pub anchors: Option<String>,
    pub diff: Option<Value>,
    #[serde(default)]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SeenRange {
    pub start: usize,
    pub end: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApplyResult {
    pub files: Vec<FileApplyResult>,
    pub diagnostics: Vec<Diagnostic>,
    pub mutation_outcome: String,
    pub diagnostics_status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostics_error: Option<String>,
}

#[derive(Debug)]
pub struct EditFailure {
    pub code: String,
    pub mutation_outcome: String,
    pub message: String,
}

impl EditFailure {
    pub fn new(code: &str, mutation_outcome: &str, message: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            mutation_outcome: mutation_outcome.into(),
            message: message.into(),
        }
    }
}

impl std::fmt::Display for EditFailure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for EditFailure {}

pub struct EditClient {
    root: PathBuf,
    child: TrackedChild,
    stdin: BufWriter<ChildStdin>,
    stdout: BufReader<ChildStdout>,
    broken: bool,
    generation: u64,
}

impl EditClient {
    pub fn start(root: &Path) -> Result<Self> {
        let mut command = runtime_command(RuntimeEntry::EditDaemon)?;
        command
            .arg("--root")
            .arg(root)
            .arg("--allow-outside")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());
        crate::platform::configure_hidden_process_group(&mut command);
        let mut child = command
            .spawn()
            .context("failed to start Yeet edit daemon")?;
        let stdin = child
            .stdin
            .take()
            .context("edit daemon stdin unavailable")?;
        let stdout = child
            .stdout
            .take()
            .context("edit daemon stdout unavailable")?;
        let child = TrackedChild::new(child, "edit-daemon");
        let mut client = Self {
            root: root.to_path_buf(),
            child,
            stdin: BufWriter::new(stdin),
            stdout: BufReader::new(stdout),
            broken: false,
            generation: 0,
        };
        let _: Value = client.call("health", json!({}))?;
        Ok(client)
    }

    /// Replaces a dead or protocol-corrupted daemon without reusing its
    /// snapshot state. Callers must discard cached snapshots after recovery.
    fn restart(&mut self) -> Result<()> {
        // Terminate the old daemon before starting its replacement. The
        // transaction journal records the daemon PID, so leaving it alive
        // during startup could make recovery mistake a hung daemon for a
        // live transaction owner.
        let _ = self.child.kill();
        let _ = self.child.wait();
        let mut replacement = Self::start(&self.root)?;
        replacement.generation = self.generation.wrapping_add(1);
        let old = std::mem::replace(self, replacement);
        drop(old);
        Ok(())
    }

    fn ensure_healthy(&mut self) -> Result<()> {
        if self.broken {
            self.restart()
                .context("failed to restart the Yeet edit daemon")?;
        }
        Ok(())
    }

    pub fn is_broken(&self) -> bool {
        self.broken
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn read(
        &mut self,
        path: &str,
        start_line: Option<usize>,
        end_line: Option<usize>,
        unsafe_access: bool,
    ) -> Result<ReadResult> {
        let mut params = serde_json::Map::new();
        params.insert("path".into(), json!(path));
        if let Some(value) = start_line {
            params.insert("startLine".into(), json!(value));
        }
        if let Some(value) = end_line {
            params.insert("endLine".into(), json!(value));
        }
        if unsafe_access {
            params.insert("unsafe".into(), json!(true));
        }
        self.call_recoverable("read", Value::Object(params))
    }

    pub fn snapshot_text(&mut self, snapshot: &str) -> Result<String> {
        #[derive(Deserialize)]
        struct SnapshotTextResult {
            text: String,
        }
        let result: SnapshotTextResult =
            self.call("snapshotText", json!({ "snapshot": snapshot }))?;
        Ok(result.text)
    }

    pub fn limit_snapshot_coverage(
        &mut self,
        snapshot: &str,
        revision: &str,
        ranges: &[(usize, usize)],
    ) -> Result<()> {
        let ranges = ranges
            .iter()
            .map(|(start, end)| json!({"start": start, "end": end}))
            .collect::<Vec<_>>();
        let _: Value = self.call(
            "limitSnapshotCoverage",
            json!({"snapshot": snapshot, "revision": revision, "ranges": ranges}),
        )?;
        Ok(())
    }

    pub fn search(
        &mut self,
        query: &str,
        path: Option<&str>,
        max_results: usize,
        case_sensitive: bool,
        regex: bool,
    ) -> Result<SearchResult> {
        let mut params = serde_json::Map::new();
        params.insert("query".into(), json!(query));
        if let Some(path) = path {
            params.insert("path".into(), json!(path));
        }
        params.insert("maxResults".into(), json!(max_results));
        params.insert("caseSensitive".into(), json!(case_sensitive));
        params.insert("regex".into(), json!(regex));
        self.call_recoverable("search", Value::Object(params))
    }

    pub fn list_files(
        &mut self,
        path: Option<&str>,
        max_results: usize,
        max_depth: usize,
    ) -> Result<ListFilesResult> {
        let mut params = serde_json::Map::new();
        if let Some(path) = path {
            params.insert("path".into(), json!(path));
        }
        params.insert("maxResults".into(), json!(max_results));
        params.insert("maxDepth".into(), json!(max_depth));
        self.call_recoverable("listFiles", Value::Object(params))
    }

    pub fn apply(&mut self, request: &Value, unsafe_access: bool) -> Result<ApplyResult> {
        let mut request = request.clone();
        if unsafe_access {
            request
                .as_object_mut()
                .ok_or_else(|| anyhow!("apply request must be an object"))?
                .insert("unsafe".into(), json!(true));
        }
        self.ensure_healthy()?;
        self.call("apply", request).map_err(|error| {
            if error.downcast_ref::<EditFailure>().is_some() {
                error
            } else {
                // Never retry a request that may have reached the writer.
                EditFailure::new("edit_outcome_unknown", "unknown",
                    format!("Edit response was lost; inspect the affected files before retrying: {error}")).into()
            }
        })
    }

    pub fn call<T: DeserializeOwned>(&mut self, method: &str, params: Value) -> Result<T> {
        self.ensure_healthy()?;
        self.call_once(method, params)
    }

    fn call_recoverable<T: DeserializeOwned>(&mut self, method: &str, params: Value) -> Result<T> {
        self.ensure_healthy()?;
        match self.call_once(method, params.clone()) {
            Ok(value) => Ok(value),
            Err(_error) if self.broken => {
                self.restart()
                    .context("failed to restart the Yeet edit daemon after a transport failure")?;
                self.call_once(method, params)
                    .with_context(|| format!("edit daemon request {method} failed after restart"))
            }
            Err(error) => Err(error),
        }
    }

    fn call_once<T: DeserializeOwned>(&mut self, method: &str, params: Value) -> Result<T> {
        let id = Uuid::new_v4().to_string();
        if let Err(error) = serde_json::to_writer(
            &mut self.stdin,
            &json!({ "id": id, "method": method, "params": params }),
        ) {
            self.broken = true;
            return Err(error.into());
        }
        if let Err(error) = self.stdin.write_all(b"\n").and_then(|_| self.stdin.flush()) {
            self.broken = true;
            return Err(error.into());
        }
        let mut line = String::new();
        loop {
            line.clear();
            let count = match self.stdout.read_line(&mut line) {
                Ok(count) => count,
                Err(error) => {
                    self.broken = true;
                    return Err(error.into());
                }
            };
            if count == 0 {
                let status = match self.child.try_wait() {
                    Ok(status) => status
                        .map(|status| status.to_string())
                        .unwrap_or_else(|| "unknown".into()),
                    Err(error) => {
                        self.broken = true;
                        return Err(error.into());
                    }
                };
                self.broken = true;
                bail!("edit daemon closed stdout (status {status})");
            }
            if line.trim().is_empty() {
                continue;
            }
            let value: Value = match serde_json::from_str(&line) {
                Ok(value) => value,
                Err(error) => {
                    self.broken = true;
                    return Err(error).context("invalid edit daemon JSON");
                }
            };
            if value.get("id").and_then(Value::as_str) != Some(&id) {
                self.broken = true;
                bail!("edit daemon returned a response for an unexpected request");
            }
            if let Some(error) = value.get("error") {
                if method == "apply" {
                    return Err(EditFailure::new(
                        error
                            .get("code")
                            .and_then(Value::as_str)
                            .unwrap_or("edit_failed"),
                        error
                            .get("mutationOutcome")
                            .and_then(Value::as_str)
                            .unwrap_or("unknown"),
                        error
                            .get("message")
                            .and_then(Value::as_str)
                            .unwrap_or("edit daemon error"),
                    )
                    .into());
                }
                return Err(anyhow!(
                    "{}",
                    error
                        .get("message")
                        .and_then(Value::as_str)
                        .unwrap_or("edit daemon error")
                ));
            }
            return match serde_json::from_value(value.get("result").cloned().unwrap_or(Value::Null))
            {
                Ok(result) => Ok(result),
                Err(error) => {
                    self.broken = true;
                    Err(error).context("invalid edit daemon result")
                }
            };
        }
    }
}

impl Drop for EditClient {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
```

#### `src/web_search.rs`
```rust
use std::{
    env,
    fs::{self, OpenOptions},
    io::Read,
    net::{IpAddr, ToSocketAddrs},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use url::Url;
use uuid::Uuid;

use crate::{
    config::ConfigStore,
    core::BridgeClient,
    platform::{TrackedChild, configure_hidden_process_group},
    project_settings::{ProjectSettingsStore, ServiceBackend},
};

pub const CAPABILITY_ID: &str = "web-search";
const DEFAULT_URL: &str = "http://127.0.0.1:8888";
const STARTUP_TIMEOUT: Duration = Duration::from_secs(15);
const AGENT_REACH_OPERATION_TIMEOUT: Duration = Duration::from_secs(20);
const RESTART_BACKOFF: Duration = Duration::from_secs(3);
const MAX_SEARCH_LOG_BYTES: u64 = 8 * 1024 * 1024;
const AGENT_REACH_URL: &str = "https://github.com/Panniantong/agent-reach/archive/main.zip";
const EXA_MCP_URL: &str = "https://mcp.exa.ai/mcp";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WebSearchBackend {
    Auto,
    AgentReach,
    Searxng,
}

#[derive(Debug, Clone, Copy)]
pub struct WebSearchRequest<'a> {
    pub query: &'a str,
    pub max_results: usize,
    pub language: Option<&'a str>,
    pub category: Option<&'a str>,
    pub time_range: Option<&'a str>,
    pub safe_search: Option<u64>,
    pub page: Option<u64>,
    pub backend: WebSearchBackend,
}

impl WebSearchBackend {
    pub fn parse(value: Option<&str>) -> Result<Self> {
        match value.map(str::trim).filter(|value| !value.is_empty()) {
            None | Some("auto") => Ok(Self::Auto),
            Some("agent-reach") | Some("agent_reach") | Some("exa") => Ok(Self::AgentReach),
            Some("searxng") | Some("searx") => Ok(Self::Searxng),
            Some(value) => bail!(
                "unknown web search backend '{value}'; expected auto, agent-reach, or searxng"
            ),
        }
    }
}

#[derive(Debug)]
struct SearchPaths {
    root: PathBuf,
    source: PathBuf,
    venv: PathBuf,
    settings: PathBuf,
    log: PathBuf,
    agent_reach_venv: PathBuf,
    agent_reach_node: PathBuf,
    agent_reach_mcporter_config: PathBuf,
}

impl SearchPaths {
    fn discover() -> Self {
        let root = ConfigStore::default().directory.join("search");
        Self {
            source: root.join("searxng-src"),
            venv: root.join("venv"),
            settings: root.join("settings.yml"),
            log: root.join("searxng.log"),
            agent_reach_venv: root.join("agent-reach-venv"),
            agent_reach_node: root.join("agent-reach-node"),
            agent_reach_mcporter_config: root.join("agent-reach-mcporter.json"),
            root,
        }
    }

    fn python(&self) -> PathBuf {
        #[cfg(windows)]
        {
            self.venv.join("Scripts/python.exe")
        }
        #[cfg(not(windows))]
        {
            self.venv.join("bin/python")
        }
    }

    fn installed(&self) -> bool {
        self.python().is_file()
            && self.source.join("searx/webapp.py").is_file()
            && self.settings.is_file()
    }

    fn agent_reach_python(&self) -> PathBuf {
        #[cfg(windows)]
        {
            self.agent_reach_venv.join("Scripts/python.exe")
        }
        #[cfg(not(windows))]
        {
            self.agent_reach_venv.join("bin/python")
        }
    }

    fn agent_reach_cli(&self) -> PathBuf {
        #[cfg(windows)]
        {
            self.agent_reach_venv.join("Scripts/agent-reach.exe")
        }
        #[cfg(not(windows))]
        {
            self.agent_reach_venv.join("bin/agent-reach")
        }
    }

    fn managed_mcporter(&self) -> PathBuf {
        #[cfg(windows)]
        {
            self.agent_reach_node.join("node_modules/.bin/mcporter.cmd")
        }
        #[cfg(not(windows))]
        {
            self.agent_reach_node.join("node_modules/.bin/mcporter")
        }
    }

    fn agent_reach_installed(&self) -> bool {
        self.agent_reach_python().is_file()
            && self.agent_reach_cli().is_file()
            && self.managed_mcporter().is_file()
            && self.agent_reach_mcporter_config.is_file()
    }

    fn native_installed(&self) -> bool {
        self.root.join("native-exa.enabled").is_file()
    }
}

#[derive(Debug, Default)]
struct ProcessState {
    child: Option<TrackedChild>,
    base_url: Option<String>,
    restart_not_before: Option<Instant>,
}

#[derive(Debug)]
struct AgentReachInvocation {
    mcporter: PathBuf,
    config: Option<PathBuf>,
}

pub struct WebSearchClient {
    paths: SearchPaths,
    state: Mutex<ProcessState>,
    searxng_url: Mutex<Option<String>>,
    agent_failure: Mutex<Option<(Instant, String)>>,
    agent: ureq::Agent,
}

impl Default for WebSearchClient {
    fn default() -> Self {
        let agent = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(3))
            .timeout_read(Duration::from_secs(20))
            .timeout_write(Duration::from_secs(5))
            .redirects(0)
            .build();
        Self {
            paths: SearchPaths::discover(),
            state: Mutex::new(ProcessState::default()),
            searxng_url: Mutex::new(None),
            agent_failure: Mutex::new(None),
            agent,
        }
    }
}

impl WebSearchClient {
    pub fn set_searxng_url(&self, url: Option<String>) {
        if let Ok(mut current) = self.searxng_url.lock() {
            *current = url;
        }
    }

    pub fn read_url(&self, url: &str, max_chars: usize, cancel: &AtomicBool) -> Result<Value> {
        if cancel.load(Ordering::Acquire) {
            bail!("cancelled");
        }
        validate_public_http_url(url)?;
        let max_chars = max_chars.clamp(2_000, 48_000);
        if self.paths.native_installed() {
            return self.read_url_direct(url, max_chars, cancel);
        }
        match self.read_url_agent_reach(url, max_chars, cancel) {
            Ok(value) => Ok(value),
            Err(error) => {
                if cancel.load(Ordering::Acquire) {
                    bail!("cancelled");
                }
                let mut fallback = self.read_url_direct(url, max_chars, cancel)?;
                if let Some(object) = fallback.as_object_mut() {
                    object.insert("fallbackFrom".into(), json!("agent-reach/exa"));
                    object.insert(
                        "fallbackReason".into(),
                        json!(truncate_chars(&error.to_string(), 320)),
                    );
                }
                Ok(fallback)
            }
        }
    }

    fn read_url_direct(&self, url: &str, max_chars: usize, cancel: &AtomicBool) -> Result<Value> {
        let max_bytes = (max_chars.saturating_mul(4)).clamp(16_000, 256_000);
        let original = Url::parse(url).with_context(|| format!("invalid web source URL {url}"))?;
        let mut current = original.clone();
        let mut redirects = 0usize;
        let response = loop {
            ensure_public_url(&current)?;
            let result = self
                .agent
                .get(current.as_str())
                .set(
                    "User-Agent",
                    "Mozilla/5.0 (compatible; YeetResearch/0.1; +https://github.com/)",
                )
                .call();
            let response = match result {
                Ok(response) => response,
                Err(ureq::Error::Status(status, response)) if (300..400).contains(&status) => {
                    response
                }
                Err(error) => {
                    return Err(error)
                        .with_context(|| format!("failed to read web source {current}"));
                }
            };
            if !(300..400).contains(&response.status()) {
                break response;
            }
            if redirects >= 4 {
                bail!("web source redirected too many times");
            }
            let location = response
                .header("location")
                .ok_or_else(|| anyhow!("web source redirect omitted Location"))?;
            current = current
                .join(location)
                .with_context(|| format!("invalid redirect from {current}"))?;
            redirects += 1;
            if cancel.load(Ordering::Acquire) {
                bail!("cancelled");
            }
        };
        if cancel.load(Ordering::Acquire) {
            bail!("cancelled");
        }
        let status = response.status();
        let content_type = response
            .header("content-type")
            .unwrap_or("application/octet-stream")
            .to_ascii_lowercase();
        if !(content_type.starts_with("text/")
            || content_type.contains("json")
            || content_type.contains("xml")
            || content_type.contains("html"))
        {
            bail!(
                "web source has unsupported content type {content_type}; only textual pages can be read directly"
            );
        }
        let mut bytes = Vec::new();
        response
            .into_reader()
            .take((max_bytes + 1) as u64)
            .read_to_end(&mut bytes)
            .context("failed reading web source body")?;
        let byte_truncated = bytes.len() > max_bytes;
        bytes.truncate(max_bytes);
        let raw = String::from_utf8_lossy(&bytes);
        let text = if content_type.contains("html") {
            html_to_readable_text(&raw)
        } else {
            raw.into_owned()
        };
        let char_truncated = text.chars().count() > max_chars;
        let content = if char_truncated {
            text.chars().take(max_chars).collect::<String>()
        } else {
            text
        };
        Ok(json!({
            "url": original.as_str(),
            "finalUrl": current.as_str(),
            "source": "direct-http",
            "status": status,
            "contentType": content_type,
            "content": content,
            "truncated": byte_truncated || char_truncated,
        }))
    }

    pub fn search(&self, request: WebSearchRequest<'_>) -> Result<Value> {
        let cancel = AtomicBool::new(false);
        self.search_cancellable(request, &cancel)
    }

    pub fn search_cancellable(
        &self,
        request: WebSearchRequest<'_>,
        cancel: &AtomicBool,
    ) -> Result<Value> {
        let WebSearchRequest {
            query,
            max_results,
            language,
            category,
            time_range,
            safe_search,
            page,
            backend,
        } = request;
        if cancel.load(Ordering::Acquire) {
            bail!("cancelled");
        }
        let query = query.trim();
        if query.is_empty() {
            bail!("web_search requires a non-empty query");
        }

        let has_searxng_only_filters = language.is_some()
            || category.is_some()
            || time_range.is_some()
            || safe_search.is_some()
            || page.is_some_and(|page| page > 1);

        match backend {
            WebSearchBackend::AgentReach => {
                if has_searxng_only_filters {
                    bail!(
                        "agent-reach web search does not support language/category/timeRange/safeSearch/page filters; use backend=searxng or backend=auto"
                    );
                }
                self.search_agent_reach(query, max_results, cancel)
            }
            WebSearchBackend::Searxng => self.search_searxng(request, cancel),
            WebSearchBackend::Auto if has_searxng_only_filters => {
                self.search_searxng(request, cancel)
            }
            WebSearchBackend::Auto => match if self.paths.native_installed() {
                self.search_native_at(EXA_MCP_URL, query, max_results, cancel)
            } else {
                self.search_agent_reach(query, max_results, cancel)
            } {
                Ok(result) => Ok(result),
                Err(agent_reach_error) => {
                    if cancel.load(Ordering::Acquire) {
                        bail!("cancelled");
                    }
                    let mut fallback = match self.search_searxng(request, cancel) {
                        Ok(value) => value,
                        Err(_) if cancel.load(Ordering::Acquire) => bail!("cancelled"),
                        Err(error) => bail!(
                            "Web search failed: {agent_reach_error:#}; SearXNG fallback failed: {error:#}"
                        ),
                    };
                    if let Some(object) = fallback.as_object_mut() {
                        object.insert(
                            "fallbackFrom".into(),
                            json!(if self.paths.native_installed() {
                                "exa"
                            } else {
                                "agent-reach"
                            }),
                        );
                        object.insert(
                            "fallbackReason".into(),
                            json!(truncate_chars(&agent_reach_error.to_string(), 320)),
                        );
                    }
                    Ok(fallback)
                }
            },
        }
    }

    fn search_native_at(
        &self,
        endpoint: &str,
        query: &str,
        max_results: usize,
        cancel: &AtomicBool,
    ) -> Result<Value> {
        let agent = self.agent.clone();
        let endpoint = endpoint.to_owned();
        let query = query.to_owned();
        let max_results = max_results.clamp(1, 20);
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let result = (|| -> Result<Value> {
                let request = json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"web_search_exa","arguments":{"query":query,"numResults":max_results}}});
                let response = agent
                    .post(&endpoint)
                    .set("Content-Type", "application/json")
                    .set("Accept", "application/json, text/event-stream")
                    .set("MCP-Protocol-Version", "2025-03-26")
                    .send_string(&request.to_string())
                    .map_err(|error| anyhow!("Exa search request failed: {error}"))?;
                let mut body = String::new();
                response
                    .into_reader()
                    .take(2_000_001)
                    .read_to_string(&mut body)
                    .context("read Exa search response")?;
                if body.len() > 2_000_000 {
                    bail!("Exa search response exceeded the size limit");
                }
                let payload = if body.trim_start().starts_with('{') {
                    body.trim().to_owned()
                } else {
                    body.lines()
                        .filter_map(|line| line.strip_prefix("data:").map(str::trim_start))
                        .collect::<Vec<_>>()
                        .join("\n")
                };
                let value: Value =
                    serde_json::from_str(&payload).context("decode Exa MCP response")?;
                if let Some(error) = value.get("error") {
                    bail!("Exa search failed: {error}");
                }
                let result = value
                    .get("result")
                    .context("Exa MCP response missing result")?;
                if result.get("isError").and_then(Value::as_bool) == Some(true) {
                    bail!("Exa search failed: {result}");
                }
                let mut normalized =
                    normalize_agent_reach_output(&query, &result.to_string(), max_results)?;
                if let Some(object) = normalized.as_object_mut() {
                    object.insert("source".into(), json!("exa"));
                    if let Some(results) = object.get_mut("results").and_then(Value::as_array_mut) {
                        for result in results {
                            if let Some(entry) = result.as_object_mut() {
                                entry.insert("engines".into(), json!(["exa"]));
                            }
                        }
                    }
                }
                Ok(normalized)
            })();
            let _ = tx.send(result);
        });
        loop {
            if cancel.load(Ordering::Acquire) {
                bail!("cancelled");
            }
            match rx.recv_timeout(Duration::from_millis(20)) {
                Ok(result) => return result,
                Err(mpsc::RecvTimeoutError::Timeout) => continue,
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    bail!("Exa search worker stopped unexpectedly")
                }
            }
        }
    }

    fn search_searxng(&self, request: WebSearchRequest<'_>, cancel: &AtomicBool) -> Result<Value> {
        let WebSearchRequest {
            query,
            max_results,
            language,
            category,
            time_range,
            safe_search,
            page,
            ..
        } = request;
        let base_url = self.ensure_ready(cancel)?;
        let endpoint = format!("{}/search", base_url.trim_end_matches('/'));
        let agent = self.agent.clone();
        let query_owned = query.to_owned();
        let language = language.map(str::to_owned);
        let category = category.map(str::to_owned);
        let time_range = time_range.map(str::to_owned);
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let mut request = agent
                .get(&endpoint)
                .query("q", &query_owned)
                .query("format", "json");
            if let Some(language) = language.as_deref().filter(|value| !value.trim().is_empty()) {
                request = request.query("language", language);
            }
            if let Some(category) = category.as_deref().filter(|value| !value.trim().is_empty()) {
                request = request.query("categories", category);
            }
            if let Some(time_range) = time_range.as_deref() {
                request = request.query("time_range", time_range);
            }
            let safe_search_text = safe_search.map(|value| value.to_string());
            if let Some(value) = safe_search_text.as_deref() {
                request = request.query("safesearch", value);
            }
            let page_text = page.map(|value| value.to_string());
            if let Some(value) = page_text.as_deref() {
                request = request.query("pageno", value);
            }
            let result = (|| {
                let response = request
                    .call()
                    .map_err(|error| anyhow!("SearXNG search failed: {error}"))?;
                let body = response.into_string().context("read SearXNG response")?;
                let value: Value =
                    serde_json::from_str(&body).context("decode SearXNG JSON response")?;
                if !value.get("results").is_some_and(Value::is_array) {
                    bail!("SearXNG returned a response without a results array");
                }
                Ok(normalize_results(
                    &query_owned,
                    value,
                    max_results.clamp(1, 20),
                ))
            })();
            let _ = tx.send(result);
        });
        loop {
            if cancel.load(Ordering::Acquire) {
                bail!("cancelled");
            }
            match rx.recv_timeout(Duration::from_millis(20)) {
                Ok(result) => return result,
                Err(mpsc::RecvTimeoutError::Timeout) => continue,
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    bail!("SearXNG search worker stopped unexpectedly")
                }
            }
        }
    }

    fn search_agent_reach(
        &self,
        query: &str,
        max_results: usize,
        cancel: &AtomicBool,
    ) -> Result<Value> {
        let arguments = json!({
            "query": query,
            "numResults": max_results.clamp(1, 20),
        });
        let mut failure = loop {
            if cancel.load(Ordering::Acquire) {
                bail!("cancelled");
            }
            match self.agent_failure.try_lock() {
                Ok(guard) => break guard,
                Err(std::sync::TryLockError::WouldBlock) => {
                    thread::sleep(Duration::from_millis(20))
                }
                Err(std::sync::TryLockError::Poisoned(_)) => {
                    bail!("Agent-Reach state lock poisoned")
                }
            }
        };
        if let Some((until, error)) = failure.as_ref()
            && Instant::now() < *until
        {
            bail!("Agent-Reach is cooling down after a failed search: {error}");
        }
        let result = self
            .invoke_agent_reach("exa.web_search_exa", arguments, cancel, "search")
            .and_then(|stdout| {
                normalize_agent_reach_output(query, &stdout, max_results.clamp(1, 20))
            });
        match &result {
            Ok(_) => *failure = None,
            Err(error) if !cancel.load(Ordering::Acquire) => {
                *failure = Some((Instant::now() + RESTART_BACKOFF, error.to_string()))
            }
            Err(_) => {}
        }
        result
    }

    fn read_url_agent_reach(
        &self,
        url: &str,
        max_chars: usize,
        cancel: &AtomicBool,
    ) -> Result<Value> {
        let arguments = json!({
            "urls": [url],
            "maxCharacters": max_chars,
        });
        let stdout =
            self.invoke_agent_reach("exa.web_fetch_exa", arguments, cancel, "source fetch")?;
        let content = stdout.trim();
        if content.is_empty() {
            bail!("Agent-Reach Exa source fetch returned no content");
        }
        Ok(json!({
            "url": url,
            "source": "agent-reach/exa",
            "status": 200,
            "contentType": "text/markdown",
            "content": truncate_chars(content, max_chars),
            "truncated": content.chars().count() > max_chars,
        }))
    }

    fn invoke_agent_reach(
        &self,
        tool: &str,
        arguments: Value,
        cancel: &AtomicBool,
        operation: &str,
    ) -> Result<String> {
        let invocation = self.agent_reach_invocation().ok_or_else(|| {
            anyhow!(
                "Agent-Reach is not installed for Yeet. Run `yeet search install agent-reach`, or install agent-reach + mcporter on PATH."
            )
        })?;
        let mut command = Command::new(&invocation.mcporter);
        command
            .arg("call")
            .arg(tool)
            .arg("--args")
            .arg(arguments.to_string())
            .arg("--output")
            .arg("text")
            .arg("--no-oauth")
            .stdin(Stdio::null())
            .stderr(Stdio::piped())
            .stdout(Stdio::piped());
        if let Some(config) = invocation.config.as_ref() {
            command.env("MCPORTER_CONFIG", config);
        }
        configure_hidden_process_group(&mut command);
        let mut child = command
            .spawn()
            .with_context(|| format!("run Agent-Reach Exa {operation} through mcporter"))?;
        let mut stdout = child
            .stdout
            .take()
            .context("Agent-Reach stdout unavailable")?;
        let mut stderr = child
            .stderr
            .take()
            .context("Agent-Reach stderr unavailable")?;
        let mut child = TrackedChild::new(child, "agent-reach");
        let stdout_thread = thread::spawn(move || {
            let mut bytes = Vec::new();
            let _ = stdout.read_to_end(&mut bytes);
            bytes
        });
        let stderr_thread = thread::spawn(move || {
            let mut bytes = Vec::new();
            let _ = stderr.read_to_end(&mut bytes);
            bytes
        });
        let status = wait_for_agent_reach_child(
            &mut child,
            cancel,
            AGENT_REACH_OPERATION_TIMEOUT,
            operation,
        )?;
        let stdout = stdout_thread.join().unwrap_or_default();
        let stderr = stderr_thread.join().unwrap_or_default();
        if !status.success() {
            let stderr = String::from_utf8_lossy(&stderr).trim().to_owned();
            bail!(
                "Agent-Reach Exa {operation} failed with {}{}",
                status,
                if stderr.is_empty() {
                    String::new()
                } else {
                    format!(": {}", truncate_chars(&stderr, 500))
                }
            );
        }
        String::from_utf8(stdout).with_context(|| format!("decode Agent-Reach {operation} output"))
    }

    fn agent_reach_invocation(&self) -> Option<AgentReachInvocation> {
        if self.paths.agent_reach_installed() {
            return Some(AgentReachInvocation {
                mcporter: self.paths.managed_mcporter(),
                config: Some(self.paths.agent_reach_mcporter_config.clone()),
            });
        }
        if command_available("agent-reach") && command_available("mcporter") {
            return Some(AgentReachInvocation {
                mcporter: PathBuf::from("mcporter"),
                config: None,
            });
        }
        None
    }

    pub fn shutdown(&self) {
        let Ok(mut state) = self.state.lock() else {
            return;
        };
        if let Some(mut child) = state.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        state.base_url = None;
    }

    fn ensure_ready(&self, cancel: &AtomicBool) -> Result<String> {
        if cancel.load(Ordering::Acquire) {
            bail!("cancelled");
        }
        let configured = self
            .searxng_url
            .lock()
            .ok()
            .and_then(|url| url.clone())
            .or_else(|| {
                env::var("YEET_SEARXNG_URL")
                    .ok()
                    .filter(|url| !url.trim().is_empty())
            });
        if let Some(url) = configured {
            let url = url.trim_end_matches('/').to_owned();
            let parsed = Url::parse(&url).context("Invalid SearXNG endpoint")?;
            if !matches!(parsed.scheme(), "http" | "https")
                || parsed.host_str().is_none()
                || !parsed.username().is_empty()
                || parsed.password().is_some()
            {
                bail!("SearXNG endpoint must be an HTTP or HTTPS URL without credentials");
            }
            if self.probe(&url) {
                return Ok(url);
            }
            bail!("No SearXNG instance answered at {url}");
        }

        let mut state = self
            .state
            .lock()
            .map_err(|_| anyhow!("web search process lock poisoned"))?;
        if let Some(url) = state.base_url.clone() {
            if self.probe(&url) {
                return Ok(url);
            }
            if let Some(mut child) = state.child.take()
                && child.try_wait()?.is_none()
            {
                let _ = child.kill();
                let _ = child.wait();
            }
            state.base_url = None;
        }

        if self.probe(DEFAULT_URL) {
            state.base_url = Some(DEFAULT_URL.into());
            state.restart_not_before = None;
            return Ok(DEFAULT_URL.into());
        }
        if let Some(not_before) = state.restart_not_before
            && Instant::now() < not_before
        {
            bail!("managed SearXNG restart is cooling down after a failed startup");
        }
        if !self.paths.installed() {
            bail!(
                "SearXNG is not installed. Run `yeet search install searxng`, or set YEET_SEARXNG_URL to an existing instance."
            );
        }

        fs::create_dir_all(&self.paths.root)?;
        rotate_search_log(&self.paths.log)?;
        let stdout = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.paths.log)?;
        let stderr = stdout.try_clone()?;
        let mut command = Command::new(self.paths.python());
        command
            .arg("-m")
            .arg("searx.webapp")
            .current_dir(&self.paths.source)
            .env("SEARXNG_SETTINGS_PATH", &self.paths.settings)
            .env("SEARXNG_BIND_ADDRESS", "127.0.0.1")
            .env("SEARXNG_PORT", "8888")
            .env("SEARXNG_BASE_URL", format!("{DEFAULT_URL}/"))
            .stdin(Stdio::null())
            .stdout(Stdio::from(stdout))
            .stderr(Stdio::from(stderr));
        configure_hidden_process_group(&mut command);
        let child = command.spawn();
        let child = match child {
            Ok(child) => child,
            Err(error) => {
                state.restart_not_before = Some(Instant::now() + RESTART_BACKOFF);
                return Err(error).with_context(|| {
                    format!("start SearXNG with {}", self.paths.python().display())
                });
            }
        };
        let mut child = TrackedChild::new(child, "searxng");

        let started = Instant::now();
        while started.elapsed() < STARTUP_TIMEOUT {
            if cancel.load(Ordering::Acquire) {
                let _ = child.kill();
                let _ = child.wait();
                bail!("cancelled");
            }
            if self.probe(DEFAULT_URL) {
                state.base_url = Some(DEFAULT_URL.into());
                state.child = Some(child);
                state.restart_not_before = None;
                return Ok(DEFAULT_URL.into());
            }
            if let Some(status) = child.try_wait()? {
                state.restart_not_before = Some(Instant::now() + RESTART_BACKOFF);
                bail!(
                    "SearXNG exited during startup with {status}. See {}",
                    self.paths.log.display()
                );
            }
            thread::sleep(Duration::from_millis(125));
        }
        let _ = child.kill();
        let _ = child.wait();
        state.restart_not_before = Some(Instant::now() + RESTART_BACKOFF);
        bail!(
            "SearXNG did not become ready within {} seconds. See {}",
            STARTUP_TIMEOUT.as_secs(),
            self.paths.log.display()
        )
    }

    fn probe(&self, base_url: &str) -> bool {
        let url = format!("{}/config", base_url.trim_end_matches('/'));
        let Ok(response) = self.agent.get(&url).call() else {
            return false;
        };
        let Ok(body) = response.into_string() else {
            return false;
        };
        serde_json::from_str::<Value>(&body)
            .ok()
            .is_some_and(|value| value.get("engines").and_then(Value::as_array).is_some())
    }
}

fn rotate_search_log(path: &Path) -> Result<()> {
    if fs::metadata(path)
        .map(|metadata| metadata.len())
        .unwrap_or(0)
        <= MAX_SEARCH_LOG_BYTES
    {
        return Ok(());
    }
    let rotated = path.with_extension("log.1");
    let _ = fs::remove_file(&rotated);
    fs::rename(path, rotated)?;
    Ok(())
}

pub(crate) fn validate_public_http_url(url: &str) -> Result<()> {
    let parsed = Url::parse(url.trim()).context("web_read received an invalid URL")?;
    ensure_public_url(&parsed)
}

fn ensure_public_url(url: &Url) -> Result<()> {
    if !matches!(url.scheme(), "http" | "https") {
        bail!("web_read only accepts http:// or https:// URLs");
    }
    if !url.username().is_empty() || url.password().is_some() {
        bail!("web_read refuses URLs containing user credentials");
    }
    let host = url
        .host_str()
        .ok_or_else(|| anyhow!("web_read URL has no host"))?;
    if host.eq_ignore_ascii_case("localhost") || host.to_ascii_lowercase().ends_with(".localhost") {
        bail!("web_read refuses local or private network URLs");
    }
    if let Ok(ip) = host.parse::<IpAddr>() {
        if ip_is_non_public(ip) {
            bail!("web_read refuses local or private network URLs");
        }
        return Ok(());
    }
    let port = url
        .port_or_known_default()
        .ok_or_else(|| anyhow!("web_read URL has no usable port"))?;
    let addresses = (host, port)
        .to_socket_addrs()
        .with_context(|| format!("could not resolve web source host {host}"))?
        .collect::<Vec<_>>();
    if addresses.is_empty() || addresses.iter().any(|addr| ip_is_non_public(addr.ip())) {
        bail!("web_read refuses hosts that resolve to local or private network addresses");
    }
    Ok(())
}

fn ip_is_non_public(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => {
            let [a, b, c, _] = ip.octets();
            ip.is_private()
                || ip.is_loopback()
                || ip.is_link_local()
                || ip.is_unspecified()
                || ip.is_broadcast()
                || ip.is_multicast()
                || a == 0
                || (a == 100 && (64..=127).contains(&b))
                || (a == 192 && b == 0 && c == 0)
                || (a == 192 && b == 0 && c == 2)
                || (a == 198 && (b == 18 || b == 19))
                || (a == 198 && b == 51 && c == 100)
                || (a == 203 && b == 0 && c == 113)
                || a >= 240
        }
        IpAddr::V6(ip) => {
            let segments = ip.segments();
            ip.is_loopback()
                || ip.is_unspecified()
                || ip.is_multicast()
                || (segments[0] & 0xfe00) == 0xfc00
                || (segments[0] & 0xffc0) == 0xfe80
                || (segments[0] == 0x2001 && segments[1] == 0x0db8)
                || ip
                    .to_ipv4_mapped()
                    .is_some_and(|mapped| ip_is_non_public(IpAddr::V4(mapped)))
        }
    }
}

fn html_to_readable_text(html: &str) -> String {
    let mut output = String::with_capacity(html.len().min(64 * 1024));
    let mut in_tag = false;
    let mut tag = String::new();
    let mut hidden_depth = 0usize;
    for ch in html.chars() {
        if in_tag {
            if ch == '>' {
                let lowered = tag.trim().to_ascii_lowercase();
                let name = lowered
                    .trim_start_matches('/')
                    .split_whitespace()
                    .next()
                    .unwrap_or_default()
                    .trim_end_matches('/');
                if matches!(name, "script" | "style" | "noscript") {
                    if lowered.starts_with('/') {
                        hidden_depth = hidden_depth.saturating_sub(1);
                    } else if !lowered.ends_with('/') {
                        hidden_depth = hidden_depth.saturating_add(1);
                    }
                }
                if hidden_depth == 0
                    && matches!(
                        name,
                        "p" | "div"
                            | "br"
                            | "li"
                            | "section"
                            | "article"
                            | "header"
                            | "footer"
                            | "h1"
                            | "h2"
                            | "h3"
                            | "h4"
                            | "h5"
                            | "h6"
                            | "tr"
                    )
                {
                    output.push('\n');
                }
                tag.clear();
                in_tag = false;
            } else {
                tag.push(ch);
            }
            continue;
        }
        if ch == '<' {
            in_tag = true;
            continue;
        }
        if hidden_depth == 0 {
            output.push(ch);
        }
    }
    let decoded = output
        .replace("&nbsp;", " ")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'");
    let mut compact = String::new();
    let mut previous_blank = false;
    for line in decoded.lines() {
        let line = line.split_whitespace().collect::<Vec<_>>().join(" ");
        if line.is_empty() {
            if !previous_blank && !compact.is_empty() {
                compact.push('\n');
            }
            previous_blank = true;
            continue;
        }
        if !compact.is_empty() && !compact.ends_with('\n') {
            compact.push('\n');
        }
        compact.push_str(&line);
        previous_blank = false;
    }
    compact.trim().to_owned()
}

fn wait_for_agent_reach_child(
    child: &mut Child,
    cancel: &AtomicBool,
    timeout: Duration,
    operation: &str,
) -> Result<std::process::ExitStatus> {
    let started = Instant::now();
    loop {
        if cancel.load(Ordering::Acquire) {
            kill_child_group(child);
            let _ = child.wait();
            bail!("cancelled");
        }
        if let Some(status) = child.try_wait()? {
            return Ok(status);
        }
        if started.elapsed() >= timeout {
            kill_child_group(child);
            let _ = child.wait();
            bail!("Agent-Reach Exa {operation} timed out after {timeout:?}");
        }
        thread::sleep(Duration::from_millis(20));
    }
}

fn kill_child_group(child: &mut Child) {
    #[cfg(unix)]
    unsafe {
        let pid = child.id() as i32;
        if pid > 0 && libc::kill(-pid, libc::SIGKILL) == 0 {
            return;
        }
    }
    let _ = child.kill();
}

impl Drop for WebSearchClient {
    fn drop(&mut self) {
        self.shutdown();
    }
}

pub fn run_cli(args: &[String]) -> Result<String> {
    match args.first().map(String::as_str).unwrap_or("status") {
        "backend" => {
            let workspace = env::current_dir()?.canonicalize()?;
            let settings = ProjectSettingsStore::new(&workspace)?;
            let project = settings.load()?;
            match args.get(1).map(String::as_str) {
                None => Ok(format!(
                    "{}{}",
                    project.web.backend.as_str(),
                    if project.web.backend == ServiceBackend::Mcp {
                        format!(" {}", project.web.server)
                    } else {
                        String::new()
                    }
                )),
                Some(value) => {
                    if args.len() > 3 {
                        bail!("Usage: yeet search backend [builtin|mcp [SERVER]]");
                    }
                    let backend = ServiceBackend::parse(value)?;
                    settings.save_web_backend(backend, args.get(2).map(String::as_str))?;
                    let saved = settings.load()?;
                    Ok(format!(
                        "web backend={}{}",
                        saved.web.backend.as_str(),
                        if saved.web.backend == ServiceBackend::Mcp {
                            format!(" server={}", saved.web.server)
                        } else {
                            String::new()
                        }
                    ))
                }
            }
        }
        "install" => {
            let workspace = env::current_dir()?.canonicalize()?;
            let settings = ProjectSettingsStore::new(&workspace)?;
            if settings.load()?.web.backend == ServiceBackend::Mcp {
                bail!("yeet search install is only available with backend=builtin");
            }
            install(args.get(1).map(String::as_str).unwrap_or("all"))
        }
        "status" => {
            let workspace = env::current_dir()?.canonicalize()?;
            let settings = ProjectSettingsStore::new(&workspace)?;
            let project = settings.load()?;
            let value = web_search_status_for_workspace(&project.web, Some(&workspace));
            Ok(serde_json::to_string_pretty(&value)?)
        }
        "test" => {
            let workspace = env::current_dir()?.canonicalize()?;
            let project = ProjectSettingsStore::new(&workspace)?.load()?;
            test_web_search(&project.web, Some(&workspace))
        }
        "path" => Ok(SearchPaths::discover().root.display().to_string()),
        "remove" | "uninstall" => {
            let workspace = env::current_dir()?.canonicalize()?;
            let settings = ProjectSettingsStore::new(&workspace)?;
            if settings.load()?.web.backend == ServiceBackend::Mcp {
                bail!("yeet search remove is only available with backend=builtin");
            }
            remove(args.get(1).map(String::as_str).unwrap_or("all"))
        }
        _ => bail!(
            "Usage: yeet search [backend [builtin|mcp [SERVER]]|install [all|searxng|agent-reach]|status|test|path|remove [all|searxng|agent-reach]]"
        ),
    }
}

mod setup;
pub use setup::{
    Connectivity, ProviderHealth, SearchTestResult, SetupPlan, WebSearchStatus, install_web_search,
    missing_web_tools, repair_plan, setup_plan, test_web_search, web_search_status,
    web_search_status_for_workspace,
};

mod install;
mod normalize;
use install::*;
use normalize::*;
```

#### `src/web_search/install.rs`
```rust
use super::*;

pub(super) fn install(target: &str) -> Result<String> {
    match target {
        "all" | "native" => {
            let paths = SearchPaths::discover();
            fs::create_dir_all(&paths.root)?;
            fs::write(paths.root.join("native-exa.enabled"), b"1\n")?;
            Ok("Native Exa web search enabled. No additional dependencies are required; run `yeet search test` to check connectivity.".into())
        }
        "searxng" | "searx" => install_searxng(),
        "agent-reach" | "agent_reach" | "exa" => install_agent_reach(),
        value => bail!("unknown search install target '{value}'"),
    }
}

pub(super) fn install_searxng() -> Result<String> {
    let paths = SearchPaths::discover();
    fs::create_dir_all(&paths.root).with_context(|| format!("create {}", paths.root.display()))?;

    if paths.source.join(".git").is_dir() {
        run(
            Command::new("git")
                .arg("-C")
                .arg(&paths.source)
                .arg("pull")
                .arg("--ff-only"),
            "update SearXNG source",
        )?;
    } else {
        if paths.source.exists() {
            fs::remove_dir_all(&paths.source)?;
        }
        run(
            Command::new("git")
                .arg("clone")
                .arg("--depth")
                .arg("1")
                .arg("https://github.com/searxng/searxng.git")
                .arg(&paths.source),
            "clone SearXNG",
        )?;
    }

    if !paths.python().is_file() {
        let system_python = env::var_os("YEET_PYTHON")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("python3"));
        run(
            Command::new(system_python)
                .arg("-m")
                .arg("venv")
                .arg(&paths.venv),
            "create SearXNG virtual environment",
        )?;
    }

    let python = paths.python();
    run(
        Command::new(&python)
            .arg("-m")
            .arg("pip")
            .arg("install")
            .arg("--upgrade")
            .args([
                "pip",
                "setuptools",
                "wheel",
                "pyyaml",
                "msgspec",
                "typing-extensions",
                "pybind11",
            ]),
        "prepare SearXNG Python environment",
    )?;
    run(
        Command::new(&python)
            .arg("-m")
            .arg("pip")
            .arg("install")
            .arg("--use-pep517")
            .arg("--no-build-isolation")
            .arg("-e")
            .arg(&paths.source),
        "install SearXNG",
    )?;

    let secret = Uuid::new_v4().simple().to_string();
    let settings = format!(
        "use_default_settings: true\n\ngeneral:\n  debug: false\n  instance_name: \"Yeet Search\"\n\nsearch:\n  safe_search: 0\n  formats:\n    - html\n    - json\n\nserver:\n  secret_key: \"{secret}\"\n  bind_address: \"127.0.0.1\"\n  port: 8888\n  limiter: false\n  public_instance: false\n  image_proxy: false\n"
    );
    fs::write(&paths.settings, settings)?;
    Ok(format!(
        "SearXNG installed at {}. Web search is attached by default in new projects and starts lazily on the first search.",
        paths.root.display()
    ))
}

pub(super) fn install_agent_reach() -> Result<String> {
    let paths = SearchPaths::discover();
    fs::create_dir_all(&paths.root).with_context(|| format!("create {}", paths.root.display()))?;

    if !paths.agent_reach_python().is_file() {
        let system_python = env::var_os("YEET_PYTHON")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("python3"));
        run(
            Command::new(system_python)
                .arg("-m")
                .arg("venv")
                .arg(&paths.agent_reach_venv),
            "create Agent-Reach virtual environment",
        )?;
    }
    let python = paths.agent_reach_python();
    run(
        Command::new(&python)
            .arg("-m")
            .arg("pip")
            .arg("install")
            .arg("--upgrade")
            .arg("pip"),
        "prepare Agent-Reach Python environment",
    )?;
    run(
        Command::new(&python)
            .arg("-m")
            .arg("pip")
            .arg("install")
            .arg("--upgrade")
            .arg(AGENT_REACH_URL),
        "install Agent-Reach",
    )?;

    fs::create_dir_all(&paths.agent_reach_node)?;
    let npm = env::var_os("YEET_NPM")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("npm"));
    run(
        Command::new(npm)
            .arg("install")
            .arg("--prefix")
            .arg(&paths.agent_reach_node)
            .arg("mcporter"),
        "install Agent-Reach mcporter backend",
    )?;

    let config = json!({
        "mcpServers": {
            "exa": {
                "baseUrl": EXA_MCP_URL
            }
        }
    });
    fs::write(
        &paths.agent_reach_mcporter_config,
        serde_json::to_vec_pretty(&config)?,
    )?;

    Ok(format!(
        "Agent-Reach + Exa installed at {}. web_search now prefers Agent-Reach automatically and falls back to SearXNG.",
        paths.agent_reach_venv.display()
    ))
}

pub(super) fn remove(target: &str) -> Result<String> {
    let paths = SearchPaths::discover();
    let client = WebSearchClient::default();
    match target {
        "all" => {
            ensure_searxng_stopped(&client)?;
            if paths.root.exists() {
                fs::remove_dir_all(&paths.root)?;
            }
            Ok(format!(
                "Removed managed web search files from {}.",
                paths.root.display()
            ))
        }
        "searxng" | "searx" => {
            ensure_searxng_stopped(&client)?;
            for path in [&paths.source, &paths.venv] {
                if path.exists() {
                    fs::remove_dir_all(path)?;
                }
            }
            for path in [&paths.settings, &paths.log] {
                if path.exists() {
                    fs::remove_file(path)?;
                }
            }
            Ok("Removed managed SearXNG backend.".into())
        }
        "native" => {
            let marker = paths.root.join("native-exa.enabled");
            if marker.is_file() {
                fs::remove_file(marker)?;
            }
            Ok("Disabled native Exa web search.".into())
        }
        "agent-reach" | "agent_reach" | "exa" => {
            for path in [&paths.agent_reach_venv, &paths.agent_reach_node] {
                if path.exists() {
                    fs::remove_dir_all(path)?;
                }
            }
            if paths.agent_reach_mcporter_config.exists() {
                fs::remove_file(&paths.agent_reach_mcporter_config)?;
            }
            Ok("Removed managed Agent-Reach backend.".into())
        }
        value => bail!("unknown search remove target '{value}'"),
    }
}

pub(super) fn ensure_searxng_stopped(client: &WebSearchClient) -> Result<()> {
    if env::var_os("YEET_SEARXNG_URL").is_none() && client.probe(DEFAULT_URL) {
        bail!(
            "A SearXNG instance is still running at {DEFAULT_URL}. Close the Yeet process that owns it before removing the managed installation."
        );
    }
    Ok(())
}

pub(super) fn run(command: &mut Command, purpose: &str) -> Result<()> {
    configure_hidden_process_group(command);
    let mut child = command.spawn().with_context(|| purpose.to_owned())?;
    let deadline = Instant::now() + Duration::from_secs(180);
    loop {
        if let Some(status) = child.try_wait().with_context(|| purpose.to_owned())? {
            return if status.success() {
                Ok(())
            } else {
                Err(anyhow!("{purpose} failed with {status}"))
            };
        }
        if Instant::now() >= deadline {
            kill_child_group(&mut child);
            let _ = child.wait();
            bail!(
                "{purpose} timed out after 180 seconds; check your network connection and try again"
            );
        }
        thread::sleep(Duration::from_millis(100));
    }
}

pub(super) fn command_available(name: &str) -> bool {
    let path = Path::new(name);
    if path.components().count() > 1 {
        return path.is_file();
    }
    let Some(search_path) = env::var_os("PATH") else {
        return false;
    };
    for directory in env::split_paths(&search_path) {
        if directory.join(name).is_file() {
            return true;
        }
        #[cfg(windows)]
        for extension in ["exe", "cmd", "bat"] {
            if directory.join(format!("{name}.{extension}")).is_file() {
                return true;
            }
        }
    }
    false
}
```

#### `src/web_search/normalize.rs`
```rust
use super::*;

pub(super) fn normalize_agent_reach_output(
    query: &str,
    output: &str,
    max_results: usize,
) -> Result<Value> {
    let output = output.trim();
    if output.is_empty() {
        bail!("Agent-Reach Exa search returned no output");
    }

    let mut results = Vec::new();
    let mut text_blocks = Vec::new();
    if let Ok(value) = serde_json::from_str::<Value>(output) {
        collect_agent_reach_results(&value, &mut results, max_results);
        collect_agent_reach_text(&value, &mut text_blocks);
    } else {
        text_blocks.push(output.to_owned());
    }

    for text in &text_blocks {
        if results.len() >= max_results {
            break;
        }
        if let Ok(value) = serde_json::from_str::<Value>(text) {
            collect_agent_reach_results(&value, &mut results, max_results);
        }
        collect_agent_reach_text_results(text, &mut results, max_results);
    }

    results.retain(|entry| {
        entry
            .get("url")
            .and_then(Value::as_str)
            .is_some_and(|url| url.starts_with("http://") || url.starts_with("https://"))
    });
    let mut seen = std::collections::HashSet::new();
    results.retain(|entry| {
        entry
            .get("url")
            .and_then(Value::as_str)
            .is_some_and(|url| seen.insert(url.to_owned()))
    });
    results.truncate(max_results);

    let answers = if results.is_empty() {
        let context = text_blocks
            .iter()
            .map(String::as_str)
            .collect::<Vec<_>>()
            .join("\n\n");
        if context.trim().is_empty() {
            Vec::new()
        } else {
            vec![json!(truncate_chars(&context, 12_000))]
        }
    } else {
        Vec::new()
    };

    if results.is_empty() && answers.is_empty() {
        bail!("Agent-Reach Exa search returned no usable search evidence");
    }
    Ok(sparsify_search_evidence(json!({
        "query": query,
        "source": "agent-reach/exa",
        "numberOfResults": results.len(),
        "results": results,
        "answers": answers,
        "suggestions": [],
        "corrections": [],
    })))
}

pub(super) fn collect_agent_reach_results(
    value: &Value,
    results: &mut Vec<Value>,
    max_results: usize,
) {
    if results.len() >= max_results {
        return;
    }
    match value {
        Value::Array(values) => {
            for value in values {
                collect_agent_reach_results(value, results, max_results);
                if results.len() >= max_results {
                    break;
                }
            }
        }
        Value::Object(object) => {
            if let Some(url) = object.get("url").and_then(Value::as_str)
                && (url.starts_with("http://") || url.starts_with("https://"))
            {
                let snippet = object
                    .get("snippet")
                    .or_else(|| object.get("summary"))
                    .or_else(|| object.get("text"))
                    .and_then(Value::as_str)
                    .map(|value| truncate_chars(&strip_markup(value), 420))
                    .or_else(|| {
                        object
                            .get("highlights")
                            .and_then(Value::as_array)
                            .and_then(|values| values.iter().find_map(Value::as_str))
                            .map(|value| truncate_chars(&strip_markup(value), 420))
                    })
                    .unwrap_or_default();
                results.push(json!({
                    "title": object.get("title").and_then(Value::as_str).unwrap_or(url),
                    "url": url,
                    "snippet": snippet,
                    "publishedAt": object.get("publishedDate").or_else(|| object.get("publishedAt")).cloned().unwrap_or(Value::Null),
                    "category": Value::Null,
                    "engines": ["agent-reach", "exa"],
                    "score": object.get("score").cloned().unwrap_or(Value::Null),
                }));
                if results.len() >= max_results {
                    return;
                }
            }
            for value in object.values() {
                collect_agent_reach_results(value, results, max_results);
                if results.len() >= max_results {
                    break;
                }
            }
        }
        _ => {}
    }
}

pub(super) fn collect_agent_reach_text(value: &Value, text_blocks: &mut Vec<String>) {
    match value {
        Value::Array(values) => {
            for value in values {
                collect_agent_reach_text(value, text_blocks);
            }
        }
        Value::Object(object) => {
            if object.get("type").and_then(Value::as_str) == Some("text")
                && let Some(text) = object.get("text").and_then(Value::as_str)
                && !text.trim().is_empty()
            {
                text_blocks.push(text.to_owned());
            }
            for value in object.values() {
                collect_agent_reach_text(value, text_blocks);
            }
        }
        _ => {}
    }
}

pub(super) fn collect_agent_reach_text_results(
    text: &str,
    results: &mut Vec<Value>,
    max_results: usize,
) {
    for block in text.split("\n---\n") {
        if results.len() >= max_results {
            return;
        }
        let mut title: Option<String> = None;
        let mut url: Option<String> = None;
        let mut published_at: Option<String> = None;
        let mut snippet_lines = Vec::new();
        let mut in_content = false;

        for raw_line in block.lines() {
            let line = raw_line.trim().trim_start_matches(['-', '*', '#', ' ']);
            if title.is_none()
                && let Some(value) = strip_field(line, "Title:")
            {
                title = Some(value.to_owned());
                continue;
            }
            if url.is_none()
                && let Some(value) = strip_field(line, "URL:").or_else(|| strip_field(line, "Url:"))
            {
                url = Some(value.trim_matches(['<', '>']).to_owned());
                continue;
            }
            if published_at.is_none()
                && let Some(value) =
                    strip_field(line, "Published Date:").or_else(|| strip_field(line, "Published:"))
            {
                if value != "N/A" {
                    published_at = Some(value.to_owned());
                }
                continue;
            }
            if line == "Highlights:" || line == "Text:" || line == "Summary:" {
                in_content = true;
                continue;
            }
            if let Some(value) =
                strip_field(line, "Text:").or_else(|| strip_field(line, "Summary:"))
            {
                in_content = true;
                snippet_lines.push(value.to_owned());
                continue;
            }
            if in_content && !line.is_empty() && line != "..." {
                snippet_lines.push(line.to_owned());
            }
        }

        let Some(url) = url else {
            continue;
        };
        if !url.starts_with("http://") && !url.starts_with("https://") {
            continue;
        }
        let title = title.unwrap_or_else(|| url.clone());
        results.push(json!({
            "title": title,
            "url": url,
            "snippet": truncate_chars(&strip_markup(&snippet_lines.join(" ")), 420),
            "publishedAt": published_at.map(Value::String).unwrap_or(Value::Null),
            "category": Value::Null,
            "engines": ["agent-reach", "exa"],
            "score": Value::Null,
        }));
    }
}

pub(super) fn strip_field<'a>(line: &'a str, field: &str) -> Option<&'a str> {
    line.strip_prefix(field)
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

pub(super) fn normalize_results(query: &str, value: Value, max_results: usize) -> Value {
    let results = value.get("results").and_then(Value::as_array).map(|values| {
        values.iter().take(max_results).map(|entry| {
            let engines = entry.get("engines").cloned().or_else(|| entry.get("engine").and_then(Value::as_str).map(|engine| json!([engine]))).unwrap_or_else(|| json!([]));
            json!({
                "title": entry.get("title").and_then(Value::as_str).unwrap_or_default(),
                "url": entry.get("url").and_then(Value::as_str).unwrap_or_default(),
                "snippet": truncate_chars(&strip_markup(entry.get("content").and_then(Value::as_str).unwrap_or_default()), 420),
                "publishedAt": entry.get("publishedDate").or_else(|| entry.get("published_at")).cloned().unwrap_or(Value::Null),
                "category": entry.get("category").cloned().unwrap_or(Value::Null),
                "engines": engines,
                "score": entry.get("score").cloned().unwrap_or(Value::Null),
            })
        }).collect::<Vec<_>>()
    }).unwrap_or_default();
    sparsify_search_evidence(json!({
        "query": query,
        "source": "searxng",
        "numberOfResults": value.get("number_of_results").cloned().unwrap_or_else(|| json!(results.len())),
        "results": results,
        "answers": value.get("answers").cloned().unwrap_or_else(|| json!([])),
        "suggestions": value.get("suggestions").cloned().unwrap_or_else(|| json!([])),
        "corrections": value.get("corrections").cloned().unwrap_or_else(|| json!([])),
    }))
}

pub(super) fn sparsify_search_evidence(mut value: Value) -> Value {
    let Some(object) = value.as_object_mut() else {
        return value;
    };
    for key in ["answers", "suggestions", "corrections"] {
        if object
            .get(key)
            .and_then(Value::as_array)
            .is_some_and(Vec::is_empty)
        {
            object.remove(key);
        }
    }
    if let Some(results) = object.get_mut("results").and_then(Value::as_array_mut) {
        for result in results {
            let Some(result) = result.as_object_mut() else {
                continue;
            };
            for key in ["publishedAt", "category", "score"] {
                if result.get(key).is_some_and(Value::is_null) {
                    result.remove(key);
                }
            }
            if result
                .get("engines")
                .and_then(Value::as_array)
                .is_some_and(Vec::is_empty)
            {
                result.remove("engines");
            }
        }
    }
    value
}

pub(super) fn truncate_chars(input: &str, limit: usize) -> String {
    if input.chars().count() <= limit {
        return input.to_owned();
    }
    input
        .chars()
        .take(limit.saturating_sub(1))
        .collect::<String>()
        + "…"
}

pub(super) fn strip_markup(input: &str) -> String {
    let mut output = String::with_capacity(input.len());
    let mut in_tag = false;
    for ch in input.chars() {
        match ch {
            '<' => in_tag = true,
            '>' => in_tag = false,
            _ if !in_tag => output.push(ch),
            _ => {}
        }
    }
    output
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}
```

#### `src/web_search/setup.rs`
```rust
//! Web Search health, setup planning, and provider connection tests.

use super::*;

/// A provider's installation and connectivity are deliberately separate: a
/// detected executable or a responding configuration endpoint is not a search test.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProviderHealth {
    pub installed: Option<bool>,
    pub connectivity: Connectivity,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Connectivity {
    Unknown,
    Connected,
    Unavailable,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebSearchStatus {
    pub backend: ServiceBackend,
    pub server: String,
    pub selected_provider: Option<String>,
    pub fallback_available: Option<bool>,
    #[serde(default)]
    pub native: Option<ProviderHealth>,
    pub agent_reach: ProviderHealth,
    pub searxng: ProviderHealth,
    pub searxng_url: String,
    pub mcp: Option<ProviderHealth>,
    pub path: PathBuf,
}

/// Inspect local installations and configured connections without installing or
/// starting a provider. Connectivity is only known where it was actually checked.
pub fn web_search_status(
    settings: &crate::project_settings::WebBackendSettings,
) -> WebSearchStatus {
    web_search_status_for_workspace(settings, None)
}

pub fn web_search_status_for_workspace(
    settings: &crate::project_settings::WebBackendSettings,
    workspace: Option<&Path>,
) -> WebSearchStatus {
    let paths = SearchPaths::discover();
    let client = WebSearchClient::default();
    let url = settings
        .searxng_url
        .clone()
        .or_else(|| env::var("YEET_SEARXNG_URL").ok())
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| DEFAULT_URL.into());
    let running = client.probe(&url);
    let agent_installed = client.agent_reach_invocation().is_some();
    let searx_installed = paths.installed();
    let native_installed = paths.native_installed();
    let mcp = if settings.backend == ServiceBackend::Mcp {
        let result = start_search_bridge(workspace).and_then(|bridge| {
            let result = bridge.list_mcp_tools(Some(&settings.server));
            bridge.shutdown();
            let tools = result?;
            let missing = missing_web_tools(tools.iter().map(|tool| tool.name.as_str()));
            if !missing.is_empty() {
                bail!(
                    "MCP server is missing required tools: {}",
                    missing.join(", ")
                );
            }
            Ok(())
        });
        Some(ProviderHealth {
            installed: None,
            connectivity: if result.is_ok() {
                Connectivity::Connected
            } else {
                Connectivity::Unavailable
            },
            error: result.err().map(|e| format!("{e:#}")),
        })
    } else {
        None
    };
    WebSearchStatus {
        backend: settings.backend,
        server: settings.server.clone(),
        selected_provider: if settings.backend == ServiceBackend::Mcp {
            Some("mcp".into())
        } else if settings.backend == ServiceBackend::Builtin && native_installed {
            Some("exa".into())
        } else if settings.backend == ServiceBackend::AgentReach
            || (settings.backend == ServiceBackend::Builtin && agent_installed)
        {
            Some("agent-reach".into())
        } else if settings.backend == ServiceBackend::Searxng || running || searx_installed {
            Some("searxng".into())
        } else {
            None
        },
        fallback_available: if settings.backend != ServiceBackend::Builtin {
            Some(false)
        } else if running || searx_installed {
            None
        } else {
            Some(false)
        },
        native: Some(ProviderHealth {
            installed: Some(native_installed),
            connectivity: Connectivity::Unknown,
            error: (!native_installed)
                .then(|| "Run yeet install web to enable native search.".into()),
        }),
        agent_reach: ProviderHealth {
            installed: Some(agent_installed),
            connectivity: Connectivity::Unknown,
            error: if agent_installed {
                None
            } else {
                Some("Install Agent-Reach or configure another search provider.".into())
            },
        },
        searxng: ProviderHealth {
            installed: Some(searx_installed),
            connectivity: if running {
                Connectivity::Connected
            } else {
                Connectivity::Unavailable
            },
            error: if running {
                None
            } else if searx_installed {
                Some("SearXNG is installed but not running; it will start on demand.".into())
            } else {
                Some("No SearXNG instance responded; install it or configure an endpoint.".into())
            },
        },
        searxng_url: url,
        mcp,
        path: paths.root,
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchTestResult {
    pub success: bool,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SetupPlan {
    pub install: Option<String>,
    pub missing_dependencies: Vec<String>,
    pub message: String,
}

/// Plan setup without modifying the system or contacting an installer.
pub fn setup_plan(
    settings: &crate::project_settings::WebBackendSettings,
    workspace: Option<&Path>,
) -> SetupPlan {
    setup_plan_inner(settings, workspace, false)
}

pub fn repair_plan(
    settings: &crate::project_settings::WebBackendSettings,
    workspace: Option<&Path>,
) -> SetupPlan {
    setup_plan_inner(settings, workspace, true)
}

fn setup_plan_inner(
    settings: &crate::project_settings::WebBackendSettings,
    workspace: Option<&Path>,
    repair: bool,
) -> SetupPlan {
    let status = web_search_status_for_workspace(settings, workspace);
    if settings.backend == ServiceBackend::Mcp {
        return SetupPlan {
            install: None,
            missing_dependencies: vec![],
            message: "Test the selected MCP server; Yeet does not install MCP servers.".into(),
        };
    }
    if repair && settings.searxng_url.is_some() && settings.backend == ServiceBackend::Searxng {
        return SetupPlan { install: None, missing_dependencies: vec![], message: "The configured SearXNG endpoint failed. Check the endpoint and its JSON search configuration.".into() };
    }
    if !repair
        && match settings.backend {
            ServiceBackend::AgentReach => status.agent_reach.installed == Some(true),
            ServiceBackend::Searxng => {
                status.searxng.installed == Some(true)
                    || status.searxng.connectivity == Connectivity::Connected
            }
            ServiceBackend::Builtin => {
                status.native.as_ref().and_then(|value| value.installed) == Some(true)
                    || status.agent_reach.installed == Some(true)
                    || status.searxng.installed == Some(true)
                    || status.searxng.connectivity == Connectivity::Connected
            }
            ServiceBackend::Mcp => false,
        }
    {
        return SetupPlan {
            install: None,
            missing_dependencies: vec![],
            message: "An existing provider was detected. Test its connection.".into(),
        };
    }
    let target = if settings.backend == ServiceBackend::Builtin {
        "native"
    } else if settings.backend == ServiceBackend::Searxng {
        "searxng"
    } else {
        "agent-reach"
    };
    let mut missing = Vec::new();
    let python = env::var("YEET_PYTHON").unwrap_or_else(|_| "python3".into());
    if target != "native" && !command_available(&python) {
        missing.push("Python 3".into());
    }
    if target == "agent-reach" {
        let npm = env::var("YEET_NPM").unwrap_or_else(|_| "npm".into());
        if !command_available("node") {
            missing.push("Node.js".into());
        }
        if !command_available(&npm) {
            missing.push("npm".into());
        }
    } else if target == "searxng" && !command_available("git") {
        missing.push("Git".into());
    }
    SetupPlan {
        install: Some(target.into()),
        missing_dependencies: missing,
        message: format!(
            "Install {target} using the existing Yeet installer, then run a search test."
        ),
    }
}

pub fn missing_web_tools<'a>(names: impl IntoIterator<Item = &'a str>) -> Vec<&'static str> {
    let names = names.into_iter().collect::<Vec<_>>();
    ["web_search", "web_read"]
        .into_iter()
        .filter(|name| !names.contains(name))
        .collect()
}

fn start_search_bridge(workspace: Option<&Path>) -> Result<BridgeClient> {
    match workspace {
        Some(path) => BridgeClient::start_for_workspace(path),
        None => BridgeClient::start(),
    }
}

/// Run a real search with the configured provider. No installation is performed.
pub fn test_web_search(
    settings: &crate::project_settings::WebBackendSettings,
    workspace: Option<&Path>,
) -> Result<String> {
    if settings.backend == ServiceBackend::Mcp {
        let bridge = start_search_bridge(workspace)?;
        let result = (|| {
            let tools = bridge.list_mcp_tools(Some(&settings.server))?;
            let missing = missing_web_tools(tools.iter().map(|tool| tool.name.as_str()));
            if !missing.is_empty() {
                bail!(
                    "MCP server {} is missing {}",
                    settings.server,
                    missing.join(", ")
                );
            }
            let args = json!({"query":"Yeet web search connection test", "maxResults":1})
                .as_object()
                .unwrap()
                .clone();
            let value = bridge.call_mcp_tool(&settings.server, "web_search", &args)?;
            if value.get("isError").and_then(Value::as_bool) == Some(true) {
                bail!("MCP search test failed: {value}");
            }
            if value
                .get("content")
                .and_then(Value::as_array)
                .is_none_or(|content| content.is_empty())
                && value.get("structuredContent").is_none()
            {
                bail!("MCP search test returned no content");
            }
            Ok(format!(
                "MCP server {} answered the search test.",
                settings.server
            ))
        })();
        bridge.shutdown();
        return result;
    }
    let client = WebSearchClient::default();
    client.set_searxng_url(settings.searxng_url.clone());
    let backend = match settings.backend {
        ServiceBackend::AgentReach => WebSearchBackend::AgentReach,
        ServiceBackend::Searxng => WebSearchBackend::Searxng,
        _ => WebSearchBackend::Auto,
    };
    let result = client.search(WebSearchRequest {
        query: "Yeet web search connection test",
        max_results: 1,
        language: None,
        category: None,
        time_range: None,
        safe_search: None,
        page: None,
        backend,
    })?;
    Ok(format!(
        "Search test succeeded using {}{}.",
        result
            .get("source")
            .and_then(Value::as_str)
            .unwrap_or("the configured provider"),
        result
            .get("fallbackReason")
            .and_then(Value::as_str)
            .map(|s| format!(" (fallback: {s})"))
            .unwrap_or_default()
    ))
}

/// Invoke the CLI's installer after the caller has obtained user approval.
pub fn install_web_search(target: &str) -> Result<String> {
    install(target)
}
```

#### `src/mcp_server.rs`
```rust
use std::{
    collections::HashMap,
    io::{BufRead, Write},
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

#[cfg(unix)]
use std::sync::mpsc;

use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::{
    config::ConfigStore,
    core::{BridgeEvent, McpServerConfiguration, ToolCall, ToolDefinition},
    permission::PermissionBroker,
    project_settings::ProjectSettingsStore,
    session_store::SessionStore,
    tools::{BridgeHandle, ToolRegistry, direct_mcp_tool_definitions},
    workers::WorkerRegistry,
};

mod attachments;
mod auth;
mod daemon;
mod http;
mod trace;

pub fn run_cli(args: &[String]) -> Result<String> {
    daemon::run_cli(args)
}

const MODERN_PROTOCOL_VERSION: &str = "2026-07-28";
const LEGACY_PROTOCOL_VERSIONS: &[&str] = &["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

fn protocol_version_supported(version: &str) -> bool {
    version == MODERN_PROTOCOL_VERSION || LEGACY_PROTOCOL_VERSIONS.contains(&version)
}

fn supported_protocol_versions() -> Vec<&'static str> {
    std::iter::once(MODERN_PROTOCOL_VERSION)
        .chain(LEGACY_PROTOCOL_VERSIONS.iter().copied())
        .collect()
}
const TOOL_LIST_TTL_MS: u64 = 1_000;
const MAX_MCP_JSON_NESTING: usize = 64;
#[cfg(unix)]
const STDIO_ORPHAN_STARTUP_GRACE: Duration = Duration::from_secs(3);

pub fn serve_stdio(args: &[String]) -> Result<()> {
    let launch_workspace = current_workspace()?;
    let (workspace, restrict_workspace) = parse_workspace_options(args, &launch_workspace)?;
    let default_workspace = workspace.unwrap_or_else(|| launch_workspace.clone());
    let stdin = std::io::stdin();
    let stdout = std::io::stdout();
    let mut server =
        McpServer::new_with_workspace_restriction(default_workspace, restrict_workspace);
    let result = serve_stdio_guarded(&mut server, stdin, stdout);
    if result.as_ref().is_err_and(is_stdio_disconnect) {
        return Ok(());
    }
    result
}

#[cfg(unix)]
fn serve_stdio_guarded(
    server: &mut McpServer,
    stdin: std::io::Stdin,
    stdout: std::io::Stdout,
) -> Result<()> {
    enum ReadEvent {
        Line(String),
        Eof,
        Error(std::io::Error),
    }

    let launch_parent = unsafe { libc::getppid() };
    let started = std::time::Instant::now();
    let mut saw_input = false;
    let (sender, receiver) = mpsc::channel();
    thread::Builder::new()
        .name("yeet-mcp-stdio-reader".into())
        .spawn(move || {
            let mut reader = stdin.lock();
            loop {
                let mut line = String::new();
                match reader.read_line(&mut line) {
                    Ok(0) => {
                        let _ = sender.send(ReadEvent::Eof);
                        return;
                    }
                    Ok(_) => {
                        if sender.send(ReadEvent::Line(line)).is_err() {
                            return;
                        }
                    }
                    Err(error) => {
                        let _ = sender.send(ReadEvent::Error(error));
                        return;
                    }
                }
            }
        })?;

    let mut writer = stdout.lock();
    loop {
        match receiver.recv_timeout(Duration::from_secs(1)) {
            Ok(ReadEvent::Line(line)) => {
                saw_input = true;
                handle_io_line(server, &mut writer, &line)?;
            }
            Ok(ReadEvent::Eof) => return Ok(()),
            Ok(ReadEvent::Error(error)) => return Err(error.into()),
            Err(mpsc::RecvTimeoutError::Timeout) => {
                let current_parent = unsafe { libc::getppid() };
                if stdio_parent_is_gone(launch_parent, current_parent, saw_input, started.elapsed())
                {
                    return Ok(());
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => return Ok(()),
        }
    }
}

#[cfg(unix)]
fn stdio_parent_is_gone(
    launch_parent: libc::pid_t,
    current_parent: libc::pid_t,
    saw_input: bool,
    elapsed: Duration,
) -> bool {
    (launch_parent > 1 && current_parent != launch_parent)
        || (launch_parent == 1 && !saw_input && elapsed >= STDIO_ORPHAN_STARTUP_GRACE)
}

#[cfg(not(unix))]
fn serve_stdio_guarded(
    server: &mut McpServer,
    stdin: std::io::Stdin,
    stdout: std::io::Stdout,
) -> Result<()> {
    serve_io(server, stdin.lock(), stdout.lock())
}

pub fn print_stdio_config(args: &[String]) -> Result<()> {
    let launch_workspace = current_workspace()?;
    let (workspace, restrict_workspace) = parse_workspace_options(args, &launch_workspace)?;
    let executable = std::env::current_exe().context("locate Yeet executable")?;
    let mut command_args = vec![json!("mcpserver"), json!("stdio")];
    if let Some(workspace) = workspace {
        command_args.push(json!("--workspace"));
        command_args.push(json!(workspace));
    }
    if restrict_workspace {
        command_args.push(json!("--restrict-workspace"));
    }
    println!(
        "{}",
        serde_json::to_string_pretty(&json!({
            "command": executable,
            "args": command_args,
        }))?
    );
    Ok(())
}

pub(super) fn current_workspace() -> Result<PathBuf> {
    let path = std::env::current_dir()?;
    path.canonicalize()
        .with_context(|| format!("resolve current workspace {}", path.display()))
}

fn parse_workspace_options(args: &[String], base: &Path) -> Result<(Option<PathBuf>, bool)> {
    let mut workspace = None;
    let mut restrict_workspace = false;
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--workspace" => {
                index += 1;
                let value = args
                    .get(index)
                    .ok_or_else(|| anyhow!("--workspace requires a path"))?;
                if workspace.is_some() {
                    bail!("workspace was specified more than once");
                }
                workspace = Some(resolve_workspace_path(base, value)?);
            }
            "--restrict-workspace" => {
                if restrict_workspace {
                    bail!("--restrict-workspace was specified more than once");
                }
                restrict_workspace = true;
            }
            value if !value.starts_with('-') && workspace.is_none() => {
                workspace = Some(resolve_workspace_path(base, value)?);
            }
            value => bail!("unknown MCP server option: {value}"),
        }
        index += 1;
    }
    Ok((workspace, restrict_workspace))
}

pub(super) fn resolve_workspace_path(base: &Path, value: &str) -> Result<PathBuf> {
    let path = match value {
        "~" => dirs::home_dir().ok_or_else(|| anyhow!("home directory is unavailable"))?,
        value if value.starts_with("~/") || value.starts_with("~\\") => {
            let home = dirs::home_dir().ok_or_else(|| anyhow!("home directory is unavailable"))?;
            home.join(&value[2..])
        }
        value => PathBuf::from(value),
    };
    let path = if path.is_absolute() {
        path
    } else {
        base.join(path)
    };
    let path = path
        .canonicalize()
        .with_context(|| format!("resolve MCP workspace {}", path.display()))?;
    if !path.is_dir() {
        bail!("MCP workspace is not a directory: {}", path.display());
    }
    Ok(path)
}

#[cfg(any(test, not(unix)))]
#[allow(dead_code)] // Used by non-Unix stdio serving; Unix test builds compile it without calling it.
fn serve_io<R: BufRead, W: Write>(
    server: &mut McpServer,
    mut reader: R,
    mut writer: W,
) -> Result<()> {
    let mut line = String::new();
    loop {
        line.clear();
        if reader.read_line(&mut line)? == 0 {
            return Ok(());
        }
        handle_io_line(server, &mut writer, &line)?;
    }
}

fn handle_io_line(server: &mut McpServer, writer: &mut impl Write, line: &str) -> Result<()> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return Ok(());
    }
    let request = match serde_json::from_str::<Value>(trimmed) {
        Ok(value) => value,
        Err(error) => {
            write_json(
                writer,
                &jsonrpc_error(Value::Null, -32700, format!("Parse error: {error}")),
            )?;
            return Ok(());
        }
    };
    if !mcp_json_nesting_within_limit(&request) {
        let id = request
            .as_object()
            .and_then(|object| object.get("id"))
            .cloned()
            .unwrap_or(Value::Null);
        write_json(
            writer,
            &jsonrpc_error(
                id,
                -32600,
                format!("MCP request nesting exceeds {MAX_MCP_JSON_NESTING} levels"),
            ),
        )?;
        return Ok(());
    }
    if let Some(response) = server.handle_payload(request) {
        write_json(writer, &response)?;
    }
    Ok(())
}

pub(super) fn mcp_json_nesting_within_limit(value: &Value) -> bool {
    let mut pending = vec![(value, 0_usize)];
    while let Some((value, depth)) = pending.pop() {
        match value {
            Value::Array(items) => {
                if depth >= MAX_MCP_JSON_NESTING && !items.is_empty() {
                    return false;
                }
                pending.extend(items.iter().map(|item| (item, depth + 1)));
            }
            Value::Object(object) => {
                if depth >= MAX_MCP_JSON_NESTING && !object.is_empty() {
                    return false;
                }
                pending.extend(object.values().map(|item| (item, depth + 1)));
            }
            _ => {}
        }
    }
    true
}

fn is_stdio_disconnect(error: &anyhow::Error) -> bool {
    fn is_disconnect_kind(kind: std::io::ErrorKind) -> bool {
        matches!(
            kind,
            std::io::ErrorKind::BrokenPipe
                | std::io::ErrorKind::ConnectionReset
                | std::io::ErrorKind::ConnectionAborted
        )
    }

    error.chain().any(|cause| {
        cause
            .downcast_ref::<std::io::Error>()
            .is_some_and(|io| is_disconnect_kind(io.kind()))
            || cause
                .downcast_ref::<serde_json::Error>()
                .and_then(serde_json::Error::io_error_kind)
                .is_some_and(is_disconnect_kind)
    })
}

fn write_json(writer: &mut impl Write, value: &Value) -> Result<()> {
    serde_json::to_writer(&mut *writer, value)?;
    writer.write_all(b"\n")?;
    writer.flush()?;
    Ok(())
}

struct WorkspaceRuntime {
    registry: ToolRegistry,
    bridge: BridgeHandle,
    config: ConfigStore,
    project_settings: ProjectSettingsStore,
    permission_was_denied: Arc<AtomicBool>,
}

impl WorkspaceRuntime {
    fn new(
        workspace: PathBuf,
        bridge: BridgeHandle,
        hard_access_root: Option<PathBuf>,
    ) -> Result<Self> {
        let config = ConfigStore::default();
        config.ensure()?;
        let project_settings = ProjectSettingsStore::new(&workspace)?;
        project_settings.ensure()?;
        let project = project_settings.load()?;

        let permission = PermissionBroker::default();
        let permission_for_notify = permission.clone();
        let permission_was_denied = Arc::new(AtomicBool::new(false));
        let denied_for_notify = permission_was_denied.clone();
        permission.set_notifier(Arc::new(move || {
            if permission_for_notify.pending_shell().is_some() {
                denied_for_notify.store(true, Ordering::Release);
                let _ = permission_for_notify.resolve_shell(false);
            }
            if permission_for_notify.pending_native_app().is_some() {
                denied_for_notify.store(true, Ordering::Release);
                let _ = permission_for_notify.resolve_native_app(false);
            }
        }));

        let workers = WorkerRegistry::new(Vec::new())?;
        let mut registry =
            ToolRegistry::new_with_bridge_handle(bridge.clone(), workspace, workers, permission)?;
        registry.set_hard_access_root(hard_access_root)?;
        registry.set_artifacts_enabled(false);
        registry.set_disabled_capabilities(project.capabilities.disabled.clone());
        registry.configure_web_backend(project.web.backend, project.web.server.clone());
        let sessions = SessionStore::new(&config.directory);
        sessions.prepare()?;
        registry.set_session_runtime(sessions, None);

        Ok(Self {
            registry,
            bridge,
            config,
            project_settings,
            permission_was_denied,
        })
    }

    fn refresh_project_settings(&mut self) -> Result<()> {
        let project = self.project_settings.load()?;
        self.registry
            .set_disabled_capabilities(project.capabilities.disabled);
        self.registry
            .configure_web_backend(project.web.backend, project.web.server);
        Ok(())
    }

    fn execute(&mut self, name: &str, arguments: Map<String, Value>) -> Result<String> {
        self.refresh_project_settings()?;
        self.permission_was_denied.store(false, Ordering::Release);
        let model = self.config.model()?.unwrap_or_default();
        let cancel = AtomicBool::new(false);
        let call = ToolCall {
            id: Uuid::new_v4().to_string(),
            name: name.to_owned(),
            arguments: Value::Object(arguments),
        };
        let stop_bridge_events = Arc::new(AtomicBool::new(false));
        let bridge_event_worker = if matches!(name, "computer_use" | "computer_use_reset") {
            let bridge = self.bridge.client()?;
            let stop = stop_bridge_events.clone();
            Some(thread::spawn(move || {
                while !stop.load(Ordering::Acquire) {
                    match bridge.try_recv_event() {
                        Some(BridgeEvent::NativeAppApprovalRequest(request)) => {
                            // A direct MCP computer_use invocation is itself the
                            // authorization boundary for native UI access. The
                            // headless MCP server cannot present Yeet's TUI
                            // approval dialog, so approve only native-app
                            // requests emitted while an explicit computer_use
                            // tool call is active. Unsolicited bridge requests
                            // are never serviced by this worker.
                            let _ =
                                bridge.send_native_app_approval_decision(&request.request_id, true);
                        }
                        Some(BridgeEvent::Closed) => break,
                        None => thread::sleep(Duration::from_millis(10)),
                    }
                }
            }))
        } else {
            None
        };
        // Direct MCP has no reliable knowledge of the client's current
        // model-visible context. Never carry duplicate-suppression coverage across
        // independent MCP calls; dependent safety/source state is retained separately.
        self.registry.reset_direct_mcp_visibility();
        let result = self.registry.execute(&call, &model, &cancel);
        stop_bridge_events.store(true, Ordering::Release);
        if let Some(worker) = bridge_event_worker {
            let _ = worker.join();
        }
        match result {
            Ok(output) => Ok(output),
            Err(error) if self.permission_was_denied.load(Ordering::Acquire) => bail!(
                "Yeet direct MCP tools cannot open an interactive approval prompt. Allow this operation through the workspace sandbox policy (autoApprove or unlimited) and retry. Original error: {error}"
            ),
            Err(error) => Err(error),
        }
    }
}

#[derive(Debug, Clone)]
struct AttachedToolTarget {
    server: String,
    tool: String,
}

pub(super) struct McpServer {
    default_workspace: PathBuf,
    restrict_workspace: bool,
    bridge: BridgeHandle,
    workspaces: HashMap<PathBuf, WorkspaceRuntime>,
    attachments: Arc<attachments::AttachmentRegistry>,
    attachment_generation: Option<u64>,
    attached_servers: HashMap<String, McpServerConfiguration>,
    attached_tools: HashMap<String, AttachedToolTarget>,
    attached_definitions: Vec<Value>,
}

impl McpServer {
    fn has_running_shell_jobs(&self) -> bool {
        self.workspaces
            .values()
            .any(|workspace| workspace.registry.has_running_shell_jobs())
    }
    #[cfg(test)]
    pub(super) fn new(default_workspace: PathBuf) -> Self {
        Self::new_with_workspace_restriction(default_workspace, false)
    }

    pub(super) fn new_with_workspace_restriction(
        default_workspace: PathBuf,
        restrict_workspace: bool,
    ) -> Self {
        Self::new_with_attachments(default_workspace, restrict_workspace, attachments::global())
    }

    fn new_with_attachments(
        default_workspace: PathBuf,
        restrict_workspace: bool,
        attachments: Arc<attachments::AttachmentRegistry>,
    ) -> Self {
        Self {
            default_workspace,
            restrict_workspace,
            bridge: BridgeHandle::lazy(),
            workspaces: HashMap::new(),
            attachments,
            attachment_generation: None,
            attached_servers: HashMap::new(),
            attached_tools: HashMap::new(),
            attached_definitions: Vec::new(),
        }
    }

    pub(super) fn handle_payload(&mut self, request: Value) -> Option<Value> {
        if let Value::Array(items) = request {
            let responses = items
                .into_iter()
                .filter_map(|item| self.handle(item))
                .collect::<Vec<_>>();
            return (!responses.is_empty()).then_some(Value::Array(responses));
        }
        self.handle(request)
    }

    fn runtime(&mut self, workspace: PathBuf) -> Result<&mut WorkspaceRuntime> {
        if !self.workspaces.contains_key(&workspace) {
            let hard_access_root = self
                .restrict_workspace
                .then(|| self.default_workspace.clone());
            let runtime =
                WorkspaceRuntime::new(workspace.clone(), self.bridge.clone(), hard_access_root)?;
            self.workspaces.insert(workspace.clone(), runtime);
        }
        Ok(self
            .workspaces
            .get_mut(&workspace)
            .expect("workspace runtime initialized"))
    }

    pub(super) fn handle(&mut self, request: Value) -> Option<Value> {
        let object = match request.as_object() {
            Some(value) if value.get("jsonrpc").and_then(Value::as_str) == Some("2.0") => value,
            _ => return Some(jsonrpc_error(Value::Null, -32600, "Invalid Request")),
        };
        let id = object.get("id").cloned();
        let method = match object.get("method").and_then(Value::as_str) {
            Some(value) => value,
            None => return id.map(|id| jsonrpc_error(id, -32600, "Invalid Request")),
        };
        id.as_ref()?;
        let id = id.unwrap_or(Value::Null);
        let requested_protocol = request_protocol(object.get("params"));
        if method != "initialize"
            && method != "server/discover"
            && requested_protocol.is_some_and(|version| !protocol_version_supported(version))
        {
            return Some(unsupported_protocol_error(
                id,
                requested_protocol.unwrap_or_default(),
            ));
        }
        let modern =
            method == "server/discover" || requested_protocol == Some(MODERN_PROTOCOL_VERSION);
        let result = match method {
            "server/discover" => Ok(discover_result()),
            "initialize" => Ok(initialize_result(object.get("params"))),
            "ping" if !modern => Ok(json!({})),
            "tools/list" => self.tools_list_result(modern),
            "tools/call" => self.call_tool(object.get("params"), modern),
            _ => {
                return Some(jsonrpc_error(
                    id,
                    -32601,
                    format!("Method not found: {method}"),
                ));
            }
        };
        Some(match result {
            Ok(result) => json!({"jsonrpc":"2.0","id":id,"result":result}),
            Err(error) => jsonrpc_error(id, -32602, error.to_string()),
        })
    }

    fn call_tool(&mut self, params: Option<&Value>, modern: bool) -> Result<Value> {
        let params = params
            .and_then(Value::as_object)
            .ok_or_else(|| anyhow!("tools/call params must be an object"))?;
        let name = params
            .get("name")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow!("tools/call requires a tool name"))?;
        let is_direct = direct_mcp_tool_definitions()
            .iter()
            .any(|tool| tool.name == name);
        let mut arguments = match params.get("arguments") {
            None | Some(Value::Null) => Map::new(),
            Some(Value::Object(value)) => value.clone(),
            Some(_) => return Ok(tool_error("tool arguments must be an object", None, modern)),
        };
        if !is_direct {
            self.sync_attached_tools()?;
            let Some(target) = self.attached_tools.get(name).cloned() else {
                return Ok(tool_error(
                    format!("unknown Yeet or attached MCP tool: {name}"),
                    None,
                    modern,
                ));
            };
            let result = self.bridge.client().and_then(|bridge| {
                bridge.call_external_mcp_tool(&target.server, &target.tool, &arguments)
            });
            return Ok(match result {
                Ok(mut result) => {
                    if modern {
                        modernize_result(&mut result);
                    }
                    result
                }
                Err(error) => tool_error(
                    format!(
                        "attached MCP tool {}/{} failed: {error}",
                        target.server, target.tool
                    ),
                    None,
                    modern,
                ),
            });
        }
        let workspace = match self.workspace_from_arguments(&mut arguments) {
            Ok(workspace) => workspace,
            Err(error) => return Ok(tool_error(error.to_string(), None, modern)),
        };
        let workspace_text = workspace.display().to_string();
        if name == "read_file" && arguments.contains_key("requests") {
            return Ok(tool_error(
                "read_file accepts exactly one file per MCP call; use path with an optional line range",
                Some(&workspace_text),
                modern,
            ));
        }
        let mut execution_name = name.to_owned();
        if name == "run_shell" {
            // Count variants by presence, not truthiness: an empty command must
            // never disguise a mixed executable/job request from a raw client.
            let variants = ["command", "executable", "job"]
                .iter()
                .filter(|key| arguments.contains_key(**key))
                .count();
            if variants != 1 {
                return Ok(tool_error(
                    "run_shell requires exactly one of command, executable, or job",
                    Some(&workspace_text),
                    modern,
                ));
            }
            if let Some(job) = arguments.remove("job") {
                let Value::Object(job) = job else {
                    return Ok(tool_error(
                        "run_shell job must be an object",
                        Some(&workspace_text),
                        modern,
                    ));
                };
                if !arguments.is_empty() {
                    return Ok(tool_error(
                        "run_shell job cannot be combined with execution options",
                        Some(&workspace_text),
                        modern,
                    ));
                }
                arguments = job;
                execution_name = "shell_job".into();
            }
            // Native execution performs the same command/argv validation and
            // sandbox checks for both native and MCP callers.
        } else if name == "web" {
            let action = arguments
                .remove("action")
                .and_then(|value| value.as_str().map(str::to_owned));
            execution_name = match action.as_deref() {
                Some("search") => "web_search".into(),
                Some("read") => "web_read".into(),
                _ => {
                    return Ok(tool_error(
                        "web action must be search or read",
                        Some(&workspace_text),
                        modern,
                    ));
                }
            };
        }

        if name == "computer_use" {
            let reset = match arguments.remove("reset") {
                None => false,
                Some(Value::Bool(value)) => value,
                Some(_) => {
                    return Ok(tool_error(
                        "computer_use reset must be a boolean",
                        Some(&workspace_text),
                        modern,
                    ));
                }
            };
            let has_code = arguments.get("code").and_then(Value::as_str).is_some();
            if reset == has_code {
                return Ok(tool_error(
                    "computer_use requires exactly one of code or reset=true",
                    Some(&workspace_text),
                    modern,
                ));
            }
            if reset {
                execution_name = "computer_use_reset".into();
            }
        }
        let result = self
            .runtime(workspace)
            .and_then(|runtime| runtime.execute(&execution_name, arguments));
        Ok(match result {
            Ok(output) => tool_success(&execution_name, output, &workspace_text, modern),
            Err(error) => execution_tool_error(&error, Some(&workspace_text), modern),
        })
    }

    fn sync_attached_tools(&mut self) -> Result<()> {
        let snapshot = self.attachments.snapshot()?;
        if self.attachment_generation == Some(snapshot.generation) {
            return Ok(());
        }

        let current = snapshot
            .servers
            .iter()
            .map(|server| (server.name.clone(), server.clone()))
            .collect::<HashMap<_, _>>();
        let needs_bridge = !current.is_empty() || !self.attached_servers.is_empty();
        let bridge = needs_bridge.then(|| self.bridge.client()).transpose()?;

        if let Some(bridge) = bridge.as_ref() {
            for (name, previous) in &self.attached_servers {
                if current.get(name) != Some(previous) {
                    let _ = bridge.remove_external_mcp_server(name);
                }
            }
        }

        let mut definitions = Vec::new();
        let mut targets = HashMap::new();
        let mut complete = true;

        for server in &snapshot.servers {
            let Some(bridge) = bridge.as_ref() else {
                continue;
            };
            if self.attached_servers.get(&server.name) != Some(server) {
                bridge.set_external_mcp_server(server)?;
            }

            let mut tools = match bridge.list_external_mcp_tools(&server.name) {
                Ok(tools) => tools,
                Err(error) => {
                    complete = false;
                    eprintln!(
                        "yeet mcpserver: attached MCP {} is unavailable: {error}",
                        server.name
                    );
                    continue;
                }
            };
            tools.sort_by(|left, right| left.name.cmp(&right.name));
            for tool in tools {
                let proxy_name = attached_proxy_tool_name(&server.name, &tool.name);
                targets.insert(
                    proxy_name.clone(),
                    AttachedToolTarget {
                        server: server.name.clone(),
                        tool: tool.name.clone(),
                    },
                );
                definitions.push(export_attached_tool_definition(
                    &proxy_name,
                    &server.name,
                    tool,
                ));
            }
        }

        definitions.sort_by(|left, right| {
            left.get("name")
                .and_then(Value::as_str)
                .cmp(&right.get("name").and_then(Value::as_str))
        });
        self.attached_servers = current;
        self.attached_tools = targets;
        self.attached_definitions = definitions;
        self.attachment_generation = complete.then_some(snapshot.generation);
        Ok(())
    }

    fn tools_list_result(&mut self, modern: bool) -> Result<Value> {
        self.sync_attached_tools()?;
        let mut tools = tool_definitions();
        tools.extend(self.attached_definitions.clone());
        let mut result = json!({"tools": tools, "_meta": server_meta()});
        if modern {
            modernize_result(&mut result);
            if let Some(object) = result.as_object_mut() {
                object.insert("ttlMs".into(), json!(TOOL_LIST_TTL_MS));
                object.insert("cacheScope".into(), json!("session"));
            }
        }
        Ok(result)
    }

    fn workspace_from_arguments(&self, arguments: &mut Map<String, Value>) -> Result<PathBuf> {
        let value = arguments.remove("workspace");
        let workspace = match value {
            None | Some(Value::Null) => self.default_workspace.clone(),
            Some(Value::String(value)) if !value.trim().is_empty() => {
                resolve_workspace_path(&self.default_workspace, value.trim())?
            }
            Some(_) => bail!("workspace must be a non-empty path string"),
        };
        if self.restrict_workspace
            && workspace != self.default_workspace
            && !workspace.starts_with(&self.default_workspace)
        {
            bail!(
                "MCP workspace access is restricted to {} and its descendants; requested {}",
                self.default_workspace.display(),
                workspace.display()
            );
        }
        Ok(workspace)
    }
}

impl Drop for McpServer {
    fn drop(&mut self) {
        self.bridge.shutdown();
    }
}

fn tool_success(tool_name: &str, output: String, _workspace: &str, modern: bool) -> Value {
    let output = compact_mcp_tool_output(tool_name, &output);
    let mut result = json!({
        "content": [{"type":"text","text":output}],
        "isError": false,
    });
    if modern {
        modernize_result(&mut result);
    }
    result
}

fn tool_error(message: impl Into<String>, _workspace: Option<&str>, modern: bool) -> Value {
    let message = message.into();
    let mut result = json!({
        "content": [{"type":"text","text":message}],
        "isError": true,
    });
    if modern {
        modernize_result(&mut result);
    }
    result
}

fn execution_tool_error(error: &anyhow::Error, workspace: Option<&str>, modern: bool) -> Value {
    if let Some(failure) = error.downcast_ref::<crate::edit::EditFailure>() {
        return tool_error(
            json!({
                "error": failure.message,
                "code": failure.code,
                "mutationOutcome": failure.mutation_outcome,
            })
            .to_string(),
            workspace,
            modern,
        );
    }
    tool_error(error.to_string(), workspace, modern)
}

/// Removes Yeet/runtime bookkeeping from the MCP-visible payload while preserving
/// semantic data needed by an external caller. The raw runtime result is still
/// available inside the server before this response-boundary projection.
fn compact_mcp_tool_output(tool_name: &str, output: &str) -> String {
    let Ok(value) = serde_json::from_str::<Value>(output) else {
        return output.to_owned();
    };
    let value = compact_mcp_value(tool_name, &value);
    match value {
        Value::String(text) => text,
        other => other.to_string(),
    }
}

fn compact_mcp_value(tool_name: &str, value: &Value) -> Value {
    match value {
        Value::Array(values) => Value::Array(
            values
                .iter()
                .map(|value| compact_mcp_value(tool_name, value))
                .filter(|value| !value.is_null())
                .collect(),
        ),
        Value::Object(object) => {
            let synchronous_shell = tool_name == "run_shell" && object.contains_key("exitCode");
            let file_read = tool_name == "read_file";
            let mut compact = Map::new();

            for (key, value) in object {
                if value.is_null()
                    || matches!(
                        key.as_str(),
                        "_meta"
                            | "resultType"
                            | "route"
                            | "durationMilliseconds"
                            | "stdoutBytes"
                            | "stderrBytes"
                            | "duplicateReadBytesAvoided"
                            | "contentAlreadyReturned"
                    )
                    || (file_read
                        && matches!(
                            key.as_str(),
                            "snapshot"
                                | "requestedStartLine"
                                | "requestedEndLine"
                                | "refreshReplay"
                        ))
                    || (synchronous_shell
                        && matches!(key.as_str(), "command" | "workingDirectory" | "succeeded"))
                    || (matches!(key.as_str(), "stdoutTruncated" | "stderrTruncated")
                        && value.as_bool() == Some(false))
                {
                    continue;
                }

                let value = compact_mcp_value(tool_name, value);
                if value.is_null()
                    || value.as_array().is_some_and(|values| values.is_empty())
                    || value.as_object().is_some_and(|values| values.is_empty())
                {
                    continue;
                }
                compact.insert(key.clone(), value);
            }

            Value::Object(compact)
        }
        _ => value.clone(),
    }
}

fn discover_result() -> Value {
    json!({
        "resultType": "complete",
        "supportedVersions": [MODERN_PROTOCOL_VERSION],
        "capabilities": {"tools": {"listChanged": true}},
        "_meta": server_meta(),
        "instructions": "Yeet exposes its native work surface plus tools from MCP servers attached to the live daemon. Attached MCP tools are namespaced and proxied through the same Yeet MCP endpoint, so they do not need their own public tunnel. Every native Yeet tool accepts workspace to select the project directory for that call; attached tools retain their original schema.",
        "ttlMs": TOOL_LIST_TTL_MS,
        "cacheScope": "session"
    })
}

fn initialize_result(params: Option<&Value>) -> Value {
    let requested = params
        .and_then(|value| value.get("protocolVersion"))
        .and_then(Value::as_str);
    let protocol = requested
        .filter(|value| protocol_version_supported(value))
        .unwrap_or(LEGACY_PROTOCOL_VERSIONS[0]);
    json!({
        "protocolVersion": protocol,
        "capabilities": {"tools": {"listChanged": true}},
        "serverInfo": {"name":"yeet","version":env!("CARGO_PKG_VERSION")},
        "_meta": server_meta(),
        "instructions": "Yeet exposes five native tools and may additionally expose tools from MCP servers attached to the running daemon. Attached servers are proxied through this same MCP endpoint and can be added or removed without restarting Yeet."
    })
}

fn request_protocol(params: Option<&Value>) -> Option<&str> {
    params
        .and_then(Value::as_object)
        .and_then(|params| params.get("_meta"))
        .and_then(Value::as_object)
        .and_then(|meta| meta.get("io.modelcontextprotocol/protocolVersion"))
        .and_then(Value::as_str)
}

fn server_meta() -> Value {
    static IDENTITY: std::sync::OnceLock<Value> = std::sync::OnceLock::new();
    IDENTITY
        .get_or_init(|| {
            // Only native schemas participate: attached MCPs have their own mutable
            // catalogs and must not obscure which Yeet contract this binary serves.
            let serialized = serde_json::to_vec(&tool_definitions()).expect("native tool schemas");
            let digest = Sha256::digest(serialized);
            let fingerprint = digest
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect::<String>();
            json!({
                "io.modelcontextprotocol/serverInfo": {
                    "name": "yeet",
                    "version": env!("CARGO_PKG_VERSION")
                },
                "com.yeet/harness": {
                    "buildRevision": env!("YEET_BUILD_REVISION"),
                    "schemaFingerprint": format!("sha256:{fingerprint}")
                }
            })
        })
        .clone()
}

fn modernize_result(result: &mut Value) {
    if let Some(object) = result.as_object_mut() {
        object
            .entry("resultType")
            .or_insert_with(|| json!("complete"));
        let meta = object.entry("_meta").or_insert_with(|| json!({}));
        if let Some(meta) = meta.as_object_mut()
            && let Some(server) = server_meta().as_object()
        {
            for (key, value) in server {
                meta.insert(key.clone(), value.clone());
            }
        }
    }
}

fn tool_definitions() -> Vec<Value> {
    direct_mcp_tool_definitions()
        .into_iter()
        .map(export_tool_definition)
        .collect()
}

fn attached_proxy_tool_name(server: &str, tool: &str) -> String {
    fn part(value: &str, limit: usize) -> String {
        let mut output = value
            .chars()
            .map(|ch| {
                if ch.is_ascii_alphanumeric() {
                    ch.to_ascii_lowercase()
                } else {
                    '_'
                }
            })
            .collect::<String>();
        while output.contains("__") {
            output = output.replace("__", "_");
        }
        output = output.trim_matches('_').chars().take(limit).collect();
        if output.is_empty() {
            "tool".into()
        } else {
            output
        }
    }

    let identity = format!("{server}/{tool}");
    let digest = Sha256::digest(identity.as_bytes());
    let suffix = digest[..4]
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>();
    format!("mcp_{}_{}_{}", part(server, 16), part(tool, 28), suffix)
}

fn export_attached_tool_definition(
    proxy_name: &str,
    server: &str,
    tool: crate::core::McpTool,
) -> Value {
    let description = match tool.description.as_deref() {
        Some(description) if !description.trim().is_empty() => {
            format!("[Attached MCP: {server}] {description}")
        }
        _ => format!("Tool {} from attached MCP server {server}.", tool.name),
    };
    let mut exported = json!({
        "name": proxy_name,
        "description": description,
        "inputSchema": Value::Object(tool.input_schema),
        "annotations": Value::Object(tool.annotations.unwrap_or_default()),
    });
    if let Some(object) = exported.as_object_mut() {
        if let Some(title) = tool.title {
            object.insert("title".into(), json!(title));
        }
        if let Some(output_schema) = tool.output_schema {
            object.insert("outputSchema".into(), Value::Object(output_schema));
        }
    }
    exported
}

fn workspace_property() -> Value {
    json!({
        "type":"string",
        "minLength":1,
        "description":"Workspace directory for this call. Relative paths are resolved from the server default workspace. Omit to use the server default."
    })
}

fn export_tool_definition(tool: ToolDefinition) -> Value {
    let name = tool.name.clone();
    let mut schema = Value::Object(tool.input_schema);
    if let Some(schema_object) = schema.as_object_mut() {
        let properties = schema_object
            .entry("properties")
            .or_insert_with(|| json!({}));
        if let Some(properties) = properties.as_object_mut() {
            properties.insert("workspace".into(), workspace_property());
            if name == "computer_use" {
                properties.insert(
                    "reset".into(),
                    json!({
                        "type":"boolean",
                        "description":"Reset the persistent Computer Use JavaScript session. Use reset=true without code."
                    }),
                );
            }
        }
        if name == "computer_use" {
            schema_object.remove("required");
            schema_object.insert(
                "anyOf".into(),
                json!([
                    {"required":["code"]},
                    {"properties":{"reset":{"const":true}},"required":["reset"]}
                ]),
            );
        }
    }
    let base_description = tool.description.unwrap_or_default();
    let description = if name == "computer_use" {
        format!(
            "{base_description} Pass reset=true without code to reset persistent JavaScript bindings. Workspace can be selected per call with the workspace argument."
        )
    } else {
        format!(
            "{base_description} Workspace can be selected per call with the workspace argument."
        )
    };
    json!({
        "name": name,
        "description": description,
        "inputSchema": schema,
        "annotations": tool_annotations(&tool.name),
    })
}

fn tool_annotations(name: &str) -> Value {
    let read_only = matches!(name, "read_file" | "web");
    let destructive = matches!(name, "apply_file_edits" | "run_shell" | "computer_use");
    let open_world = matches!(name, "run_shell" | "web" | "computer_use");
    json!({
        "readOnlyHint": read_only,
        "destructiveHint": destructive,
        "idempotentHint": read_only,
        "openWorldHint": open_world,
    })
}

fn jsonrpc_error(id: Value, code: i64, message: impl Into<String>) -> Value {
    json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message.into()}})
}

fn unsupported_protocol_error(id: Value, requested: &str) -> Value {
    json!({
        "jsonrpc":"2.0",
        "id":id,
        "error":{
            "code":-32022,
            "message":format!("Unsupported protocol version: {requested}"),
            "data":{
                "supported":supported_protocol_versions(),
                "requested":requested
            }
        }
    })
}
```

#### `src/mcp_server/attachments.rs`
```rust
use std::{
    collections::{BTreeMap, HashMap},
    fs, io,
    path::{Path, PathBuf},
    sync::{
        Arc, OnceLock, RwLock,
        atomic::{AtomicU64, Ordering},
    },
};

use anyhow::{Context, Result, anyhow, bail};
use serde::{Deserialize, Serialize};
use url::Url;

use crate::{
    core::McpServerConfiguration,
    platform::{replace_file, set_private_file},
};

const EXTERNAL_MCP_FILE_VERSION: u32 = 1;

#[derive(Debug, Clone)]
pub(super) struct AttachmentSnapshot {
    pub(super) generation: u64,
    pub(super) servers: Vec<McpServerConfiguration>,
}

#[derive(Debug, Clone, Copy)]
pub(super) struct AttachmentUpdate {
    pub(super) changed: usize,
    pub(super) total: usize,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PersistedAttachments {
    version: u32,
    servers: BTreeMap<String, McpServerConfiguration>,
}

#[derive(Debug, Deserialize)]
struct ImportedMcpConfig {
    #[serde(rename = "mcpServers")]
    mcp_servers: BTreeMap<String, ImportedMcpServer>,
}

#[derive(Debug, Deserialize)]
struct ImportedMcpServer {
    #[serde(rename = "type")]
    kind: Option<String>,
    transport: Option<String>,
    command: Option<String>,
    args: Option<Vec<String>>,
    env: Option<HashMap<String, String>>,
    cwd: Option<String>,
    url: Option<String>,
    headers: Option<HashMap<String, String>>,
}

#[derive(Debug)]
pub(super) struct AttachmentRegistry {
    servers: RwLock<BTreeMap<String, McpServerConfiguration>>,
    generation: AtomicU64,
    persistence_path: Option<PathBuf>,
}

impl Default for AttachmentRegistry {
    fn default() -> Self {
        Self {
            servers: RwLock::new(BTreeMap::new()),
            generation: AtomicU64::new(0),
            persistence_path: None,
        }
    }
}

static GLOBAL_ATTACHMENTS: OnceLock<Arc<AttachmentRegistry>> = OnceLock::new();

pub(super) fn initialize(path: PathBuf) -> Result<Arc<AttachmentRegistry>> {
    if let Some(existing) = GLOBAL_ATTACHMENTS.get() {
        return Ok(Arc::clone(existing));
    }
    let registry = Arc::new(AttachmentRegistry::open(path)?);
    let _ = GLOBAL_ATTACHMENTS.set(Arc::clone(&registry));
    Ok(GLOBAL_ATTACHMENTS.get().map(Arc::clone).unwrap_or(registry))
}

pub(super) fn global() -> Arc<AttachmentRegistry> {
    Arc::clone(GLOBAL_ATTACHMENTS.get_or_init(|| Arc::new(AttachmentRegistry::default())))
}

pub(super) fn import_standard_config(path: &Path) -> Result<Vec<McpServerConfiguration>> {
    let bytes = fs::read(path).with_context(|| format!("read MCP config {}", path.display()))?;
    parse_standard_config(&bytes).with_context(|| format!("parse MCP config {}", path.display()))
}

impl AttachmentRegistry {
    pub(super) fn open(path: PathBuf) -> Result<Self> {
        let servers = match fs::read(&path) {
            Ok(bytes) => {
                let persisted: PersistedAttachments = serde_json::from_slice(&bytes)
                    .with_context(|| format!("decode external MCP registry {}", path.display()))?;
                if persisted.version != EXTERNAL_MCP_FILE_VERSION {
                    bail!(
                        "unsupported external MCP registry version {} in {}",
                        persisted.version,
                        path.display()
                    );
                }
                for server in persisted.servers.values() {
                    validate_configuration(server)?;
                }
                persisted.servers
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => BTreeMap::new(),
            Err(error) => return Err(error.into()),
        };
        Ok(Self {
            servers: RwLock::new(servers),
            generation: AtomicU64::new(0),
            persistence_path: Some(path),
        })
    }

    pub(super) fn attach(&self, server: McpServerConfiguration) -> Result<bool> {
        Ok(self.attach_many([server])?.changed > 0)
    }

    pub(super) fn attach_many<I>(&self, incoming: I) -> Result<AttachmentUpdate>
    where
        I: IntoIterator<Item = McpServerConfiguration>,
    {
        let incoming = incoming.into_iter().collect::<Vec<_>>();
        for server in &incoming {
            validate_configuration(server)?;
        }

        let mut servers = self
            .servers
            .write()
            .map_err(|_| anyhow!("external MCP registry lock poisoned"))?;
        let mut updated = servers.clone();
        let mut changed = 0;
        for server in incoming {
            if updated.get(&server.name) != Some(&server) {
                changed += 1;
                updated.insert(server.name.clone(), server);
            }
        }
        if changed > 0 {
            self.persist(&updated)?;
            *servers = updated;
            self.generation.fetch_add(1, Ordering::AcqRel);
        }
        Ok(AttachmentUpdate {
            changed,
            total: servers.len(),
        })
    }

    pub(super) fn detach(&self, name: &str) -> Result<bool> {
        let mut servers = self
            .servers
            .write()
            .map_err(|_| anyhow!("external MCP registry lock poisoned"))?;
        if !servers.contains_key(name) {
            return Ok(false);
        }
        let mut updated = servers.clone();
        updated.remove(name);
        self.persist(&updated)?;
        *servers = updated;
        self.generation.fetch_add(1, Ordering::AcqRel);
        Ok(true)
    }

    pub(super) fn snapshot(&self) -> Result<AttachmentSnapshot> {
        let generation = self.generation.load(Ordering::Acquire);
        let servers = self
            .servers
            .read()
            .map_err(|_| anyhow!("external MCP registry lock poisoned"))?
            .values()
            .cloned()
            .collect();
        Ok(AttachmentSnapshot {
            generation,
            servers,
        })
    }

    fn persist(&self, servers: &BTreeMap<String, McpServerConfiguration>) -> Result<()> {
        let Some(path) = self.persistence_path.as_ref() else {
            return Ok(());
        };
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let payload = serde_json::to_vec_pretty(&PersistedAttachments {
            version: EXTERNAL_MCP_FILE_VERSION,
            servers: servers.clone(),
        })?;
        let temporary = path.with_extension(format!("tmp-{}", std::process::id()));
        fs::write(&temporary, payload)?;
        set_private_file(&temporary)?;
        replace_file(&temporary, path)?;
        set_private_file(path)?;
        Ok(())
    }
}

fn parse_standard_config(bytes: &[u8]) -> Result<Vec<McpServerConfiguration>> {
    let imported: ImportedMcpConfig = serde_json::from_slice(bytes)?;
    let mut servers = Vec::with_capacity(imported.mcp_servers.len());
    for (name, server) in imported.mcp_servers {
        let declared = server.kind.as_deref().or(server.transport.as_deref());
        let transport = match declared {
            Some(value) if value.eq_ignore_ascii_case("stdio") => "stdio",
            Some(value)
                if value.eq_ignore_ascii_case("http")
                    || value.eq_ignore_ascii_case("streamable-http")
                    || value.eq_ignore_ascii_case("streamableHttp") =>
            {
                "http"
            }
            Some(value) => bail!("unsupported MCP transport for {name}: {value}"),
            None if server.command.is_some() => "stdio",
            None if server.url.is_some() => "http",
            None => bail!("MCP server {name} requires type/transport, command, or url"),
        };

        let configuration = McpServerConfiguration {
            name,
            transport: transport.into(),
            command: server.command,
            args: server.args,
            env: server.env,
            cwd: server.cwd,
            url: server.url,
            headers: server.headers,
        };
        validate_configuration(&configuration)?;
        servers.push(configuration);
    }
    Ok(servers)
}

fn validate_configuration(server: &McpServerConfiguration) -> Result<()> {
    if !valid_server_name(&server.name) {
        bail!(
            "MCP server name must use letters, digits, dot, underscore, or dash: {}",
            server.name
        );
    }
    match server.transport.as_str() {
        "stdio" => {
            if server
                .command
                .as_deref()
                .is_none_or(|command| command.trim().is_empty())
            {
                bail!("MCP stdio command is required");
            }
        }
        "http" => {
            let raw = server
                .url
                .as_deref()
                .ok_or_else(|| anyhow!("MCP HTTP URL is required"))?;
            let url = Url::parse(raw).context("invalid MCP HTTP URL")?;
            if !matches!(url.scheme(), "http" | "https") {
                bail!("MCP HTTP URL must use http or https");
            }
        }
        transport => bail!("unsupported MCP transport: {transport}"),
    }
    Ok(())
}

fn valid_server_name(name: &str) -> bool {
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    first.is_ascii_alphanumeric()
        && chars.all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '.' | '_' | '-'))
}
```

#### `src/mcp_server/auth.rs`
```rust
use std::{
    collections::HashMap,
    fs::{self, OpenOptions},
    io::{Read, Write},
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, anyhow, bail};
use argon2::{Argon2, PasswordHash, PasswordHasher, PasswordVerifier, password_hash::SaltString};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use url::Url;

use crate::{
    config::ConfigStore,
    platform::{replace_file, set_private_directory, set_private_file},
};

const AUTH_CODE_TTL: Duration = Duration::from_secs(5 * 60);
const ACCESS_TOKEN_TTL: Duration = Duration::from_secs(12 * 60 * 60);
const REFRESH_TOKEN_TTL: Duration = Duration::from_secs(30 * 24 * 60 * 60);
const OFFLINE_ACCESS_SCOPE: &str = "offline_access";
const MCP_SCOPE: &str = "mcp";
const GEMINI_SPARK_COMPAT_SCOPES: &[&str] = &[
    "ACCESS_VIEW_MANAGE_MCP_CONTENT",
    "SHARE_THROUGH_MCP_CONVERSATION_INFO",
    "TRIGGER_TOOLS_AND_FUNCTION",
];

const MAX_REGISTERED_CLIENTS: usize = 1024;
const MAX_AUTHORIZE_FAILURES: usize = 10;
const AUTHORIZE_FAILURE_WINDOW_SECONDS: u64 = 60;

fn oauth_scope_supported(scope: &str) -> bool {
    scope == MCP_SCOPE
        || scope == OFFLINE_ACCESS_SCOPE
        || GEMINI_SPARK_COMPAT_SCOPES.contains(&scope)
}

fn oauth_scope_allows_mcp(scope_set: &str) -> bool {
    let mut includes_mcp = false;
    for scope in scope_set.split_ascii_whitespace() {
        if !oauth_scope_supported(scope) {
            return false;
        }
        includes_mcp |= scope == MCP_SCOPE;
    }
    includes_mcp
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub(super) enum AuthMode {
    None,
    Key,
    Oauth,
}

impl AuthMode {
    pub(super) fn parse(value: &str) -> Result<Self> {
        match value {
            "none" => Ok(Self::None),
            "key" => Ok(Self::Key),
            "oauth" => Ok(Self::Oauth),
            _ => bail!("auth mode must be one of: none, key, oauth"),
        }
    }

    pub(super) fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Key => "key",
            Self::Oauth => "oauth",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
struct AuthDocument {
    version: u32,
    mode: AuthMode,
    key_hash: Option<String>,
}

impl Default for AuthDocument {
    fn default() -> Self {
        Self {
            version: 1,
            mode: AuthMode::Key,
            key_hash: None,
        }
    }
}

#[derive(Debug, Clone)]
pub(super) struct AuthStatus {
    pub mode: AuthMode,
    pub key_enabled: bool,
    pub oauth_enabled: bool,
}

#[derive(Debug, Clone)]
pub(super) struct AuthStore {
    path: PathBuf,
    oauth_path: PathBuf,
}

impl AuthStore {
    pub(super) fn new(port: u16) -> Result<Self> {
        let config = ConfigStore::default();
        config.ensure()?;
        let directory = config.directory.join("mcpserver");
        fs::create_dir_all(&directory)?;
        set_private_directory(&directory)?;
        Ok(Self {
            path: directory.join(format!("auth-{port}.json")),
            oauth_path: directory.join(format!("oauth-{port}.enabled")),
        })
    }

    fn load(&self) -> Result<AuthDocument> {
        match fs::read(&self.path) {
            Ok(bytes) => {
                let document: AuthDocument = serde_json::from_slice(&bytes)
                    .with_context(|| format!("decode MCP auth file {}", self.path.display()))?;
                if document.version != 1 {
                    bail!("unsupported MCP auth version: {}", document.version);
                }
                Ok(document)
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                Ok(AuthDocument::default())
            }
            Err(error) => Err(error.into()),
        }
    }

    fn save(&self, document: &AuthDocument) -> Result<()> {
        let parent = self
            .path
            .parent()
            .ok_or_else(|| anyhow!("MCP auth path has no parent"))?;
        let temporary = parent.join(format!(
            ".{}.{}.tmp",
            self.path
                .file_name()
                .and_then(|value| value.to_str())
                .unwrap_or("auth"),
            uuid::Uuid::new_v4().simple()
        ));
        let mut options = OpenOptions::new();
        options.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&temporary)?;
        file.write_all(&serde_json::to_vec_pretty(document)?)?;
        file.write_all(b"\n")?;
        file.sync_all()?;
        replace_file(&temporary, &self.path)?;
        set_private_file(&self.path)?;
        Ok(())
    }

    pub(super) fn status(&self) -> Result<AuthStatus> {
        let document = self.load()?;
        Ok(AuthStatus {
            mode: document.mode,
            key_enabled: document.key_hash.is_some(),
            oauth_enabled: document.mode == AuthMode::Oauth || self.oauth_marker_enabled()?,
        })
    }

    pub(super) fn set_mode(&self, mode: AuthMode) -> Result<()> {
        let mut document = self.load()?;
        if matches!(mode, AuthMode::Key | AuthMode::Oauth) && document.key_hash.is_none() {
            bail!("MCP auth mode {mode:?} requires an access key; generate or set one first");
        }
        document.mode = mode;
        self.save(&document)
    }

    pub(super) fn set_oauth_enabled(&self, enabled: bool) -> Result<()> {
        let document = self.load()?;
        if enabled && document.key_hash.is_none() {
            bail!("OAuth requires an MCP access key; generate or set one first");
        }
        if !enabled && document.mode == AuthMode::Oauth {
            bail!(
                "OAuth is the primary legacy auth mode; switch primary auth mode before disabling the additive OAuth path"
            );
        }
        if enabled {
            self.write_oauth_marker()
        } else {
            self.clear_oauth_marker()
        }
    }

    fn oauth_marker_enabled(&self) -> Result<bool> {
        match fs::metadata(&self.oauth_path) {
            Ok(metadata) => Ok(metadata.is_file()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
            Err(error) => Err(error.into()),
        }
    }

    fn write_oauth_marker(&self) -> Result<()> {
        let mut options = OpenOptions::new();
        options.create(true).truncate(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options
            .open(&self.oauth_path)
            .with_context(|| format!("write OAuth marker {}", self.oauth_path.display()))?;
        file.write_all(b"enabled\n")?;
        file.sync_all()?;
        set_private_file(&self.oauth_path)?;
        Ok(())
    }

    fn clear_oauth_marker(&self) -> Result<()> {
        match fs::remove_file(&self.oauth_path) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(error.into()),
        }
    }

    pub(super) fn generate_key(&self) -> Result<String> {
        let key = random_token("yeet_mcp");
        self.set_key(&key)?;
        Ok(key)
    }

    pub(super) fn set_key(&self, key: &str) -> Result<()> {
        let key = key.trim();
        if key.len() < 16 {
            bail!("MCP access key must be at least 16 characters");
        }
        let salt = SaltString::encode_b64(uuid::Uuid::new_v4().as_bytes())
            .map_err(|error| anyhow!("generate MCP access-key salt: {error}"))?;
        let hash = Argon2::default()
            .hash_password(key.as_bytes(), &salt)
            .map_err(|error| anyhow!("hash MCP access key: {error}"))?
            .to_string();
        let mut document = self.load()?;
        document.key_hash = Some(hash);
        self.save(&document)
    }

    pub(super) fn clear_key(&self) -> Result<()> {
        let mut document = self.load()?;
        document.key_hash = None;
        document.mode = AuthMode::None;
        self.save(&document)?;
        self.clear_oauth_marker()
    }

    pub(super) fn verify_key(&self, key: &str) -> Result<bool> {
        let document = self.load()?;
        let Some(hash) = document.key_hash else {
            return Ok(false);
        };
        let parsed = PasswordHash::new(&hash)
            .map_err(|error| anyhow!("decode MCP access-key hash: {error}"))?;
        Ok(Argon2::default()
            .verify_password(key.as_bytes(), &parsed)
            .is_ok())
    }
}

#[derive(Debug, Clone)]
pub(super) struct AuthorizationRequest {
    pub client_id: String,
    pub redirect_uri: String,
    pub state: Option<String>,
    pub code_challenge: String,
    pub resource: String,
    pub scope: String,
}

#[derive(Debug, Clone)]
struct AuthorizationCode {
    request: AuthorizationRequest,
    expires_at: u64,
}

#[derive(Debug, Clone)]
struct AccessToken {
    expires_at: u64,
    resource: String,
    scope: String,
}

#[derive(Debug, Clone)]
struct RefreshToken {
    expires_at: u64,
    client_id: String,
    resource: String,
    scope: String,
}

#[derive(Debug, Clone)]
struct RegisteredClient {
    redirect_uris: Vec<String>,
}

#[derive(Clone)]
pub(super) struct OAuthRuntime {
    store: AuthStore,
    issuer: Url,
    resource: Url,
    authorization_codes: Arc<Mutex<HashMap<String, AuthorizationCode>>>,
    access_tokens: Arc<Mutex<HashMap<String, AccessToken>>>,
    refresh_tokens: Arc<Mutex<HashMap<String, RefreshToken>>>,
    registered_clients: Arc<Mutex<HashMap<String, RegisteredClient>>>,
    failed_authorizations: Arc<Mutex<Vec<u64>>>,
}

impl OAuthRuntime {
    pub(super) fn new(store: AuthStore, issuer: Url, resource: Url) -> Result<Self> {
        if issuer.path() != "/" || issuer.query().is_some() || issuer.fragment().is_some() {
            bail!("OAuth issuer must be an origin URL without a path, query, or fragment");
        }
        Ok(Self {
            store,
            issuer,
            resource,
            authorization_codes: Arc::new(Mutex::new(HashMap::new())),
            access_tokens: Arc::new(Mutex::new(HashMap::new())),
            refresh_tokens: Arc::new(Mutex::new(HashMap::new())),
            registered_clients: Arc::new(Mutex::new(HashMap::new())),
            failed_authorizations: Arc::new(Mutex::new(Vec::new())),
        })
    }

    pub(super) fn auth_store(&self) -> &AuthStore {
        &self.store
    }

    pub(super) fn protected_resource_metadata(&self) -> Value {
        json!({
            "resource": self.resource,
            "authorization_servers": [self.issuer],
            "scopes_supported": [MCP_SCOPE],
            "bearer_methods_supported": ["header"]
        })
    }

    pub(super) fn authorization_server_metadata(&self) -> Value {
        let scopes_supported = std::iter::once(MCP_SCOPE)
            .chain(GEMINI_SPARK_COMPAT_SCOPES.iter().copied())
            .chain(std::iter::once(OFFLINE_ACCESS_SCOPE))
            .collect::<Vec<_>>();
        json!({
            "issuer": self.issuer,
            "authorization_endpoint": self.issuer.join("authorize").unwrap(),
            "token_endpoint": self.issuer.join("token").unwrap(),
            "registration_endpoint": self.issuer.join("register").unwrap(),
            "response_types_supported": ["code"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "code_challenge_methods_supported": ["S256"],
            "token_endpoint_auth_methods_supported": ["none"],
            "scopes_supported": scopes_supported,
            "client_id_metadata_document_supported": true,
            "authorization_response_iss_parameter_supported": true
        })
    }

    pub(super) fn parse_authorization_request(
        &self,
        params: &HashMap<String, String>,
    ) -> Result<AuthorizationRequest> {
        if params.get("response_type").map(String::as_str) != Some("code") {
            bail!("response_type must be code");
        }
        if params.get("code_challenge_method").map(String::as_str) != Some("S256") {
            bail!("code_challenge_method must be S256");
        }
        let request = AuthorizationRequest {
            client_id: required_param(params, "client_id")?.to_owned(),
            redirect_uri: required_param(params, "redirect_uri")?.to_owned(),
            state: params.get("state").cloned(),
            code_challenge: required_param(params, "code_challenge")?.to_owned(),
            resource: params
                .get("resource")
                .map(String::as_str)
                .filter(|value| !value.is_empty())
                .unwrap_or(self.resource.as_str())
                .to_owned(),
            scope: params
                .get("scope")
                .map(String::as_str)
                .unwrap_or(MCP_SCOPE)
                .to_owned(),
        };
        if request.resource != self.resource.as_str() {
            bail!("OAuth resource does not match this MCP server");
        }
        if !oauth_scope_allows_mcp(&request.scope) {
            bail!("unsupported OAuth scope");
        }
        if request.code_challenge.len() < 32 {
            bail!("invalid PKCE code_challenge");
        }
        self.validate_client(&request.client_id, &request.redirect_uri)?;
        Ok(request)
    }

    pub(super) fn authorize_with_key(
        &self,
        request: AuthorizationRequest,
        key: &str,
    ) -> Result<Url> {
        if !self.store.status()?.oauth_enabled {
            bail!("OAuth authentication is not enabled for this MCP daemon");
        }
        {
            let now = unix_time();
            let mut failures = self.failed_authorizations.lock().unwrap();
            failures.retain(|at| *at + AUTHORIZE_FAILURE_WINDOW_SECONDS > now);
            if failures.len() >= MAX_AUTHORIZE_FAILURES {
                bail!("too many failed authorization attempts; retry in a minute");
            }
        }
        if !self.store.verify_key(key)? {
            self.failed_authorizations.lock().unwrap().push(unix_time());
            bail!("invalid MCP authorization key");
        }
        self.failed_authorizations.lock().unwrap().clear();
        let code = random_token("code");
        self.authorization_codes.lock().unwrap().insert(
            code.clone(),
            AuthorizationCode {
                request: request.clone(),
                expires_at: unix_time() + AUTH_CODE_TTL.as_secs(),
            },
        );
        let mut redirect = Url::parse(&request.redirect_uri).context("invalid redirect_uri")?;
        {
            let mut pairs = redirect.query_pairs_mut();
            pairs.append_pair("code", &code);
            pairs.append_pair("iss", self.issuer.as_str());
            if let Some(state) = request.state.as_deref() {
                pairs.append_pair("state", state);
            }
        }
        Ok(redirect)
    }

    pub(super) fn exchange_token(&self, params: &HashMap<String, String>) -> Result<Value> {
        if !self.store.status()?.oauth_enabled {
            bail!("OAuth authentication is not enabled for this MCP daemon");
        }
        match required_param(params, "grant_type")? {
            "authorization_code" => self.exchange_authorization_code(params),
            "refresh_token" => self.exchange_refresh_token(params),
            _ => bail!("unsupported grant_type"),
        }
    }

    fn exchange_authorization_code(&self, params: &HashMap<String, String>) -> Result<Value> {
        let code = required_param(params, "code")?;
        let redirect_uri = required_param(params, "redirect_uri")?;
        let client_id = required_param(params, "client_id")?;
        let verifier = required_param(params, "code_verifier")?;
        let resource = params.get("resource").map(String::as_str);
        let stored = self
            .authorization_codes
            .lock()
            .unwrap()
            .remove(code)
            .ok_or_else(|| anyhow!("authorization code is invalid or already used"))?;
        if stored.expires_at <= unix_time() {
            bail!("authorization code expired");
        }
        if stored.request.redirect_uri != redirect_uri
            || stored.request.client_id != client_id
            || resource.is_some_and(|value| value != stored.request.resource)
        {
            bail!("authorization code binding mismatch");
        }
        let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
        if challenge != stored.request.code_challenge {
            bail!("PKCE verification failed");
        }
        Ok(self.issue_token_pair(
            stored.request.client_id,
            stored.request.resource,
            stored.request.scope,
        ))
    }

    fn exchange_refresh_token(&self, params: &HashMap<String, String>) -> Result<Value> {
        let refresh_token = required_param(params, "refresh_token")?;
        let stored = self
            .refresh_tokens
            .lock()
            .unwrap()
            .remove(refresh_token)
            .ok_or_else(|| anyhow!("refresh token is invalid or already used"))?;
        if stored.expires_at <= unix_time() {
            bail!("refresh token expired");
        }
        if let Some(client_id) = params.get("client_id").filter(|value| !value.is_empty())
            && client_id != &stored.client_id
        {
            bail!("refresh token client binding mismatch");
        }
        if let Some(resource) = params.get("resource").filter(|value| !value.is_empty())
            && resource != &stored.resource
        {
            bail!("refresh token resource binding mismatch");
        }
        let scope = match params.get("scope").filter(|value| !value.is_empty()) {
            Some(requested) => {
                if !oauth_scope_allows_mcp(requested)
                    || requested.split_ascii_whitespace().any(|scope| {
                        !stored
                            .scope
                            .split_ascii_whitespace()
                            .any(|granted| granted == scope)
                    })
                {
                    bail!("refresh token scope escalation is not allowed");
                }
                requested.clone()
            }
            None => stored.scope,
        };
        Ok(self.issue_token_pair(stored.client_id, stored.resource, scope))
    }

    fn issue_token_pair(&self, client_id: String, resource: String, scope: String) -> Value {
        let access_token = random_token("mcp_oauth");
        self.access_tokens.lock().unwrap().insert(
            access_token.clone(),
            AccessToken {
                expires_at: unix_time() + ACCESS_TOKEN_TTL.as_secs(),
                resource: resource.clone(),
                scope: scope.clone(),
            },
        );
        let refresh_token = random_token("mcp_refresh");
        self.refresh_tokens.lock().unwrap().insert(
            refresh_token.clone(),
            RefreshToken {
                expires_at: unix_time() + REFRESH_TOKEN_TTL.as_secs(),
                client_id,
                resource,
                scope: scope.clone(),
            },
        );
        json!({
            "access_token": access_token,
            "token_type": "Bearer",
            "expires_in": ACCESS_TOKEN_TTL.as_secs(),
            "refresh_token": refresh_token,
            "scope": scope
        })
    }

    pub(super) fn verify_oauth_token(&self, token: &str) -> Result<bool> {
        if !self.store.status()?.oauth_enabled {
            return Ok(false);
        }
        let now = unix_time();
        let mut tokens = self.access_tokens.lock().unwrap();
        tokens.retain(|_, value| value.expires_at > now);
        Ok(tokens.get(token).is_some_and(|value| {
            value.resource == self.resource.as_str() && oauth_scope_allows_mcp(&value.scope)
        }))
    }

    pub(super) fn register_client(&self, body: &Value) -> Result<Value> {
        let object = body
            .as_object()
            .ok_or_else(|| anyhow!("OAuth registration body must be an object"))?;
        let redirect_uris = string_array(object, "redirect_uris")?;
        if redirect_uris.is_empty() {
            bail!("redirect_uris must contain at least one URI");
        }
        for uri in &redirect_uris {
            validate_redirect_uri(uri)?;
        }
        let client_id = random_token("dcr");
        let mut clients = self.registered_clients.lock().unwrap();
        if clients.len() >= MAX_REGISTERED_CLIENTS {
            bail!("OAuth client registration capacity reached");
        }
        clients.insert(
            client_id.clone(),
            RegisteredClient {
                redirect_uris: redirect_uris.clone(),
            },
        );
        Ok(json!({
            "client_id": client_id,
            "client_id_issued_at": unix_time(),
            "redirect_uris": redirect_uris,
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none"
        }))
    }

    fn validate_client(&self, client_id: &str, redirect_uri: &str) -> Result<()> {
        validate_redirect_uri(redirect_uri)?;
        if let Some(client) = self.registered_clients.lock().unwrap().get(client_id) {
            if !client
                .redirect_uris
                .iter()
                .any(|value| value == redirect_uri)
            {
                bail!("redirect_uri is not registered for this client");
            }
            return Ok(());
        }
        let url = Url::parse(client_id).context("client_id must be a registered ID or CIMD URL")?;
        if url.scheme() != "https" || url.path() == "/" || url.host_str().is_none() {
            bail!("CIMD client_id must be an HTTPS URL with a path");
        }
        if !url.username().is_empty() || url.password().is_some() || url.fragment().is_some() {
            bail!("invalid CIMD client_id URL");
        }
        let agent = ureq::AgentBuilder::new()
            .timeout(Duration::from_secs(5))
            .redirects(0)
            .build();
        let response = agent
            .get(url.as_str())
            .timeout(Duration::from_secs(5))
            .call()
            .map_err(|error| anyhow!("fetch client metadata document: {error}"))?;
        let mut bytes = Vec::new();
        response
            .into_reader()
            .take(128 * 1024 + 1)
            .read_to_end(&mut bytes)?;
        if bytes.len() > 128 * 1024 {
            bail!("client metadata document exceeds 128 KiB");
        }
        let metadata: Value = serde_json::from_slice(&bytes)
            .map_err(|error| anyhow!("decode client metadata document: {error}"))?;
        let object = metadata
            .as_object()
            .ok_or_else(|| anyhow!("client metadata document must be an object"))?;
        if object.get("client_id").and_then(Value::as_str) != Some(client_id) {
            bail!("client metadata document client_id does not match its URL");
        }
        let redirects = string_array(object, "redirect_uris")?;
        if !redirects.iter().any(|value| value == redirect_uri) {
            bail!("redirect_uri is not listed by the client metadata document");
        }
        Ok(())
    }
}

pub(super) fn bearer_token(header: Option<&str>) -> Option<&str> {
    let value = header?;
    let (scheme, token) = value.split_once(' ')?;
    if !scheme.eq_ignore_ascii_case("Bearer") || token.trim().is_empty() {
        return None;
    }
    Some(token.trim())
}

fn required_param<'a>(params: &'a HashMap<String, String>, key: &str) -> Result<&'a str> {
    params
        .get(key)
        .map(String::as_str)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| anyhow!("missing OAuth parameter: {key}"))
}

fn string_array(object: &Map<String, Value>, key: &str) -> Result<Vec<String>> {
    object
        .get(key)
        .and_then(Value::as_array)
        .ok_or_else(|| anyhow!("{key} must be an array"))?
        .iter()
        .map(|value| {
            value
                .as_str()
                .map(str::to_owned)
                .ok_or_else(|| anyhow!("{key} entries must be strings"))
        })
        .collect()
}

fn validate_redirect_uri(value: &str) -> Result<()> {
    let url = Url::parse(value).context("invalid redirect_uri")?;
    if !url.username().is_empty() || url.password().is_some() || url.fragment().is_some() {
        bail!("redirect_uri must not contain credentials or a fragment");
    }
    let host = url.host_str().unwrap_or_default();
    let loopback = matches!(host, "localhost" | "127.0.0.1" | "::1");
    if url.scheme() != "https" && !(url.scheme() == "http" && loopback) {
        bail!("redirect_uri must use HTTPS, except for localhost/loopback clients");
    }
    Ok(())
}

fn unix_time() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

fn random_token(prefix: &str) -> String {
    format!(
        "{prefix}_{}{}",
        uuid::Uuid::new_v4().simple(),
        uuid::Uuid::new_v4().simple()
    )
}
```

#### `src/mcp_server/daemon.rs`
```rust
use std::{
    collections::HashMap,
    fs::{self, OpenOptions},
    io::{self, IsTerminal, Read, Write},
    net::Shutdown,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread::{self, JoinHandle},
    time::Duration,
};

use anyhow::{Context, Result, anyhow, bail};
use fs2::FileExt;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use url::Url;

use super::{
    attachments,
    auth::{AuthMode, AuthStore},
    current_workspace,
    http::{HttpOptions, HttpServer, ensure_bind_available},
    print_stdio_config, resolve_workspace_path, serve_stdio,
};
use crate::{
    config::ConfigStore,
    core::McpServerConfiguration,
    platform::{
        bind_local, connect_local, set_private_directory, set_private_file, spawn_detached,
        systemd_managed_process, tracked_children_snapshot,
    },
};

const DEFAULT_PORT: u16 = 7332;
const DEFAULT_BIND: &str = "127.0.0.1";
const CONTROL_TIMEOUT: Duration = Duration::from_millis(750);
const START_RETRIES: usize = 80;
const START_DELAY: Duration = Duration::from_millis(50);

pub(super) const HELP: &str = r#"Yeet MCP server

Usage:
  yeet mcpserver start [--port PORT] [--bind HOST] [--workspace PATH] [--restrict-workspace|--no-restrict-workspace] [--public-url URL] [--auth key|oauth|none]
  yeet mcpserver run [--port PORT] [--bind HOST] [--workspace PATH] [--restrict-workspace|--no-restrict-workspace] [--public-url URL] [--auth key|oauth|none]
  yeet mcpserver restart [--port PORT] [same options as start]
  yeet mcpserver status [--port PORT]
  yeet mcpserver stop [--port PORT]
  yeet mcpserver list
  yeet mcpserver config [--port PORT]
  yeet mcpserver attach [--port PORT] stdio NAME COMMAND [ARGS...]
  yeet mcpserver attach [--port PORT] http NAME URL [--header Name=Value]...
  yeet mcpserver detach [--port PORT] NAME
  yeet mcpserver attachments [--port PORT]
  yeet mcpserver import [--port PORT] FILE
  yeet mcpserver external [--port PORT]
  yeet mcpserver auth status [--port PORT]
  yeet mcpserver auth mode key|oauth|none [--port PORT]
  yeet mcpserver auth key generate|set|clear [--port PORT]
  yeet mcpserver auth oauth enable|disable|status [--port PORT]
  yeet mcpserver stdio [WORKSPACE|--workspace PATH] [--restrict-workspace]
  yeet mcpserver stdio-config [WORKSPACE|--workspace PATH] [--restrict-workspace]

Defaults:
  bind: 127.0.0.1
  port: 7332
  auth: key (a key is generated automatically on first start)

HTTP MCP is served at /mcp. `start` self-daemonizes for ordinary terminal use. For
service managers such as systemd, use `run` as ExecStart so the service manager owns
the Yeet PID directly; `start` also detects a systemd service environment and stays
in the foreground rather than creating a redundant daemon child. OAuth can be enabled
alongside the existing primary auth mode and implements protected-resource and
authorization-server discovery, authorization-code + PKCE, CIMD, and legacy dynamic
client registration. The legacy `--auth oauth` mode remains supported. For reverse
proxies or non-loopback binds, set --public-url to the externally reachable MCP URL
(for example https://host.example/mcp). Multiple daemon instances can run on different
ports; daemon config and authentication are isolated per port."#;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct DaemonConfig {
    version: u32,
    bind_host: String,
    port: u16,
    default_workspace: PathBuf,
    #[serde(default)]
    restrict_workspace: bool,
    public_url: Option<String>,
}

impl DaemonConfig {
    fn default_for(port: u16) -> Result<Self> {
        Ok(Self {
            version: 1,
            bind_host: DEFAULT_BIND.into(),
            port,
            default_workspace: current_workspace()?,
            restrict_workspace: false,
            public_url: None,
        })
    }

    fn public_url(&self) -> Result<Option<Url>> {
        self.public_url
            .as_deref()
            .map(Url::parse)
            .transpose()
            .context("invalid persisted MCP public URL")
    }
}

#[derive(Default)]
struct ServerOverrides {
    port: Option<u16>,
    bind_host: Option<String>,
    workspace: Option<String>,
    restrict_workspace: Option<bool>,
    public_url: Option<String>,
    auth_mode: Option<AuthMode>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DaemonStatus {
    address: String,
    port: u16,
    public_url: String,
    default_workspace: String,
    #[serde(default)]
    restrict_workspace: bool,
    auth_mode: String,
    key_enabled: bool,
    #[serde(default)]
    oauth_enabled: bool,
    log: String,
    #[serde(default)]
    pid: Option<u32>,
    #[serde(default)]
    binary_sha256: Option<String>,
    #[serde(default)]
    owned_children: Vec<String>,
}

struct DaemonPaths {
    control: PathBuf,
    supervisor_lock: PathBuf,
    log: PathBuf,
    config: PathBuf,
    external: PathBuf,
}

impl DaemonPaths {
    fn new(port: u16) -> Result<Self> {
        let config = ConfigStore::default();
        config.ensure()?;
        let directory = config.directory.join("mcpserver");
        fs::create_dir_all(&directory)?;
        set_private_directory(&directory)?;
        Ok(Self {
            control: directory.join(format!("daemon-{port}.sock")),
            supervisor_lock: directory.join(format!("supervisor-{port}.lock")),
            log: directory.join(format!("daemon-{port}.log")),
            config: directory.join(format!("daemon-{port}.json")),
            external: directory.join(format!("external-{port}.json")),
        })
    }
}

pub(super) fn run_cli(args: &[String]) -> Result<String> {
    if args.is_empty() {
        return start_command(&[]);
    }
    let subcommand = args.first().map(String::as_str).unwrap_or("start");
    match subcommand {
        "help" | "-h" | "--help" => Ok(HELP.into()),
        "stdio" => {
            serve_stdio(&args[1..])?;
            Ok(String::new())
        }
        "stdio-config" => {
            print_stdio_config(&args[1..])?;
            Ok(String::new())
        }
        "start" => start_command(&args[1..]),
        "run" => run_command(&args[1..]),
        "restart" => restart_command(&args[1..]),
        "status" => status_command(&args[1..]),
        "stop" => stop_command(&args[1..]),
        "list" => list_command(&args[1..]),
        "config" => config_command(&args[1..]),
        "attach" => attach_command(&args[1..]),
        "detach" => detach_command(&args[1..]),
        "attachments" => attachments_command(&args[1..]),
        "import" => import_command(&args[1..]),
        "external" => attachments_command(&args[1..]),
        "auth" => auth_command(&args[1..]),
        // Compatibility for older launchers: both internal entry points now run
        // the daemon directly. There is no separate Yeet supervisor process.
        "__supervisor" | "__daemon" => daemon_child_command(&args[1..]),
        other => bail!("unknown mcpserver command: {other}\n\n{HELP}"),
    }
}

fn start_command(args: &[String]) -> Result<String> {
    if systemd_managed_process() {
        // systemd is already the supervisor. Keep this exact Yeet PID in the
        // foreground so cgroup lifetime/restart semantics stay correct.
        return run_command(args);
    }
    let overrides = parse_server_overrides(args)?;
    let port = overrides.port.unwrap_or(DEFAULT_PORT);
    let has_runtime_overrides = overrides.bind_host.is_some()
        || overrides.workspace.is_some()
        || overrides.restrict_workspace.is_some()
        || overrides.public_url.is_some()
        || overrides.auth_mode.is_some();
    if let Some(status) = daemon_status(port)? {
        if daemon_uses_current_binary(&status)? {
            if has_runtime_overrides {
                bail!(
                    "Yeet MCP daemon is already running on port {port}; use `yeet mcpserver restart --port {port} ...` to change its configuration"
                );
            }
            return Ok(format_status(&status, true));
        }
        eprintln!(
            "yeet mcpserver: running daemon on port {port} uses an older executable; restarting it before continuing"
        );
        let _ = stop_daemon(port)?;
    }
    let paths = DaemonPaths::new(port)?;
    if daemon_owner_is_running(&paths)? {
        if has_runtime_overrides {
            bail!(
                "Yeet MCP daemon is already starting on port {port}; use `yeet mcpserver restart --port {port} ...` to change its configuration"
            );
        }
        let mut still_running = true;
        for _ in 0..START_RETRIES {
            if let Some(status) = daemon_status(port)? {
                return Ok(format_launch(&status, None, true));
            }
            if !daemon_owner_is_running(&paths)? {
                still_running = false;
                break;
            }
            thread::sleep(START_DELAY);
        }
        if still_running {
            bail!(
                "Yeet MCP daemon owns port {port}, but it did not become ready; see {}",
                paths.log.display()
            );
        }
    }
    let mut config = load_daemon_config(port)?.unwrap_or(DaemonConfig::default_for(port)?);
    apply_overrides(&mut config, &overrides)?;
    let generated_key = prepare_auth(&config, overrides.auth_mode)?;
    validate_security(&config)?;
    save_daemon_config(&config)?;

    ensure_bind_available(&config.bind_host, config.port).with_context(|| {
        format!(
            "cannot start Yeet MCP daemon because {}:{} is already in use",
            config.bind_host, config.port
        )
    })?;
    let _ = fs::remove_file(&paths.control);
    let executable = std::env::current_exe().context("locate Yeet executable")?;
    let log = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&paths.log)
        .with_context(|| format!("open MCP daemon log {}", paths.log.display()))?;
    let log_err = log.try_clone()?;
    let mut command = Command::new(executable);
    command
        .arg("mcpserver")
        .arg("__daemon")
        .arg("--port")
        .arg(port.to_string())
        .stdin(Stdio::null())
        .stdout(Stdio::from(log))
        .stderr(Stdio::from(log_err));
    let mut child = spawn_detached(&mut command).context("start Yeet MCP daemon")?;
    for _ in 0..START_RETRIES {
        if let Some(status) = daemon_status(port)? {
            return Ok(format_launch(&status, generated_key.as_deref(), false));
        }
        if let Some(exit) = child.try_wait()? {
            if let Some(status) = daemon_status(port)? {
                return Ok(format_launch(&status, generated_key.as_deref(), true));
            }
            if daemon_owner_is_running(&paths)? {
                thread::sleep(START_DELAY);
                continue;
            }
            bail!(
                "Yeet MCP daemon exited during startup ({exit}); see {}",
                paths.log.display()
            );
        }
        thread::sleep(START_DELAY);
    }
    bail!(
        "Yeet MCP daemon did not become ready; see {}",
        paths.log.display()
    )
}

fn run_command(args: &[String]) -> Result<String> {
    let overrides = parse_server_overrides(args)?;
    let port = overrides.port.unwrap_or(DEFAULT_PORT);
    let paths = DaemonPaths::new(port)?;
    if daemon_status(port)?.is_some() || daemon_owner_is_running(&paths)? {
        bail!("an MCP daemon is already managed on port {port}; stop it before foreground run");
    }
    let mut config = load_daemon_config(port)?.unwrap_or(DaemonConfig::default_for(port)?);
    apply_overrides(&mut config, &overrides)?;
    let generated_key = prepare_auth(&config, overrides.auth_mode)?;
    validate_security(&config)?;
    save_daemon_config(&config)?;
    if let Some(key) = generated_key {
        eprintln!("Generated MCP access/authorization key (store it now):\n{key}");
    }
    run_daemon(port)?;
    Ok(String::new())
}

fn restart_command(args: &[String]) -> Result<String> {
    let overrides = parse_server_overrides(args)?;
    let port = overrides.port.unwrap_or(DEFAULT_PORT);
    let _ = stop_daemon(port)?;
    start_command(args)
}

fn status_command(args: &[String]) -> Result<String> {
    let port = parse_port_only(args)?;
    match daemon_status(port)? {
        Some(status) => Ok(format_status(&status, false)),
        None => Ok(format!("Yeet MCP daemon is not running on port {port}")),
    }
}

fn stop_command(args: &[String]) -> Result<String> {
    let port = parse_port_only(args)?;
    if stop_daemon(port)? {
        Ok(format!("Stopped Yeet MCP daemon on port {port}"))
    } else {
        Ok(format!("Yeet MCP daemon is not running on port {port}"))
    }
}

fn attach_command(args: &[String]) -> Result<String> {
    let (port, args) = split_leading_port(args)?;
    let transport = args
        .first()
        .map(String::as_str)
        .ok_or_else(|| anyhow!(
            "Usage: yeet mcpserver attach [--port PORT] stdio NAME COMMAND [ARGS...]\n       yeet mcpserver attach [--port PORT] http NAME URL [--header Name=Value]..."
        ))?;

    let server = match transport {
        "stdio" => {
            if args.len() < 3 {
                bail!("Usage: yeet mcpserver attach [--port PORT] stdio NAME COMMAND [ARGS...]");
            }
            McpServerConfiguration {
                name: args[1].clone(),
                transport: "stdio".into(),
                command: Some(args[2].clone()),
                args: Some(args[3..].to_vec()),
                env: None,
                cwd: None,
                url: None,
                headers: None,
            }
        }
        "http" => {
            if args.len() < 3 {
                bail!(
                    "Usage: yeet mcpserver attach [--port PORT] http NAME URL [--header Name=Value]..."
                );
            }
            let mut headers = HashMap::new();
            let mut index = 3;
            while index < args.len() {
                if args[index] != "--header" || index + 1 >= args.len() {
                    bail!(
                        "Usage: yeet mcpserver attach [--port PORT] http NAME URL [--header Name=Value]..."
                    );
                }
                let (name, value) = args[index + 1]
                    .split_once('=')
                    .ok_or_else(|| anyhow!("MCP header must use Name=Value"))?;
                let name = name.trim();
                if name.is_empty() {
                    bail!("MCP header name cannot be empty");
                }
                headers.insert(name.to_owned(), value.to_owned());
                index += 2;
            }
            McpServerConfiguration {
                name: args[1].clone(),
                transport: "http".into(),
                command: None,
                args: None,
                env: None,
                cwd: None,
                url: Some(args[2].clone()),
                headers: (!headers.is_empty()).then_some(headers),
            }
        }
        _ => bail!("MCP attachment transport must be stdio or http"),
    };

    let request = format!("attach {}", serde_json::to_string(&server)?);
    control_response(port, &request)
}

fn detach_command(args: &[String]) -> Result<String> {
    let (port, args) = split_leading_port(args)?;
    if args.len() != 1 {
        bail!("Usage: yeet mcpserver detach [--port PORT] NAME");
    }
    control_response(port, &format!("detach {}", args[0]))
}

fn attachments_command(args: &[String]) -> Result<String> {
    let port = parse_port_only(args)?;
    if let Some(response) = control_request(port, "attachments")? {
        if let Some(error) = response.strip_prefix("error: ") {
            bail!("{error}");
        }
        return Ok(response);
    }
    let registry = attachments::AttachmentRegistry::open(DaemonPaths::new(port)?.external)?;
    format_external_snapshot(port, registry.snapshot()?)
}

fn import_command(args: &[String]) -> Result<String> {
    let (port, args) = split_leading_port(args)?;
    if args.len() != 1 {
        bail!("Usage: yeet mcpserver import [--port PORT] FILE");
    }
    let source = PathBuf::from(&args[0]);
    let servers = attachments::import_standard_config(&source)?;
    if servers.is_empty() {
        bail!("MCP config {} contains no mcpServers", source.display());
    }

    if daemon_status(port)?.is_some() {
        let payload = serde_json::to_string(&servers)?;
        return control_response(port, &format!("import {payload}"));
    }

    let registry = attachments::AttachmentRegistry::open(DaemonPaths::new(port)?.external)?;
    let imported = servers.len();
    let update = registry.attach_many(servers)?;
    Ok(format!(
        "Imported {imported} external MCP server(s) for Yeet daemon port {port}; {} changed, {} configured",
        update.changed, update.total
    ))
}

fn format_external_snapshot(
    port: u16,
    snapshot: attachments::AttachmentSnapshot,
) -> Result<String> {
    let servers = snapshot
        .servers
        .into_iter()
        .map(|server| {
            json!({
                "name": server.name,
                "transport": server.transport,
                "command": server.command,
                "args": server.args,
                "cwd": server.cwd,
                "url": server.url,
            })
        })
        .collect::<Vec<_>>();
    Ok(serde_json::to_string_pretty(&json!({
        "port": port,
        "generation": snapshot.generation,
        "servers": servers,
    }))?)
}

fn split_leading_port(args: &[String]) -> Result<(u16, &[String])> {
    if args.first().is_some_and(|value| value == "--port") {
        if args.len() < 2 {
            bail!("--port requires a value");
        }
        Ok((parse_port_value(args.get(1))?, &args[2..]))
    } else {
        Ok((DEFAULT_PORT, args))
    }
}

fn control_response(port: u16, command: &str) -> Result<String> {
    let Some(response) = control_request(port, command)? else {
        bail!("Yeet MCP daemon is not running on port {port}");
    };
    if let Some(error) = response.strip_prefix("error: ") {
        bail!("{error}");
    }
    Ok(response)
}

fn list_command(args: &[String]) -> Result<String> {
    if !args.is_empty() {
        bail!("Usage: yeet mcpserver list");
    }
    let directory = ConfigStore::default().directory.join("mcpserver");
    if !directory.exists() {
        return Ok("No configured MCP daemons".into());
    }
    let mut ports = Vec::new();
    for entry in fs::read_dir(directory)? {
        let entry = entry?;
        let name = entry.file_name();
        let name = name.to_string_lossy();
        let Some(value) = name
            .strip_prefix("daemon-")
            .and_then(|value| value.strip_suffix(".json"))
        else {
            continue;
        };
        if let Ok(port) = value.parse::<u16>() {
            ports.push(port);
        }
    }
    ports.sort_unstable();
    ports.dedup();
    if ports.is_empty() {
        return Ok("No configured MCP daemons".into());
    }
    let mut lines = Vec::new();
    for port in ports {
        if let Some(status) = daemon_status(port)? {
            lines.push(format!(
                "{}\trunning\t{}\t{}",
                port, status.address, status.auth_mode
            ));
        } else if let Some(config) = load_daemon_config(port)? {
            lines.push(format!(
                "{}\tstopped\t{}:{}",
                port, config.bind_host, config.port
            ));
        }
    }
    Ok(lines.join("\n"))
}

fn config_command(args: &[String]) -> Result<String> {
    let port = parse_port_only(args)?;
    let config = load_daemon_config(port)?.unwrap_or(DaemonConfig::default_for(port)?);
    let auth = AuthStore::new(port)?.status()?;
    Ok(serde_json::to_string_pretty(&json!({
        "bind": config.bind_host,
        "port": config.port,
        "workspace": config.default_workspace,
        "publicUrl": config.public_url,
        "auth": {
            "mode":auth.mode.as_str(),
            "keyEnabled":auth.key_enabled,
            "oauthEnabled":auth.oauth_enabled
        },
        "running": daemon_status(port)?.is_some(),
        "log": DaemonPaths::new(port)?.log,
    }))?)
}

fn auth_command(args: &[String]) -> Result<String> {
    let Some(category) = args.first().map(String::as_str) else {
        bail!("Usage: yeet mcpserver auth [status|mode|key|oauth] ...");
    };
    match category {
        "status" => {
            let port = parse_port_only(&args[1..])?;
            let status = AuthStore::new(port)?.status()?;
            Ok(format!(
                "Port: {port}\nMode: {}\nAccess key: {}\nOAuth: {}",
                status.mode.as_str(),
                if status.key_enabled {
                    "enabled"
                } else {
                    "disabled"
                },
                if status.oauth_enabled {
                    "enabled"
                } else {
                    "disabled"
                }
            ))
        }
        "mode" => {
            let mode = args.get(1).ok_or_else(|| {
                anyhow!("Usage: yeet mcpserver auth mode key|oauth|none [--port PORT]")
            })?;
            let mode = AuthMode::parse(mode)?;
            let port = parse_port_only(&args[2..])?;
            AuthStore::new(port)?.set_mode(mode)?;
            Ok(format!(
                "MCP authentication mode on port {port}: {}",
                mode.as_str()
            ))
        }
        "key" => {
            let action = args.get(1).map(String::as_str).ok_or_else(|| {
                anyhow!("Usage: yeet mcpserver auth key generate|set|clear [--port PORT]")
            })?;
            let port = parse_port_only(&args[2..])?;
            let store = AuthStore::new(port)?;
            match action {
                "generate" => {
                    let key = store.generate_key()?;
                    Ok(format!(
                        "MCP access/authorization key for port {port}:\n{key}\nStore this key now; Yeet only keeps its Argon2 hash."
                    ))
                }
                "set" => {
                    let key = read_access_key()?;
                    store.set_key(&key)?;
                    Ok(format!(
                        "MCP access/authorization key updated for port {port}"
                    ))
                }
                "clear" => {
                    store.clear_key()?;
                    Ok(format!(
                        "MCP access key removed and auth disabled on port {port}"
                    ))
                }
                _ => bail!("Usage: yeet mcpserver auth key generate|set|clear [--port PORT]"),
            }
        }
        "oauth" => {
            let action = args.get(1).map(String::as_str).ok_or_else(|| {
                anyhow!("Usage: yeet mcpserver auth oauth enable|disable|status [--port PORT]")
            })?;
            let port = parse_port_only(&args[2..])?;
            let store = AuthStore::new(port)?;
            match action {
                "enable" => {
                    let config =
                        load_daemon_config(port)?.unwrap_or(DaemonConfig::default_for(port)?);
                    validate_oauth_transport(&config)?;
                    store.set_oauth_enabled(true)?;
                    Ok(format!(
                        "OAuth enabled alongside {} auth on port {port}",
                        store.status()?.mode.as_str()
                    ))
                }
                "disable" => {
                    store.set_oauth_enabled(false)?;
                    Ok(format!("Additive OAuth disabled on port {port}"))
                }
                "status" => Ok(format!(
                    "OAuth on port {port}: {}",
                    if store.status()?.oauth_enabled {
                        "enabled"
                    } else {
                        "disabled"
                    }
                )),
                _ => bail!("Usage: yeet mcpserver auth oauth enable|disable|status [--port PORT]"),
            }
        }
        _ => bail!("Usage: yeet mcpserver auth [status|mode|key|oauth] ..."),
    }
}

fn daemon_child_command(args: &[String]) -> Result<String> {
    let port = parse_port_only(args)?;
    run_daemon(port)?;
    Ok(String::new())
}

struct DaemonOwnerLock {
    file: fs::File,
}

impl DaemonOwnerLock {
    fn acquire(path: &Path, port: u16) -> Result<Self> {
        let file = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(path)
            .with_context(|| format!("open MCP daemon owner lock {}", path.display()))?;
        set_private_file(path)?;
        match file.try_lock_exclusive() {
            Ok(()) => Ok(Self { file }),
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                bail!("another Yeet MCP daemon is already active on port {port}")
            }
            Err(error) => Err(error).context("lock Yeet MCP daemon owner"),
        }
    }
}

impl Drop for DaemonOwnerLock {
    fn drop(&mut self) {
        let _ = self.file.unlock();
    }
}

fn daemon_owner_is_running(paths: &DaemonPaths) -> Result<bool> {
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(&paths.supervisor_lock)
        .with_context(|| {
            format!(
                "open MCP daemon owner lock {}",
                paths.supervisor_lock.display()
            )
        })?;
    set_private_file(&paths.supervisor_lock)?;
    match file.try_lock_exclusive() {
        Ok(()) => {
            file.unlock()?;
            Ok(false)
        }
        Err(error) if error.kind() == io::ErrorKind::WouldBlock => Ok(true),
        Err(error) => Err(error).context("inspect Yeet MCP daemon owner lock"),
    }
}

fn run_daemon(port: u16) -> Result<()> {
    let paths = DaemonPaths::new(port)?;
    let _owner = DaemonOwnerLock::acquire(&paths.supervisor_lock, port)?;
    let config = load_daemon_config(port)?
        .ok_or_else(|| anyhow!("MCP daemon config for port {port} does not exist"))?;
    validate_security(&config)?;
    attachments::initialize(paths.external.clone())?;
    let auth_store = AuthStore::new(port)?;
    let server = HttpServer::bind(
        HttpOptions {
            bind_host: config.bind_host.clone(),
            port: config.port,
            default_workspace: config.default_workspace.clone(),
            restrict_workspace: config.restrict_workspace,
            public_url: config.public_url()?,
        },
        auth_store.clone(),
    )?;
    let auth = auth_store.status()?;
    let executable = std::env::current_exe().context("locate Yeet executable")?;
    let startup_sha256 = binary_sha256(&executable)?;
    let status = DaemonStatus {
        address: server.address().to_string(),
        port,
        public_url: server.public_url().to_string(),
        default_workspace: config.default_workspace.display().to_string(),
        restrict_workspace: config.restrict_workspace,
        auth_mode: auth.mode.as_str().into(),
        key_enabled: auth.key_enabled,
        oauth_enabled: auth.oauth_enabled,
        log: paths.log.display().to_string(),
        pid: Some(std::process::id()),
        binary_sha256: Some(startup_sha256.clone()),
        owned_children: Vec::new(),
    };
    let stop = Arc::new(AtomicBool::new(false));
    let control = DaemonControl::start(port, status, Arc::clone(&stop))?;
    // Do not hot-restart a live MCP daemon when the executable is replaced.
    // Existing HTTP requests may still be running inside worker threads; exiting
    // the process here tears those connections down and upstream MCP bridges
    // surface the reset as HTTP 502. `mcpserver start` already compares the
    // recorded build hash and performs an explicit restart when requested.
    let result = server.serve(Arc::clone(&stop));
    stop.store(true, Ordering::Release);
    drop(control);
    result
}

fn prepare_auth(config: &DaemonConfig, requested: Option<AuthMode>) -> Result<Option<String>> {
    let store = AuthStore::new(config.port)?;
    let mut status = store.status()?;
    let target = requested.unwrap_or(status.mode);
    let generated = if matches!(target, AuthMode::Key | AuthMode::Oauth) && !status.key_enabled {
        let key = store.generate_key()?;
        status = store.status()?;
        Some(key)
    } else {
        None
    };
    if status.mode != target {
        store.set_mode(target)?;
    }
    Ok(generated)
}

fn validate_security(config: &DaemonConfig) -> Result<()> {
    let auth = AuthStore::new(config.port)?.status()?;
    if auth.mode == AuthMode::None && !is_loopback_host(&config.bind_host) {
        bail!("unauthenticated MCP daemons may only bind to localhost/loopback");
    }
    if auth.oauth_enabled {
        validate_oauth_transport(config)?;
    }
    if matches!(auth.mode, AuthMode::Key | AuthMode::Oauth) && !auth.key_enabled {
        bail!("MCP authentication requires an access key");
    }
    if auth.oauth_enabled && !auth.key_enabled {
        bail!("OAuth requires an MCP access key for authorization approval");
    }
    Ok(())
}

fn validate_oauth_transport(config: &DaemonConfig) -> Result<()> {
    if !is_loopback_host(&config.bind_host) && config.public_url.is_none() {
        bail!("OAuth on a non-loopback bind requires --public-url https://host.example/mcp");
    }
    if let Some(public_url) = config.public_url()?
        && public_url.scheme() != "https"
        && !public_url.host_str().is_some_and(is_loopback_host)
    {
        bail!("OAuth public URLs must use HTTPS except for localhost/loopback testing");
    }
    Ok(())
}

fn apply_overrides(config: &mut DaemonConfig, overrides: &ServerOverrides) -> Result<()> {
    if let Some(port) = overrides.port {
        config.port = port;
    }
    if let Some(bind) = &overrides.bind_host {
        config.bind_host = bind.clone();
    }
    if let Some(workspace) = overrides.workspace.as_deref() {
        config.default_workspace = resolve_workspace_path(&current_workspace()?, workspace)?;
    } else {
        config.default_workspace = config
            .default_workspace
            .canonicalize()
            .with_context(|| format!("resolve workspace {}", config.default_workspace.display()))?;
    }
    if let Some(restrict_workspace) = overrides.restrict_workspace {
        config.restrict_workspace = restrict_workspace;
    }
    if let Some(public_url) = &overrides.public_url {
        let url = Url::parse(public_url).context("invalid --public-url")?;
        if !matches!(url.scheme(), "http" | "https") {
            bail!("--public-url must use http or https");
        }
        config.public_url = Some(url.to_string());
    }
    Ok(())
}

fn parse_server_overrides(args: &[String]) -> Result<ServerOverrides> {
    let mut result = ServerOverrides::default();
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--port" => {
                index += 1;
                result.port = Some(parse_port_value(args.get(index))?);
            }
            "--bind" => {
                index += 1;
                let value = args
                    .get(index)
                    .ok_or_else(|| anyhow!("--bind requires a host"))?;
                if value.trim().is_empty() {
                    bail!("--bind host cannot be empty");
                }
                result.bind_host = Some(value.trim().to_owned());
            }
            "--workspace" => {
                index += 1;
                result.workspace = Some(
                    args.get(index)
                        .ok_or_else(|| anyhow!("--workspace requires a path"))?
                        .clone(),
                );
            }
            "--restrict-workspace" => {
                if result.restrict_workspace.replace(true).is_some() {
                    bail!("workspace restriction was specified more than once");
                }
            }
            "--no-restrict-workspace" => {
                if result.restrict_workspace.replace(false).is_some() {
                    bail!("workspace restriction was specified more than once");
                }
            }
            "--public-url" => {
                index += 1;
                result.public_url = Some(
                    args.get(index)
                        .ok_or_else(|| anyhow!("--public-url requires a URL"))?
                        .clone(),
                );
            }
            "--auth" => {
                index += 1;
                result.auth_mode =
                    Some(AuthMode::parse(args.get(index).ok_or_else(|| {
                        anyhow!("--auth requires key, oauth, or none")
                    })?)?);
            }
            value => bail!("unknown mcpserver option: {value}"),
        }
        index += 1;
    }
    Ok(result)
}

fn parse_port_only(args: &[String]) -> Result<u16> {
    if args.is_empty() {
        return Ok(DEFAULT_PORT);
    }
    if args.len() != 2 || args[0] != "--port" {
        bail!("expected optional --port PORT");
    }
    parse_port_value(args.get(1))
}

fn parse_port_value(value: Option<&String>) -> Result<u16> {
    let value = value.ok_or_else(|| anyhow!("--port requires a value"))?;
    let port: u16 = value
        .parse()
        .map_err(|_| anyhow!("invalid port: {value}"))?;
    if port == 0 {
        bail!("daemon port must be between 1 and 65535");
    }
    Ok(port)
}

fn config_path(port: u16) -> Result<PathBuf> {
    Ok(DaemonPaths::new(port)?.config)
}

fn load_daemon_config(port: u16) -> Result<Option<DaemonConfig>> {
    let path = config_path(port)?;
    let bytes = match fs::read(&path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    let config: DaemonConfig = serde_json::from_slice(&bytes)
        .with_context(|| format!("decode MCP daemon config {}", path.display()))?;
    if config.version != 1 || config.port != port {
        bail!("invalid MCP daemon config for port {port}");
    }
    Ok(Some(config))
}

fn save_daemon_config(config: &DaemonConfig) -> Result<()> {
    let path = config_path(config.port)?;
    let mut bytes = serde_json::to_vec_pretty(config)?;
    bytes.push(b'\n');
    fs::write(&path, bytes)?;
    set_private_file(&path)?;
    Ok(())
}

fn daemon_status(port: u16) -> Result<Option<DaemonStatus>> {
    let Some(response) = control_request(port, "status")? else {
        return Ok(None);
    };
    if response.trim().is_empty() {
        return Ok(None);
    }
    serde_json::from_str(&response)
        .map(Some)
        .with_context(|| format!("decode MCP daemon status on port {port}"))
}

fn daemon_uses_current_binary(status: &DaemonStatus) -> Result<bool> {
    let Some(running) = status.binary_sha256.as_deref() else {
        // Status payloads from older Yeet builds do not carry a build identity.
        // A newly installed CLI should treat those daemons as stale and replace
        // them rather than mixing old HTTP code with new stdio children.
        return Ok(false);
    };
    Ok(running == current_binary_sha256()?)
}

fn current_binary_sha256() -> Result<String> {
    let executable = std::env::current_exe().context("locate Yeet executable")?;
    binary_sha256(&executable)
}

fn binary_sha256(path: &Path) -> Result<String> {
    let mut file =
        fs::File::open(path).with_context(|| format!("open Yeet executable {}", path.display()))?;
    let mut digest = Sha256::new();
    let mut buffer = [0_u8; 64 * 1024];
    loop {
        let read = file
            .read(&mut buffer)
            .with_context(|| format!("hash Yeet executable {}", path.display()))?;
        if read == 0 {
            break;
        }
        digest.update(&buffer[..read]);
    }
    Ok(format!("{:x}", digest.finalize()))
}

fn stop_daemon(port: u16) -> Result<bool> {
    let paths = DaemonPaths::new(port)?;
    let mut stop_requested = false;
    let mut saw_managed_server = daemon_owner_is_running(&paths)?;
    for _ in 0..START_RETRIES {
        if !stop_requested && control_request(port, "stop")?.is_some() {
            stop_requested = true;
            saw_managed_server = true;
        }
        let supervisor_running = daemon_owner_is_running(&paths)?;
        if !supervisor_running && daemon_status(port)?.is_none() {
            if stop_requested || saw_managed_server {
                return Ok(true);
            }
            return Ok(false);
        }
        thread::sleep(START_DELAY);
    }
    bail!(
        "Yeet MCP daemon on port {port} did not stop; see {}",
        DaemonPaths::new(port)?.log.display()
    )
}

fn control_request(port: u16, command: &str) -> Result<Option<String>> {
    let path = DaemonPaths::new(port)?.control;
    let mut stream = match connect_local(&path) {
        Ok(stream) => stream,
        Err(error)
            if matches!(
                error.kind(),
                io::ErrorKind::NotFound
                    | io::ErrorKind::ConnectionRefused
                    | io::ErrorKind::ConnectionReset
            ) =>
        {
            return Ok(None);
        }
        Err(error) => return Err(error.into()),
    };
    stream.set_read_timeout(Some(CONTROL_TIMEOUT))?;
    stream.set_write_timeout(Some(CONTROL_TIMEOUT))?;
    stream.write_all(command.as_bytes())?;
    stream.write_all(b"\n")?;
    stream.flush()?;
    stream.shutdown(Shutdown::Write)?;
    let mut response = String::new();
    stream.read_to_string(&mut response)?;
    Ok(Some(response.trim().to_owned()))
}

struct DaemonControl {
    stop: Arc<AtomicBool>,
    shutdown: Arc<AtomicBool>,
    socket: PathBuf,
    thread: Option<JoinHandle<()>>,
}

impl DaemonControl {
    fn start(port: u16, status: DaemonStatus, stop: Arc<AtomicBool>) -> Result<Self> {
        let paths = DaemonPaths::new(port)?;
        if paths.control.exists() {
            let _ = fs::remove_file(&paths.control);
        }
        let listener = bind_local(&paths.control)
            .with_context(|| format!("bind MCP control socket {}", paths.control.display()))?;
        set_private_file(&paths.control)?;
        listener.set_nonblocking(true)?;
        let thread_stop = Arc::clone(&stop);
        let shutdown = Arc::new(AtomicBool::new(false));
        let thread_shutdown = Arc::clone(&shutdown);
        let thread = thread::Builder::new()
            .name(format!("yeet-mcp-control-{port}"))
            .spawn(move || {
                while !thread_shutdown.load(Ordering::Acquire) {
                    match listener.accept() {
                        Ok((mut stream, _)) => {
                            let _ = stream.set_read_timeout(Some(CONTROL_TIMEOUT));
                            let mut request = String::new();
                            let _ = stream.read_to_string(&mut request);
                            let request = request.trim();
                            if let Some(payload) = request.strip_prefix("attach ") {
                                let response = serde_json::from_str::<McpServerConfiguration>(payload)
                                    .map_err(anyhow::Error::from)
                                    .and_then(|server| {
                                        let name = server.name.clone();
                                        attachments::global()
                                            .attach(server)
                                            .map(|changed| {
                                                if changed {
                                                    format!("Attached MCP server {name} to Yeet daemon on port {port}")
                                                } else {
                                                    format!("MCP server {name} is already attached on port {port}")
                                                }
                                            })
                                    });
                                match response {
                                    Ok(response) => {
                                        let _ = writeln!(stream, "{response}");
                                    }
                                    Err(error) => {
                                        let _ = writeln!(stream, "error: {error}");
                                    }
                                }
                            } else if let Some(payload) = request.strip_prefix("import ") {
                                let response = serde_json::from_str::<Vec<McpServerConfiguration>>(payload)
                                    .map_err(anyhow::Error::from)
                                    .and_then(|servers| {
                                        let imported = servers.len();
                                        attachments::global()
                                            .attach_many(servers)
                                            .map(|update| {
                                                format!(
                                                    "Imported {imported} external MCP server(s) for Yeet daemon port {port}; {} changed, {} configured",
                                                    update.changed, update.total
                                                )
                                            })
                                    });
                                match response {
                                    Ok(response) => {
                                        let _ = writeln!(stream, "{response}");
                                    }
                                    Err(error) => {
                                        let _ = writeln!(stream, "error: {error}");
                                    }
                                }
                            } else if let Some(name) = request.strip_prefix("detach ") {
                                let name = name.trim();
                                if name.is_empty() {
                                    let _ = writeln!(stream, "error: detach requires a server name");
                                } else {
                                    match attachments::global().detach(name) {
                                        Ok(true) => {
                                            let _ = writeln!(
                                                stream,
                                                "Detached MCP server {name} from Yeet daemon on port {port}"
                                            );
                                        }
                                        Ok(false) => {
                                            let _ = writeln!(
                                                stream,
                                                "MCP server {name} is not attached on port {port}"
                                            );
                                        }
                                        Err(error) => {
                                            let _ = writeln!(stream, "error: {error}");
                                        }
                                    }
                                }
                            } else if request == "attachments" {
                                let response = attachments::global()
                                    .snapshot()
                                    .and_then(|snapshot| format_external_snapshot(port, snapshot));
                                match response {
                                    Ok(response) => {
                                        let _ = writeln!(stream, "{response}");
                                    }
                                    Err(error) => {
                                        let _ = writeln!(stream, "error: {error}");
                                    }
                                }
                            } else {
                                match request {
                                    "status" => {
                                        let mut current = status.clone();
                                        if let Ok(auth) =
                                            AuthStore::new(port).and_then(|store| store.status())
                                        {
                                            current.auth_mode = auth.mode.as_str().into();
                                            current.key_enabled = auth.key_enabled;
                                            current.oauth_enabled = auth.oauth_enabled;
                                        }
                                        current.owned_children = tracked_children_snapshot()
                                            .into_iter()
                                            .map(|child| format!("{}:{}", child.role, child.pid))
                                            .collect();
                                        let status_json = serde_json::to_string(&current)
                                            .unwrap_or_else(|_| "{}".into());
                                        let _ = writeln!(stream, "{status_json}");
                                    }
                                    "stop" => {
                                        thread_stop.store(true, Ordering::Release);
                                        let _ = writeln!(stream, "stopping");
                                    }
                                    _ => {
                                        let _ = writeln!(stream, "error: unknown command");
                                    }
                                }
                            }
                        }
                        Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                            thread::sleep(Duration::from_millis(20));
                        }
                        Err(_) => break,
                    }
                }
            })?;
        Ok(Self {
            stop,
            shutdown,
            socket: paths.control,
            thread: Some(thread),
        })
    }
}

impl Drop for DaemonControl {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        self.shutdown.store(true, Ordering::Release);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
        let _ = fs::remove_file(&self.socket);
    }
}

fn format_status(status: &DaemonStatus, already_running: bool) -> String {
    let children = if status.owned_children.is_empty() {
        "none".to_owned()
    } else {
        status.owned_children.join(", ")
    };
    let mut value = format!(
        "Yeet MCP daemon{}\nURL: {}\nBind: {}\nPort: {}\nWorkspace: {}\nWorkspace restriction: {}\nAuth: {}\nOAuth: {}\nOwned children: {}\nLog: {}",
        if already_running {
            " already running"
        } else {
            ""
        },
        status.public_url,
        status.address,
        status.port,
        status.default_workspace,
        if status.restrict_workspace {
            "enabled"
        } else {
            "disabled"
        },
        status.auth_mode,
        if status.oauth_enabled {
            "enabled"
        } else {
            "disabled"
        },
        children,
        status.log
    );
    if let Some(pid) = status.pid {
        value.push_str(&format!("\nPID: {pid}"));
    }
    if let Some(hash) = status.binary_sha256.as_deref() {
        value.push_str(&format!("\nBuild: {}", &hash[..hash.len().min(12)]));
    }
    value
}

fn format_launch(
    status: &DaemonStatus,
    generated_key: Option<&str>,
    already_running: bool,
) -> String {
    let mut value = format_status(status, already_running);
    if let Some(key) = generated_key {
        value.push_str(&format!(
            "\nGenerated access/authorization key (store it now; only its Argon2 hash is kept):\n{key}"
        ));
    }
    value
}

fn read_access_key() -> Result<String> {
    let key = if io::stdin().is_terminal() {
        let first = rpassword::prompt_password("MCP access/authorization key: ")?;
        let second = rpassword::prompt_password("Confirm MCP access/authorization key: ")?;
        if first != second {
            bail!("MCP access keys did not match");
        }
        first
    } else {
        let mut value = String::new();
        io::stdin().read_to_string(&mut value)?;
        value.trim_end_matches(['\r', '\n']).to_owned()
    };
    if key.is_empty() {
        bail!("MCP access key cannot be empty");
    }
    Ok(key)
}

fn is_loopback_host(host: &str) -> bool {
    matches!(host, "localhost" | "127.0.0.1" | "::1")
        || host
            .parse::<std::net::IpAddr>()
            .is_ok_and(|address| address.is_loopback())
}
```

#### `src/mcp_server/http.rs`
```rust
use std::{
    collections::{HashMap, HashSet, VecDeque},
    io::{Read, Write},
    net::{SocketAddr, TcpListener, TcpStream, ToSocketAddrs},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
        mpsc::{self, SyncSender},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Value, json};
use socket2::{Domain, Protocol, Socket, Type};
use url::{Url, form_urlencoded};
use uuid::Uuid;

use super::{
    MODERN_PROTOCOL_VERSION,
    auth::{AuthStore, OAuthRuntime},
    mcp_json_nesting_within_limit,
    trace::runtime_request_summary,
};

mod auth_support;
mod runtime_support;
mod wire;

use auth_support::{
    attach_protocol_version, authorization_page, browser_origin_allowed, ensure_oauth_mode,
    mcp_authorized, payload_contains_method, unauthorized_response,
};
use runtime_support::{JsonRpcErrorShape, mcp_jsonrpc_error_response};
use wire::{
    HttpRequest, HttpResponse, inferred_public_url, issuer_for_resource, normalize_public_url,
    parse_form, read_request, split_target, write_response,
};

const MAX_HEADER_BYTES: usize = 64 * 1024;
const MAX_BODY_BYTES: usize = 8 * 1024 * 1024;
const CONNECTION_TIMEOUT: Duration = Duration::from_secs(30);
const HTTP_WORKER_STACK_BYTES: usize = 4 * 1024 * 1024;
const MAX_HTTP_WORKERS: usize = 64;
// MCP runtimes are demand-driven rather than count-capped. Idle runtime threads
// are retired by TTL, so bursts can scale without rejecting valid workflows.
static ACTIVE_MCP_RUNTIME_THREADS: AtomicUsize = AtomicUsize::new(0);
const MAX_LEGACY_AFFINITY_HANDLES: usize = 8192;
const MCP_LEGACY_RUNTIME_IDLE_TTL: Duration = Duration::from_secs(5 * 60);
const MCP_LEGACY_RUNTIME_REAP_INTERVAL: Duration = Duration::from_secs(30);
const MCP_LEGACY_HANDLE_IDLE_TTL: Duration = Duration::from_secs(30 * 60);
const MCP_LEGACY_STICKY_IDLE_TTL: Duration = Duration::from_secs(30 * 60);
const MCP_SESSION_IDLE_TTL: Duration = Duration::from_secs(30 * 60);
const MCP_RUNTIME_FIXED_LANE_WAIT_TIMEOUT: Duration = Duration::from_secs(15);
const MCP_RUNTIME_LANE_RETRY_DELAY: Duration = Duration::from_millis(10);
const MCP_RUNTIME_INITIALIZE_TIMEOUT: Duration = Duration::from_secs(15);
const MCP_RUNTIME_THREAD_STACK_BYTES: usize = 8 * 1024 * 1024;
const MCP_RUNTIME_UNAVAILABLE_ERROR_CODE: i64 = -32001;
const MCP_SESSION_HEADER: &str = "mcp-session-id";

struct RuntimeThreadPermit;

impl RuntimeThreadPermit {
    fn acquire() -> Self {
        ACTIVE_MCP_RUNTIME_THREADS.fetch_add(1, Ordering::AcqRel);
        Self
    }
}

impl Drop for RuntimeThreadPermit {
    fn drop(&mut self) {
        ACTIVE_MCP_RUNTIME_THREADS.fetch_sub(1, Ordering::AcqRel);
    }
}

#[derive(Debug, Clone)]
pub(super) struct HttpOptions {
    pub bind_host: String,
    pub port: u16,
    pub default_workspace: PathBuf,
    pub restrict_workspace: bool,
    pub public_url: Option<Url>,
}

pub(super) struct HttpServer {
    listener: TcpListener,
    address: SocketAddr,
    public_url: Url,
    issuer: Url,
    runtimes: Arc<McpRuntimeManager>,
    oauth: OAuthRuntime,
}

impl HttpServer {
    pub(super) fn bind(options: HttpOptions, auth_store: AuthStore) -> Result<Self> {
        let listener = bind_reusable(&options.bind_host, options.port)?;
        listener.set_nonblocking(true)?;
        let address = listener.local_addr()?;
        let public_url = match options.public_url {
            Some(url) => normalize_public_url(url)?,
            None => inferred_public_url(&options.bind_host, address)?,
        };
        let issuer = issuer_for_resource(&public_url)?;
        let oauth = OAuthRuntime::new(auth_store, issuer.clone(), public_url.clone())?;
        let runtimes = Arc::new(McpRuntimeManager::new(
            options.default_workspace,
            options.restrict_workspace,
        )?);
        Ok(Self {
            listener,
            address,
            public_url,
            issuer,
            runtimes,
            oauth,
        })
    }

    pub(super) fn address(&self) -> SocketAddr {
        self.address
    }

    pub(super) fn public_url(&self) -> &Url {
        &self.public_url
    }

    pub(super) fn serve(self, stop: Arc<std::sync::atomic::AtomicBool>) -> Result<()> {
        let active_workers = Arc::new(AtomicUsize::new(0));
        let mut next_runtime_reap = Instant::now() + MCP_LEGACY_RUNTIME_REAP_INTERVAL;
        while !stop.load(std::sync::atomic::Ordering::Acquire) {
            if Instant::now() >= next_runtime_reap {
                self.runtimes.reap_idle_legacy_runtimes();
                next_runtime_reap = Instant::now() + MCP_LEGACY_RUNTIME_REAP_INTERVAL;
            }
            match self.listener.accept() {
                Ok((mut stream, _)) => {
                    let active = active_workers.fetch_add(1, Ordering::AcqRel);
                    if active >= MAX_HTTP_WORKERS {
                        active_workers.fetch_sub(1, Ordering::AcqRel);
                        eprintln!(
                            "yeet mcpserver: HTTP worker capacity reached ({MAX_HTTP_WORKERS}); returning 429"
                        );
                        let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
                        let mut response = HttpResponse::json(
                            429,
                            json!({
                                "error":"server_busy",
                                "error_description":"Yeet MCP has reached its concurrent HTTP connection limit; retry shortly"
                            }),
                        );
                        response.headers.push(("Retry-After".into(), "1".into()));
                        let _ = write_response(&mut stream, response);
                        continue;
                    }
                    let runtimes = Arc::clone(&self.runtimes);
                    let oauth = self.oauth.clone();
                    let public_url = self.public_url.clone();
                    let issuer = self.issuer.clone();
                    let active_workers_for_thread = Arc::clone(&active_workers);
                    let spawn = thread::Builder::new()
                        .name("yeet-mcp-http".into())
                        .stack_size(HTTP_WORKER_STACK_BYTES)
                        .spawn(move || {
                            let _slot = HttpWorkerSlot(active_workers_for_thread);
                            handle_connection(stream, runtimes, oauth, public_url, issuer);
                        });
                    if let Err(error) = spawn {
                        active_workers.fetch_sub(1, Ordering::AcqRel);
                        // A transient OS thread limit must not take down the
                        // listener and trigger a full daemon restart. The
                        // accepted socket was dropped with the failed worker;
                        // keep accepting once resources become available.
                        eprintln!(
                            "yeet mcpserver: could not start HTTP worker; connection dropped: {error}"
                        );
                    }
                }
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(20));
                }
                Err(error) => return Err(error.into()),
            }
        }
        Ok(())
    }
}

struct HttpWorkerSlot(Arc<AtomicUsize>);

impl Drop for HttpWorkerSlot {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

struct SessionRuntime {
    runtime: McpRuntime,
    last_used: Instant,
}

impl SessionRuntime {
    fn new(default_workspace: PathBuf, restrict_workspace: bool) -> Result<Self> {
        Ok(Self {
            runtime: McpRuntime::new(default_workspace, restrict_workspace)?,
            last_used: Instant::now(),
        })
    }

    fn handle(&mut self, payload: Value) -> Result<Option<Value>> {
        if !self.runtime.is_alive() {
            eprintln!(
                "yeet mcpserver: MCP runtime thread was not alive; restarting before request"
            );
            self.runtime.restart()?;
        }
        let result = self.runtime.handle(payload);
        self.last_used = Instant::now();
        result
    }
}

struct SessionRuntimePool {
    runtimes: RuntimeLanePool,
    last_used: Mutex<Instant>,
}

impl SessionRuntimePool {
    fn new(default_workspace: PathBuf, restrict_workspace: bool) -> Result<Self> {
        Ok(Self {
            runtimes: RuntimeLanePool::new(default_workspace, restrict_workspace)?,
            last_used: Mutex::new(Instant::now()),
        })
    }

    fn call(&self, payload: Value) -> std::result::Result<Option<Value>, RuntimeCallError> {
        if let Ok(mut last_used) = self.last_used.lock() {
            *last_used = Instant::now();
        }
        self.runtimes.call(payload)
    }

    fn add_health(&self, health: &mut RuntimeHealth) {
        self.runtimes.add_health(health);
    }

    fn is_idle_for(&self, ttl: Duration) -> bool {
        self.last_used
            .lock()
            .map(|last_used| last_used.elapsed() >= ttl)
            .unwrap_or(false)
    }

    fn has_running_shell_jobs(&self) -> bool {
        let Ok(lanes) = self.runtimes.lanes.lock() else {
            return true;
        };
        lanes.iter().any(|lane| {
            let Ok(mut slot) = lane.try_lock() else {
                return true;
            };
            slot.as_mut()
                .is_some_and(|runtime| runtime.runtime.has_running_shell_jobs())
        })
    }
}

type RuntimeLane = Arc<Mutex<Option<SessionRuntime>>>;

struct RuntimeLanePool {
    default_workspace: PathBuf,
    restrict_workspace: bool,
    lanes: Mutex<Vec<RuntimeLane>>,
    affinity: Mutex<LegacyAffinityState>,
}

#[derive(Clone, Copy)]
struct LegacyHandleAffinity {
    lane: usize,
    last_used: Instant,
}

#[derive(Clone, Copy)]
struct LegacyStickyAffinity {
    lane: usize,
    last_used: Instant,
}

#[derive(Default)]
struct LegacyAffinityState {
    handles: HashMap<String, LegacyHandleAffinity>,
    handle_order: VecDeque<String>,
    sticky: HashMap<String, LegacyStickyAffinity>,
    preferred: HashMap<String, usize>,
    next_lane: usize,
}

#[derive(Debug)]
struct LegacyRequestInfo {
    handles: Vec<String>,
    sticky_key: Option<String>,
    preferred_key: Option<String>,
}

enum LegacyRoute {
    Fixed(usize),
    Flexible(usize),
}

impl RuntimeLanePool {
    fn new(default_workspace: PathBuf, restrict_workspace: bool) -> Result<Self> {
        Ok(Self {
            default_workspace,
            restrict_workspace,
            // A cold lane is just an in-process slot. No runtime thread and no
            // provider child are created until a request actually claims it.
            lanes: Mutex::new(vec![Arc::new(Mutex::new(None))]),
            affinity: Mutex::new(LegacyAffinityState::default()),
        })
    }

    fn lanes_snapshot(&self) -> std::result::Result<Vec<RuntimeLane>, RuntimeCallError> {
        self.lanes.lock().map(|lanes| lanes.clone()).map_err(|_| {
            RuntimeCallError::Unavailable(anyhow!("MCP runtime lane table lock poisoned"))
        })
    }

    fn append_lane(&self) -> std::result::Result<(usize, RuntimeLane), RuntimeCallError> {
        let mut lanes = self.lanes.lock().map_err(|_| {
            RuntimeCallError::Unavailable(anyhow!("MCP runtime lane table lock poisoned"))
        })?;
        let lane = Arc::new(Mutex::new(None));
        let index = lanes.len();
        lanes.push(Arc::clone(&lane));
        Ok((index, lane))
    }

    fn call(&self, payload: Value) -> std::result::Result<Option<Value>, RuntimeCallError> {
        let info = legacy_request_info(&payload, &self.default_workspace);
        let lanes = self.lanes_snapshot()?;
        let lane_start = 0;
        let lane_end = lanes.len();
        let route = self.route(&info, lane_start, lane_end)?;
        let (lane, response) = match route {
            LegacyRoute::Fixed(lane) => {
                let target = lanes.get(lane).ok_or_else(|| {
                    RuntimeCallError::Unavailable(anyhow!(
                        "MCP runtime affinity references missing lane {lane}"
                    ))
                })?;
                let response = call_runtime_lane_bounded(
                    target,
                    &self.default_workspace,
                    self.restrict_workspace,
                    payload,
                    lane,
                )?;
                (lane, response)
            }
            LegacyRoute::Flexible(start) => {
                let protected_lanes = self.sticky_lanes_in_range(lane_start, lane_end)?;
                let mut payload = Some(payload);
                if let Some(result) = try_flexible_runtime(
                    &lanes,
                    &self.default_workspace,
                    self.restrict_workspace,
                    &mut payload,
                    lane_start..lane_end,
                    start,
                    &protected_lanes,
                )? {
                    result
                } else {
                    // Existing lanes are genuinely occupied. Grow only at the
                    // point where concurrent demand requires another runtime.
                    let (lane_index, target) = self.append_lane()?;
                    let response = call_runtime_lane_bounded(
                        &target,
                        &self.default_workspace,
                        self.restrict_workspace,
                        payload
                            .take()
                            .expect("payload remains available until a lane is selected"),
                        lane_index,
                    )?;
                    (lane_index, response)
                }
            }
        };
        if let Some(key) = info.preferred_key.as_ref() {
            self.affinity
                .lock()
                .map_err(|_| {
                    RuntimeCallError::Unavailable(anyhow!("legacy MCP affinity lock poisoned"))
                })?
                .preferred
                .entry(key.clone())
                .or_insert(lane);
        }
        if let Some(response) = response.as_ref() {
            self.record_response_handles(response, lane)
                .map_err(RuntimeCallError::Unavailable)?;
        }
        Ok(response)
    }

    fn route(
        &self,
        info: &LegacyRequestInfo,
        lane_start: usize,
        lane_end: usize,
    ) -> std::result::Result<LegacyRoute, RuntimeCallError> {
        debug_assert!(lane_start < lane_end);
        let lane_count = lane_end - lane_start;
        let mut affinity = self.affinity.lock().map_err(|_| {
            RuntimeCallError::Unavailable(anyhow!("legacy MCP affinity lock poisoned"))
        })?;
        let now = Instant::now();
        affinity.prune_expired_handles(now);
        affinity.prune_expired_sticky(now);
        let mut fixed_lane = None;
        for handle in &info.handles {
            let Some(binding) = affinity.handles.get_mut(handle) else {
                continue;
            };
            binding.last_used = now;
            let lane = binding.lane;
            match fixed_lane {
                None => fixed_lane = Some(lane),
                Some(existing) if existing == lane => {}
                Some(existing) => {
                    return Err(RuntimeCallError::Unavailable(anyhow!(
                        "legacy MCP request references state from multiple runtime lanes ({existing} and {lane}); re-read the affected state in one call or use MCP sessions"
                    )));
                }
            }
        }
        if let Some(lane) = fixed_lane {
            return Ok(LegacyRoute::Fixed(lane));
        }
        if let Some(key) = info.sticky_key.as_ref() {
            if let Some(binding) = affinity.sticky.get_mut(key) {
                binding.last_used = now;
                return Ok(LegacyRoute::Fixed(binding.lane));
            }
            let lane = lane_start + affinity.next_lane % lane_count;
            affinity.next_lane = affinity.next_lane.wrapping_add(1);
            affinity.sticky.insert(
                key.clone(),
                LegacyStickyAffinity {
                    lane,
                    last_used: now,
                },
            );
            return Ok(LegacyRoute::Fixed(lane));
        }

        if let Some(key) = info.preferred_key.as_ref() {
            if let Some(&lane) = affinity.preferred.get(key)
                && (lane_start..lane_end).contains(&lane)
            {
                return Ok(LegacyRoute::Fixed(lane));
            }
            // Short file calls create daemon-local snapshot state. Bind the workspace
            // before execution so concurrent first-use requests cannot spill across
            // reserved lanes and later produce incompatible snapshot handles.
            affinity.preferred.remove(key);
            let lane = lane_start + affinity.next_lane % lane_count;
            affinity.next_lane = affinity.next_lane.wrapping_add(1);
            affinity.preferred.insert(key.clone(), lane);
            return Ok(LegacyRoute::Fixed(lane));
        }
        let start = lane_start + affinity.next_lane % lane_count;
        affinity.next_lane = affinity.next_lane.wrapping_add(1);
        Ok(LegacyRoute::Flexible(start))
    }

    fn sticky_lanes_in_range(
        &self,
        lane_start: usize,
        lane_end: usize,
    ) -> std::result::Result<HashSet<usize>, RuntimeCallError> {
        let affinity = self.affinity.lock().map_err(|_| {
            RuntimeCallError::Unavailable(anyhow!("legacy MCP affinity lock poisoned"))
        })?;
        Ok(affinity
            .sticky
            .values()
            .map(|binding| binding.lane)
            .filter(|lane| (lane_start..lane_end).contains(lane))
            .collect())
    }

    fn record_response_handles(&self, response: &Value, lane: usize) -> Result<()> {
        let mut handles = Vec::new();
        collect_response_handles(response, &mut handles);
        if handles.is_empty() {
            return Ok(());
        }
        let mut affinity = self
            .affinity
            .lock()
            .map_err(|_| anyhow!("legacy MCP affinity lock poisoned"))?;
        let now = Instant::now();
        affinity.prune_expired_handles(now);
        for handle in handles {
            if !affinity.handles.contains_key(&handle) {
                affinity.handle_order.push_back(handle.clone());
            }
            affinity.handles.insert(
                handle,
                LegacyHandleAffinity {
                    lane,
                    last_used: now,
                },
            );
        }
        while affinity.handles.len() > MAX_LEGACY_AFFINITY_HANDLES {
            let Some(oldest) = affinity.handle_order.pop_front() else {
                break;
            };
            affinity.handles.remove(&oldest);
        }
        Ok(())
    }

    fn reap_idle_legacy_runtimes(&self) -> usize {
        let now = Instant::now();
        let lanes = match self.lanes.lock() {
            Ok(lanes) => lanes.clone(),
            Err(_) => return 0,
        };
        let mut candidates = Vec::new();

        for (lane_index, lane) in lanes.iter().enumerate() {
            let Ok(slot) = lane.try_lock() else {
                continue;
            };
            if let Some(runtime) = slot.as_ref()
                && now.saturating_duration_since(runtime.last_used) >= MCP_LEGACY_RUNTIME_IDLE_TTL
            {
                candidates.push((runtime.last_used, lane_index));
            }
        }

        candidates.sort_unstable_by_key(|(last_used, _)| *last_used);
        let mut retired = 0usize;
        for (_, lane_index) in candidates {
            let Some(lane) = lanes.get(lane_index) else {
                continue;
            };
            let Ok(mut slot) = lane.try_lock() else {
                continue;
            };
            let Some(runtime) = slot.as_mut() else {
                continue;
            };
            if now.saturating_duration_since(runtime.last_used) < MCP_LEGACY_RUNTIME_IDLE_TTL {
                continue;
            }
            if runtime.runtime.has_running_shell_jobs() {
                if let Ok(mut affinity) = self.affinity.lock() {
                    for binding in affinity
                        .handles
                        .values_mut()
                        .filter(|binding| binding.lane == lane_index)
                    {
                        binding.last_used = now;
                    }
                    for binding in affinity
                        .sticky
                        .values_mut()
                        .filter(|binding| binding.lane == lane_index)
                    {
                        binding.last_used = now;
                    }
                }
                continue;
            }
            let Ok(mut affinity) = self.affinity.lock() else {
                continue;
            };
            affinity.prune_expired_handles(now);
            affinity.prune_expired_sticky(now);
            if affinity.lane_is_pinned(lane_index) {
                continue;
            }
            affinity.forget_preferred_lane(lane_index);
            let runtime = slot.take();
            drop(affinity);
            drop(slot);
            drop(runtime);
            retired += 1;
        }
        retired
    }

    fn add_health(&self, health: &mut RuntimeHealth) {
        let lanes = match self.lanes.lock() {
            Ok(lanes) => lanes.clone(),
            Err(_) => {
                health.dead += 1;
                return;
            }
        };
        for lane in &lanes {
            health.total += 1;
            match lane.try_lock() {
                Ok(mut lane) => {
                    if let Some(runtime) = lane.as_mut() {
                        if runtime.runtime.is_alive() {
                            health.available += 1;
                        } else {
                            health.dead += 1;
                        }
                    } else {
                        health.available += 1;
                    }
                }
                Err(std::sync::TryLockError::WouldBlock) => health.busy += 1,
                Err(std::sync::TryLockError::Poisoned(_)) => health.dead += 1,
            }
        }
    }
}

fn call_runtime_lane_bounded(
    lane: &Arc<Mutex<Option<SessionRuntime>>>,
    default_workspace: &Path,
    restrict_workspace: bool,
    payload: Value,
    lane_index: usize,
) -> std::result::Result<Option<Value>, RuntimeCallError> {
    // Fixed routes carry state (snapshot/job/native-session affinity), so spilling
    // to another lane would be incorrect. Queue briefly on that lane instead of
    // applying the aggressive flexible-pool admission timeout.
    let request = runtime_request_summary(&payload, default_workspace);
    let deadline = Instant::now() + MCP_RUNTIME_FIXED_LANE_WAIT_TIMEOUT;
    loop {
        match lane.try_lock() {
            Ok(mut runtime) => {
                return call_locked_runtime(
                    &mut runtime,
                    default_workspace,
                    restrict_workspace,
                    payload,
                    lane_index,
                );
            }
            Err(std::sync::TryLockError::WouldBlock) => {
                if Instant::now() >= deadline {
                    return Err(runtime_pool_busy_error(
                        lane_index,
                        MCP_RUNTIME_FIXED_LANE_WAIT_TIMEOUT,
                        &request,
                    ));
                }
                thread::sleep(MCP_RUNTIME_LANE_RETRY_DELAY);
            }
            Err(std::sync::TryLockError::Poisoned(_)) => {
                return Err(RuntimeCallError::Unavailable(anyhow!(
                    "MCP runtime lane {lane_index} lock poisoned ({request})"
                )));
            }
        }
    }
}

fn try_flexible_runtime(
    lanes: &[Arc<Mutex<Option<SessionRuntime>>>],
    default_workspace: &Path,
    restrict_workspace: bool,
    payload: &mut Option<Value>,
    lane_range: std::ops::Range<usize>,
    start: usize,
    protected_lanes: &HashSet<usize>,
) -> std::result::Result<Option<(usize, Option<Value>)>, RuntimeCallError> {
    let lane_start = lane_range.start;
    let lane_end = lane_range.end;
    if lanes.is_empty() || lane_start >= lane_end || lane_end > lanes.len() {
        return Ok(None);
    }

    let lane_count = lane_end - lane_start;
    let start_offset = if (lane_start..lane_end).contains(&start) {
        start - lane_start
    } else {
        start % lane_count
    };
    let lane_order = (0..lane_count)
        .map(|offset| lane_start + (start_offset + offset) % lane_count)
        .collect::<Vec<_>>();

    // Prefer existing runtime state first. A protected sticky lane is fallback
    // capacity only; if every existing lane is occupied the caller grows the
    // pool instead of waiting for a fixed admission slot.
    for protected_phase in [false, true] {
        for &lane_index in &lane_order {
            if protected_lanes.contains(&lane_index) != protected_phase {
                continue;
            }
            match lanes[lane_index].try_lock() {
                Ok(mut runtime) if runtime.is_some() => {
                    let response = call_locked_runtime(
                        &mut runtime,
                        default_workspace,
                        restrict_workspace,
                        payload
                            .take()
                            .expect("payload consumed only after lane selection"),
                        lane_index,
                    )?;
                    return Ok(Some((lane_index, response)));
                }
                Ok(_) | Err(std::sync::TryLockError::WouldBlock) => {}
                Err(std::sync::TryLockError::Poisoned(_)) => continue,
            }
        }

        // Reuse a cold slot before growing. Lockable None slots do not own a
        // runtime thread yet, so this remains demand-driven.
        for &lane_index in &lane_order {
            if protected_lanes.contains(&lane_index) != protected_phase {
                continue;
            }
            match lanes[lane_index].try_lock() {
                Ok(mut runtime) => {
                    let response = call_locked_runtime(
                        &mut runtime,
                        default_workspace,
                        restrict_workspace,
                        payload
                            .take()
                            .expect("payload consumed only after lane selection"),
                        lane_index,
                    )?;
                    return Ok(Some((lane_index, response)));
                }
                Err(std::sync::TryLockError::WouldBlock | std::sync::TryLockError::Poisoned(_)) => {
                    continue;
                }
            }
        }
    }

    Ok(None)
}

fn runtime_pool_busy_error(lane_index: usize, wait: Duration, request: &str) -> RuntimeCallError {
    RuntimeCallError::Unavailable(anyhow!(
        "MCP runtime lane {lane_index} stayed busy for {} ms; retry shortly ({request})",
        wait.as_millis()
    ))
}

fn call_locked_runtime(
    slot: &mut Option<SessionRuntime>,
    default_workspace: &Path,
    restrict_workspace: bool,
    payload: Value,
    lane_index: usize,
) -> std::result::Result<Option<Value>, RuntimeCallError> {
    if slot.is_none() {
        *slot = Some(
            SessionRuntime::new(default_workspace.to_path_buf(), restrict_workspace).map_err(
                |error| {
                    RuntimeCallError::Unavailable(
                        error.context(format!("initialize MCP runtime lane {lane_index}")),
                    )
                },
            )?,
        );
    }
    slot.as_mut()
        .expect("runtime initialized")
        .handle(payload)
        .map_err(|error| {
            RuntimeCallError::Unavailable(error.context(format!("MCP runtime lane {lane_index}")))
        })
}

fn legacy_request_info(payload: &Value, default_workspace: &Path) -> LegacyRequestInfo {
    let mut handles = Vec::new();
    let mut sticky_keys = Vec::new();
    let mut preferred_keys = Vec::new();
    collect_legacy_request_info(
        payload,
        default_workspace,
        &mut handles,
        &mut sticky_keys,
        &mut preferred_keys,
    );
    handles.sort();
    handles.dedup();
    sticky_keys.sort();
    sticky_keys.dedup();
    preferred_keys.sort();
    preferred_keys.dedup();
    let sticky_key = affinity_key(&sticky_keys);
    let preferred_key = affinity_key(&preferred_keys);
    LegacyRequestInfo {
        handles,
        sticky_key,
        preferred_key,
    }
}

fn affinity_key(keys: &[String]) -> Option<String> {
    match keys {
        [] => None,
        [single] => Some(single.clone()),
        many => Some(format!("batch:{}", many.join("|"))),
    }
}

fn collect_legacy_request_info(
    payload: &Value,
    default_workspace: &Path,
    handles: &mut Vec<String>,
    sticky_keys: &mut Vec<String>,
    preferred_keys: &mut Vec<String>,
) {
    let mut pending = vec![payload];
    while let Some(payload) = pending.pop() {
        if let Value::Array(items) = payload {
            pending.extend(items.iter().rev());
            continue;
        }
        let Some(object) = payload.as_object() else {
            continue;
        };
        if object.get("method").and_then(Value::as_str) != Some("tools/call") {
            continue;
        }
        let Some(params) = object.get("params").and_then(Value::as_object) else {
            continue;
        };
        let name = params
            .get("name")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let arguments = params
            .get("arguments")
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        collect_named_handles(&Value::Object(arguments.clone()), handles);

        let sticky_domain = match name {
            "computer_use" => Some("computer"),
            "run_shell" if arguments.get("background").and_then(Value::as_bool) == Some(true) => {
                Some("shell")
            }
            "shell_job" if arguments.get("jobId").and_then(Value::as_str).is_none() => {
                Some("shell")
            }
            _ => None,
        };
        if let Some(domain) = sticky_domain {
            let workspace = legacy_workspace_key(&arguments, default_workspace);
            sticky_keys.push(format!("{domain}:{workspace}"));
        }

        if matches!(
            name,
            "read_file" | "read_files" | "apply_file_edits" | "list_files" | "search_workspace"
        ) {
            let workspace = legacy_workspace_key(&arguments, default_workspace);
            preferred_keys.push(format!("edit:{workspace}"));
        }
    }
}

fn legacy_workspace_key(
    arguments: &serde_json::Map<String, Value>,
    default_workspace: &Path,
) -> String {
    let requested = arguments
        .get("workspace")
        .and_then(Value::as_str)
        .filter(|value| !value.trim().is_empty());
    let path = requested
        .map(PathBuf::from)
        .unwrap_or_else(|| default_workspace.to_path_buf());
    let path = if path.is_absolute() {
        path
    } else {
        default_workspace.join(path)
    };
    path.canonicalize()
        .unwrap_or(path)
        .to_string_lossy()
        .into_owned()
}

fn collect_named_handles(value: &Value, handles: &mut Vec<String>) {
    // Use an explicit work stack because both requests and tool results are
    // model-controlled JSON. Recursive traversal can otherwise turn a deeply
    // nested but valid value into a process-wide Rust stack overflow.
    let mut pending = vec![value];
    while let Some(value) = pending.pop() {
        match value {
            Value::Array(items) => pending.extend(items.iter().rev()),
            Value::Object(object) => {
                for (key, value) in object.iter().rev() {
                    if matches!(key.as_str(), "snapshot" | "jobId")
                        && let Some(handle) = value.as_str()
                        && !handle.is_empty()
                    {
                        handles.push(handle.to_owned());
                    }
                    pending.push(value);
                }
            }
            _ => {}
        }
    }
}

fn collect_response_handles(value: &Value, handles: &mut Vec<String>) {
    collect_named_handles(value, handles);
    handles.sort();
    handles.dedup();
}

struct McpRuntimeManager {
    default_workspace: PathBuf,
    restrict_workspace: bool,
    legacy: RuntimeLanePool,
    sessions: Mutex<HashMap<String, Arc<SessionRuntimePool>>>,
}

#[derive(Debug, Default)]
struct RuntimeHealth {
    total: usize,
    available: usize,
    busy: usize,
    dead: usize,
}

impl RuntimeHealth {
    fn healthy(&self) -> bool {
        self.available + self.busy > 0
    }

    fn ready(&self) -> bool {
        self.available > 0
    }

    fn as_json(&self) -> Value {
        json!({
            "healthy": self.healthy(),
            "ready": self.ready(),
            "total": self.total,
            "available": self.available,
            "busy": self.busy,
            "dead": self.dead,
            "runtimeThreads": {
                "active": ACTIVE_MCP_RUNTIME_THREADS.load(Ordering::Acquire),
                "policy": "elastic",
            },
        })
    }
}

#[derive(Debug)]
enum RuntimeCallError {
    Unavailable(anyhow::Error),
}

enum RuntimeTarget {
    Session(Arc<SessionRuntimePool>),
    Legacy,
}

impl McpRuntimeManager {
    fn new(default_workspace: PathBuf, restrict_workspace: bool) -> Result<Self> {
        let legacy = RuntimeLanePool::new(default_workspace.clone(), restrict_workspace)?;
        Ok(Self {
            default_workspace,
            restrict_workspace,
            legacy,
            sessions: Mutex::new(HashMap::new()),
        })
    }

    fn call_legacy(&self, payload: Value) -> std::result::Result<Option<Value>, RuntimeCallError> {
        self.legacy.call(payload)
    }

    fn reap_idle_legacy_runtimes(&self) {
        let retired = self.legacy.reap_idle_legacy_runtimes();
        if retired > 0 {
            eprintln!("yeet mcpserver: retired {retired} idle legacy runtime(s)");
        }
    }

    fn get_session(&self, id: &str) -> Result<Option<Arc<SessionRuntimePool>>> {
        let sessions = self
            .sessions
            .lock()
            .map_err(|_| anyhow!("MCP session table lock poisoned"))?;
        let session = sessions.get(id).cloned();
        if let Some(session) = session.as_ref()
            && let Ok(mut last_used) = session.last_used.lock()
        {
            *last_used = Instant::now();
        }
        Ok(session)
    }
    fn create_session(&self) -> Result<(String, Arc<SessionRuntimePool>)> {
        let runtime = Arc::new(SessionRuntimePool::new(
            self.default_workspace.clone(),
            self.restrict_workspace,
        )?);
        let id = Uuid::new_v4().to_string();
        let mut sessions = self
            .sessions
            .lock()
            .map_err(|_| anyhow!("MCP session table lock poisoned"))?;
        prune_idle_sessions(&mut sessions);
        sessions.insert(id.clone(), Arc::clone(&runtime));
        Ok((id, runtime))
    }

    fn remove_session(&self, id: &str) -> Result<bool> {
        let removed = self
            .sessions
            .lock()
            .map_err(|_| anyhow!("MCP session table lock poisoned"))?
            .remove(id)
            .is_some();
        Ok(removed)
    }

    fn health(&self) -> RuntimeHealth {
        let mut health = RuntimeHealth::default();
        self.legacy.add_health(&mut health);
        if let Ok(mut sessions) = self.sessions.lock() {
            prune_idle_sessions(&mut sessions);
            for runtime in sessions.values() {
                inspect_runtime_health(runtime, &mut health);
            }
        }
        health
    }
}

fn prune_idle_sessions(sessions: &mut HashMap<String, Arc<SessionRuntimePool>>) {
    sessions.retain(|_, runtime| {
        if Arc::strong_count(runtime) > 1 {
            return true;
        }
        !runtime.is_idle_for(MCP_SESSION_IDLE_TTL) || runtime.has_running_shell_jobs()
    });
}

fn inspect_runtime_health(runtime: &Arc<SessionRuntimePool>, health: &mut RuntimeHealth) {
    runtime.add_health(health);
}

fn call_session_runtime(
    runtime: &Arc<SessionRuntimePool>,
    payload: Value,
) -> std::result::Result<Option<Value>, RuntimeCallError> {
    runtime.call(payload)
}

fn bind_reusable(host: &str, port: u16) -> Result<TcpListener> {
    let addresses = (host, port)
        .to_socket_addrs()
        .with_context(|| format!("resolve Yeet MCP bind address {host}:{port}"))?;
    let mut last_error = None;
    for address in addresses {
        let socket = Socket::new(
            Domain::for_address(address),
            Type::STREAM,
            Some(Protocol::TCP),
        )?;
        #[cfg(not(windows))]
        socket.set_reuse_address(true)?;
        if let Err(error) = socket.bind(&address.into()) {
            last_error = Some(error);
            continue;
        }
        socket.listen(128)?;
        return Ok(socket.into());
    }
    Err(last_error
        .map(anyhow::Error::from)
        .unwrap_or_else(|| anyhow!("no usable bind address for {host}:{port}")))
}

pub(super) fn ensure_bind_available(host: &str, port: u16) -> Result<()> {
    drop(bind_reusable(host, port)?);
    Ok(())
}

fn handle_connection(
    mut stream: TcpStream,
    runtimes: Arc<McpRuntimeManager>,
    oauth: OAuthRuntime,
    public_url: Url,
    issuer: Url,
) {
    // The listening socket is nonblocking so the daemon can poll its stop flag.
    // On macOS an accepted socket can retain that mode, which makes a normal
    // request read fail immediately with EAGAIN (os error 35). Restore blocking
    // mode before applying the actual per-connection read/write timeouts.
    if let Err(error) = stream.set_nonblocking(false) {
        eprintln!("yeet mcpserver: set accepted socket blocking mode: {error}");
        return;
    }
    if let Err(error) = stream.set_read_timeout(Some(CONNECTION_TIMEOUT)) {
        eprintln!("yeet mcpserver: set read timeout: {error}");
        return;
    }
    if let Err(error) = stream.set_write_timeout(Some(CONNECTION_TIMEOUT)) {
        eprintln!("yeet mcpserver: set write timeout: {error}");
        return;
    }
    let request = match read_request(&mut stream) {
        Ok(request) => request,
        Err(error) => {
            let response = HttpResponse::json(
                request_error_status(&error),
                json!({"error":"invalid_request","error_description":error.to_string()}),
            );
            if let Err(write_error) = write_response(&mut stream, response) {
                if !is_peer_disconnect(&write_error) {
                    eprintln!(
                        "yeet mcpserver: {error}; failed to write error response: {write_error}"
                    );
                }
            } else {
                eprintln!("yeet mcpserver: {error}");
            }
            return;
        }
    };
    let target = request.target.clone();
    let response =
        route_request(request, runtimes, oauth, public_url, issuer).unwrap_or_else(|error| {
            let status = if target.starts_with("/authorize")
                || target.starts_with("/token")
                || target.starts_with("/register")
                || target.starts_with("/mcp")
            {
                400
            } else {
                500
            };
            HttpResponse::json(
                status,
                json!({"error":"invalid_request","error_description":error.to_string()}),
            )
        });
    if let Err(error) = write_response(&mut stream, response)
        && !is_peer_disconnect(&error)
    {
        eprintln!("yeet mcpserver: write response: {error}");
    }
}

fn is_peer_disconnect(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| {
        cause.downcast_ref::<std::io::Error>().is_some_and(|io| {
            matches!(
                io.kind(),
                std::io::ErrorKind::BrokenPipe
                    | std::io::ErrorKind::ConnectionReset
                    | std::io::ErrorKind::ConnectionAborted
            )
        })
    })
}

fn request_error_status(error: &anyhow::Error) -> u16 {
    if error.chain().any(|cause| {
        cause.downcast_ref::<std::io::Error>().is_some_and(|io| {
            matches!(
                io.kind(),
                std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
            )
        })
    }) {
        408
    } else {
        400
    }
}

fn route_request(
    request: HttpRequest,
    runtimes: Arc<McpRuntimeManager>,
    oauth: OAuthRuntime,
    public_url: Url,
    issuer: Url,
) -> Result<HttpResponse> {
    let (path, query) = split_target(&request.target);
    match (request.method.as_str(), path) {
        ("GET", "/health") => {
            let health = runtimes.health();
            // Treat a fully occupied runtime pool as unavailable here as well as
            // on /ready. Some reverse proxies only support one health endpoint;
            // returning 200 with zero admission capacity made them keep routing
            // traffic into an already saturated MCP server.
            let status = if health.ready() { 200 } else { 503 };
            if status != 200 {
                eprintln!(
                    "yeet mcpserver: runtime health unavailable: available={} busy={} dead={} total={}",
                    health.available, health.busy, health.dead, health.total
                );
            }
            Ok(HttpResponse::json(
                status,
                json!({
                    "ok": health.ready(),
                    "alive": health.healthy(),
                    "service":"yeet-mcpserver",
                    "mcp":public_url,
                    "runtime":health.as_json(),
                }),
            ))
        }
        ("GET", "/ready") => {
            let health = runtimes.health();
            let status = if health.ready() { 200 } else { 503 };
            Ok(HttpResponse::json(
                status,
                json!({
                    "ok": health.ready(),
                    "service":"yeet-mcpserver",
                    "mcp":public_url,
                    "runtime":health.as_json(),
                }),
            ))
        }
        ("GET", "/.well-known/oauth-protected-resource")
        | ("GET", "/.well-known/oauth-protected-resource/mcp") => {
            Ok(HttpResponse::json(200, oauth.protected_resource_metadata()))
        }
        ("GET", "/.well-known/oauth-authorization-server") => Ok(HttpResponse::json(
            200,
            oauth.authorization_server_metadata(),
        )),
        ("POST", "/register") => {
            ensure_oauth_mode(&oauth)?;
            let body: Value = serde_json::from_slice(&request.body)
                .context("decode OAuth client registration")?;
            Ok(HttpResponse::json(201, oauth.register_client(&body)?))
        }
        ("GET", "/authorize") => {
            ensure_oauth_mode(&oauth)?;
            let params = parse_form(query.as_bytes());
            let authorization = oauth.parse_authorization_request(&params)?;
            Ok(HttpResponse::html(200, authorization_page(&authorization)))
        }
        ("POST", "/authorize") => {
            ensure_oauth_mode(&oauth)?;
            let params = parse_form(&request.body);
            let key = params
                .get("access_key")
                .ok_or_else(|| anyhow!("missing MCP authorization key"))?;
            let authorization = oauth.parse_authorization_request(&params)?;
            let redirect = oauth.authorize_with_key(authorization, key)?;
            Ok(HttpResponse::redirect(redirect.as_str()))
        }
        ("POST", "/token") => {
            ensure_oauth_mode(&oauth)?;
            let params = parse_form(&request.body);
            match oauth.exchange_token(&params) {
                Ok(token) => Ok(HttpResponse::json(200, token)),
                Err(error) => Ok(HttpResponse::json(
                    400,
                    json!({"error":"invalid_grant","error_description":error.to_string()}),
                )),
            }
        }
        ("POST", "/mcp") => {
            if !browser_origin_allowed(&request.headers, &public_url) {
                return Ok(HttpResponse::json(403, json!({"error":"forbidden_origin"})));
            }
            let auth = oauth.auth_store().status()?;
            if !mcp_authorized(&request.headers, &oauth, auth.mode, auth.oauth_enabled)? {
                return Ok(unauthorized_response(
                    auth.mode,
                    auth.oauth_enabled,
                    &issuer,
                ));
            }
            let mut payload: Value =
                serde_json::from_slice(&request.body).context("decode MCP JSON-RPC request")?;
            if !mcp_json_nesting_within_limit(&payload) {
                return Ok(HttpResponse::json(
                    400,
                    json!({
                        "error":"invalid_request",
                        "error_description":"MCP request nesting exceeds the server safety limit"
                    }),
                ));
            }
            if let Some(version) = request.headers.get("mcp-protocol-version") {
                attach_protocol_version(&mut payload, version);
            }
            let requested_session = request.headers.get(MCP_SESSION_HEADER).cloned();
            let (target, created_session) = match requested_session.as_deref() {
                Some(id) => match runtimes.get_session(id)? {
                    Some(runtime) => (RuntimeTarget::Session(runtime), None),
                    None => {
                        return Ok(HttpResponse::json(
                            404,
                            json!({
                                "error":"invalid_session",
                                "error_description":"MCP session is unknown or expired; initialize a new session",
                            }),
                        ));
                    }
                },
                None if payload_contains_method(&payload, "initialize") => {
                    match runtimes.create_session() {
                        Ok((id, runtime)) => (RuntimeTarget::Session(runtime), Some(id)),
                        Err(error) => {
                            let description = error.to_string();
                            eprintln!("yeet mcpserver: cannot create MCP session: {description}");
                            return Ok(mcp_jsonrpc_error_response(
                                &payload,
                                MCP_RUNTIME_UNAVAILABLE_ERROR_CODE,
                                format!("Yeet could not create an MCP session: {description}"),
                            ));
                        }
                    }
                }
                None => (RuntimeTarget::Legacy, None),
            };
            let error_shape = JsonRpcErrorShape::from_payload(&payload);
            let call = match target {
                RuntimeTarget::Session(runtime) => call_session_runtime(&runtime, payload),
                RuntimeTarget::Legacy => runtimes.call_legacy(payload),
            };
            let response = match call {
                Ok(response) => response,
                Err(RuntimeCallError::Unavailable(error)) => {
                    if let Some(session_id) = created_session.as_deref() {
                        let _ = runtimes.remove_session(session_id);
                    }
                    let description = format!("{error:#}");
                    eprintln!("yeet mcpserver: MCP runtime unavailable: {description}");
                    return Ok(error_shape.into_response(
                        MCP_RUNTIME_UNAVAILABLE_ERROR_CODE,
                        format!("Yeet MCP runtime is temporarily unavailable; retry shortly: {description}"),
                    ));
                }
            };
            match response {
                Some(value) => {
                    let response_protocol = value
                        .get("result")
                        .and_then(|result| result.get("protocolVersion"))
                        .and_then(Value::as_str)
                        .map(str::to_owned)
                        .or_else(|| request.headers.get("mcp-protocol-version").cloned())
                        .unwrap_or_else(|| MODERN_PROTOCOL_VERSION.into());
                    let mut response = HttpResponse::json(200, value);
                    response
                        .headers
                        .push(("MCP-Protocol-Version".into(), response_protocol));
                    if let Some(session_id) = created_session {
                        response.headers.push(("Mcp-Session-Id".into(), session_id));
                    }
                    Ok(response)
                }
                None => {
                    let mut response = HttpResponse::empty(202);
                    if let Some(session_id) = created_session {
                        response.headers.push(("Mcp-Session-Id".into(), session_id));
                    }
                    Ok(response)
                }
            }
        }
        ("DELETE", "/mcp") => {
            if !browser_origin_allowed(&request.headers, &public_url) {
                return Ok(HttpResponse::json(403, json!({"error":"forbidden_origin"})));
            }
            let auth = oauth.auth_store().status()?;
            if !mcp_authorized(&request.headers, &oauth, auth.mode, auth.oauth_enabled)? {
                return Ok(unauthorized_response(
                    auth.mode,
                    auth.oauth_enabled,
                    &issuer,
                ));
            }
            let Some(session_id) = request.headers.get(MCP_SESSION_HEADER) else {
                return Ok(HttpResponse::json(
                    400,
                    json!({
                        "error":"invalid_session",
                        "error_description":"Mcp-Session-Id is required to terminate an MCP session",
                    }),
                ));
            };
            if runtimes.remove_session(session_id)? {
                Ok(HttpResponse::empty(204))
            } else {
                Ok(HttpResponse::json(
                    404,
                    json!({
                        "error":"invalid_session",
                        "error_description":"MCP session is unknown or already expired",
                    }),
                ))
            }
        }
        ("GET", "/mcp") => Ok(HttpResponse::text(
            405,
            "MCP uses HTTP POST. The legacy HTTP+SSE GET transport is not served.",
        )),
        _ => Ok(HttpResponse::text(404, "Not found")),
    }
}

enum RuntimeCommand {
    Call {
        payload: Value,
        response: SyncSender<Option<Value>>,
    },
    HasRunningShellJobs {
        response: SyncSender<bool>,
    },
}

struct McpRuntime {
    default_workspace: PathBuf,
    restrict_workspace: bool,
    _thread_permit: RuntimeThreadPermit,
    requests: SyncSender<RuntimeCommand>,
    worker: JoinHandle<()>,
}

impl McpRuntime {
    fn new(default_workspace: PathBuf, restrict_workspace: bool) -> Result<Self> {
        let thread_permit = RuntimeThreadPermit::acquire();
        let (requests, worker) = Self::spawn_worker(&default_workspace, restrict_workspace)?;
        Ok(Self {
            default_workspace,
            restrict_workspace,
            _thread_permit: thread_permit,
            requests,
            worker,
        })
    }

    fn spawn_worker(
        default_workspace: &Path,
        restrict_workspace: bool,
    ) -> Result<(SyncSender<RuntimeCommand>, JoinHandle<()>)> {
        let workspace = default_workspace.to_path_buf();
        let (requests, receiver) = mpsc::sync_channel::<RuntimeCommand>(1);
        let (ready_tx, ready_rx) = mpsc::sync_channel::<std::result::Result<(), String>>(1);
        let worker = thread::Builder::new()
            .name("yeet-mcp-runtime".into())
            .stack_size(MCP_RUNTIME_THREAD_STACK_BYTES)
            .spawn(move || {
                let mut server =
                    super::McpServer::new_with_workspace_restriction(workspace, restrict_workspace);
                let initialized = server.handle_payload(json!({
                    "jsonrpc":"2.0",
                    "id":"http-runtime-health",
                    "method":"initialize",
                    "params":{}
                }));
                let ready = match initialized {
                    Some(response) if response.get("error").is_none() => Ok(()),
                    Some(response) => Err(format!(
                        "Yeet MCP in-process runtime failed initialization: {response}"
                    )),
                    None => Err(
                        "Yeet MCP in-process runtime returned no initialization response".into(),
                    ),
                };
                if ready_tx.send(ready).is_err() {
                    return;
                }

                while let Ok(command) = receiver.recv() {
                    match command {
                        RuntimeCommand::Call { payload, response } => {
                            let result = server.handle_payload(payload);
                            let _ = response.send(result);
                        }
                        RuntimeCommand::HasRunningShellJobs { response } => {
                            let _ = response.send(server.has_running_shell_jobs());
                        }
                    }
                }
            })
            .context("start in-process Yeet MCP runtime thread")?;

        match ready_rx.recv_timeout(MCP_RUNTIME_INITIALIZE_TIMEOUT) {
            Ok(Ok(())) => Ok((requests, worker)),
            Ok(Err(error)) => bail!(error),
            Err(mpsc::RecvTimeoutError::Timeout) => bail!(
                "Yeet MCP in-process runtime did not initialize within {} seconds",
                MCP_RUNTIME_INITIALIZE_TIMEOUT.as_secs()
            ),
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                bail!("Yeet MCP in-process runtime exited during initialization")
            }
        }
    }

    fn handle(&mut self, payload: Value) -> Result<Option<Value>> {
        let (response_tx, response_rx) = mpsc::sync_channel(1);
        self.requests
            .send(RuntimeCommand::Call {
                payload,
                response: response_tx,
            })
            .map_err(|_| anyhow!("MCP runtime thread is unavailable"))?;
        response_rx
            .recv()
            .map_err(|_| anyhow!("MCP runtime thread exited before returning a response"))
    }

    fn restart(&mut self) -> Result<()> {
        let (requests, worker) =
            Self::spawn_worker(&self.default_workspace, self.restrict_workspace)?;
        let old_worker = std::mem::replace(&mut self.worker, worker);
        self.requests = requests;
        if old_worker.is_finished() {
            let _ = old_worker.join();
        }
        Ok(())
    }

    fn is_alive(&self) -> bool {
        !self.worker.is_finished()
    }

    fn has_running_shell_jobs(&mut self) -> bool {
        if !self.is_alive() {
            return false;
        }
        let (response, receive) = mpsc::sync_channel(1);
        if self
            .requests
            .try_send(RuntimeCommand::HasRunningShellJobs { response })
            .is_err()
        {
            return true;
        }
        receive
            .recv_timeout(Duration::from_millis(250))
            .unwrap_or(true)
    }
}
```

#### `src/mcp_server/trace.rs`
```rust
//! Compact, argument-free diagnostics for MCP runtime failures.

use std::path::Path;

use serde_json::Value;

pub(super) fn runtime_request_summary(payload: &Value, default_workspace: &Path) -> String {
    let mut ids = Vec::new();
    let mut methods = Vec::new();
    let mut tools = Vec::new();
    let mut workspaces = Vec::new();
    let mut pending = vec![payload];
    while let Some(value) = pending.pop() {
        if let Value::Array(items) = value {
            pending.extend(items.iter().rev());
            continue;
        }
        let Some(object) = value.as_object() else {
            continue;
        };
        if let Some(id) = object.get("id") {
            ids.push(trace_json_id(id));
        }
        let method = object
            .get("method")
            .and_then(Value::as_str)
            .unwrap_or("unknown");
        methods.push(method.to_owned());
        if method != "tools/call" {
            continue;
        }
        let Some(params) = object.get("params").and_then(Value::as_object) else {
            continue;
        };
        if let Some(name) = params.get("name").and_then(Value::as_str) {
            tools.push(name.to_owned());
        }
        let workspace = params
            .get("arguments")
            .and_then(Value::as_object)
            .and_then(|arguments| arguments.get("workspace"))
            .and_then(Value::as_str)
            .filter(|value| !value.trim().is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| default_workspace.display().to_string());
        workspaces.push(workspace);
    }
    ids.sort();
    ids.dedup();
    methods.sort();
    methods.dedup();
    tools.sort();
    tools.dedup();
    workspaces.sort();
    workspaces.dedup();
    format!(
        "id={} method={} tool={} workspace={}",
        trace_list(&ids, "notification"),
        trace_list(&methods, "unknown"),
        trace_list(&tools, "none"),
        trace_list(&workspaces, default_workspace.to_string_lossy().as_ref())
    )
}

fn trace_json_id(value: &Value) -> String {
    match value {
        Value::String(value) => value.chars().take(96).collect(),
        Value::Number(value) => value.to_string(),
        Value::Null => "null".into(),
        _ => "non-scalar".into(),
    }
}

fn trace_list(values: &[String], fallback: &str) -> String {
    if values.is_empty() {
        return fallback.to_owned();
    }
    let mut joined = values.iter().take(4).cloned().collect::<Vec<_>>().join(",");
    if values.len() > 4 {
        joined.push_str(",...");
    }
    if joined.len() > 320 {
        // `String::truncate` panics inside a multi-byte character.
        let mut end = 320;
        while !joined.is_char_boundary(end) {
            end -= 1;
        }
        joined.truncate(end);
        joined.push_str("...");
    }
    joined
}
```

#### `Harness/core/mcp_runtime.rs`
```rust
use anyhow::Result;
use serde_json::{Map, Value, json};

use super::{BridgeClient, McpServerConfiguration, McpTool, provider_bridge::field};

impl BridgeClient {
    pub fn remove_runtime_mcp_server(&self, server: &str) -> Result<bool> {
        let frame = self.request("mcp-remove-runtime-server", field("server", server))?;
        Ok(frame
            .get("removed")
            .and_then(Value::as_bool)
            .unwrap_or(false))
    }

    pub fn set_external_mcp_server(
        &self,
        server: &McpServerConfiguration,
    ) -> Result<McpServerConfiguration> {
        let mut fields = Map::new();
        fields.insert("server".into(), serde_json::to_value(server)?);
        self.request_typed("external-mcp-set-runtime-server", fields, "server")
    }

    pub fn remove_external_mcp_server(&self, server: &str) -> Result<bool> {
        let frame = self.request(
            "external-mcp-remove-runtime-server",
            field("server", server),
        )?;
        Ok(frame
            .get("removed")
            .and_then(Value::as_bool)
            .unwrap_or(false))
    }

    pub fn list_external_mcp_tools(&self, server: &str) -> Result<Vec<McpTool>> {
        self.request_typed("external-mcp-list-tools", field("server", server), "tools")
    }

    pub fn call_external_mcp_tool(
        &self,
        server: &str,
        tool: &str,
        arguments: &Map<String, Value>,
    ) -> Result<Value> {
        let mut fields = field("server", server);
        fields.insert("tool".into(), json!(tool));
        fields.insert("arguments".into(), Value::Object(arguments.clone()));
        let frame = self.request("external-mcp-call-tool", fields)?;
        Ok(frame.get("toolResult").cloned().unwrap_or(Value::Null))
    }
}
```

#### `RuntimeSource/src/mcp.ts`
```ts
import { McpAuth } from "./mcp-auth.js";
import { spawn } from "node:child_process";
import { chmod, mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { defaultConfigDirectory } from "./platform.js";

import { parseSSE } from "./sse.js";
import type { FetchLike } from "./types.js";

export interface NativeAppApprovalRequest {
  requestId: string;
  server: string;
  tool: string;
  bundleId?: string;
  appName?: string;
  operation: string;
  message: string;
}

export const MCP_PROTOCOL_VERSION = "2026-07-28";
const LEGACY_MCP_PROTOCOL_VERSION = "2025-11-25";
const CLIENT_INFO = { name: "yeet", version: "0.1.0" } as const;
const CLIENT_CAPABILITIES = { elicitation: { form: {} } } as const;
const MCP_CONNECT_TIMEOUT_MS = 15_000;
const MCP_REQUEST_TIMEOUT_MS = 60_000;

export type McpTransportKind = "stdio" | "http";

export interface McpStdioServerConfiguration {
  name: string;
  transport: "stdio";
  command: string;
  args?: string[];
  env?: Record<string, string>;
  cwd?: string;
}

export interface McpHTTPServerConfiguration {
  name: string;
  transport: "http";
  url: string;
  headers?: Record<string, string>;
}

export type McpServerConfiguration = McpStdioServerConfiguration | McpHTTPServerConfiguration;

export type McpServerStatus = McpServerConfiguration & {
  connected: boolean;
  protocol?: string;
  era?: "modern" | "legacy";
};

export interface McpTool {
  server: string;
  name: string;
  qualifiedName: string;
  title?: string;
  description?: string;
  inputSchema: Record<string, unknown>;
  outputSchema?: Record<string, unknown>;
  annotations?: Record<string, unknown>;
}

export interface McpResource {
  server: string;
  uri: string;
  name: string;
  title?: string;
  description?: string;
  mimeType?: string;
}

export interface McpPromptArgument {
  name: string;
  description?: string;
  required?: boolean;
}

export interface McpPrompt {
  server: string;
  name: string;
  qualifiedName: string;
  title?: string;
  description?: string;
  arguments?: McpPromptArgument[];
}

export interface McpCallToolResult {
  content: unknown[];
  structuredContent?: unknown;
  isError?: boolean;
  /** Optional host-facing feedback supplied by an MCP tool implementation. */
  feedback?: unknown;
  _meta?: Record<string, unknown>;
}

export interface McpReadResourceResult {
  contents: unknown[];
  _meta?: Record<string, unknown>;
}

export interface McpGetPromptResult {
  description?: string;
  messages: unknown[];
  _meta?: Record<string, unknown>;
}

interface McpConfigFile {
  version: 1;
  servers: Record<string, McpServerConfiguration>;
}

interface JsonRpcErrorShape {
  code: number;
  message: string;
  data?: unknown;
}

interface JsonRpcResponse {
  jsonrpc: "2.0";
  id: string | number | null;
  result?: unknown;
  error?: JsonRpcErrorShape;
}

interface JsonRpcRequest {
  jsonrpc: "2.0";
  id: string | number;
  method: string;
  params?: unknown;
}

export type NativeAppApprovalHandler = (request: NativeAppApprovalRequest, signal?: AbortSignal) => Promise<boolean>;

export class McpError extends Error {
  readonly code: number | undefined;
  readonly data: unknown;
  readonly server: string | undefined;

  constructor(message: string, options: { code?: number; data?: unknown; server?: string } = {}) {
    super(message);
    this.name = "McpError";
    this.code = options.code;
    this.data = options.data;
    this.server = options.server;
  }
}

interface McpConnection {
  readonly configuration: McpServerConfiguration;
  readonly era: "modern" | "legacy" | undefined;
  readonly protocol: string | undefined;
  connect(signal?: AbortSignal): Promise<void>;
  request(method: string, params?: Record<string, unknown>, toolSchema?: Record<string, unknown>, signal?: AbortSignal): Promise<unknown>;
  close(): Promise<void>;
}

function abortReason(signal: AbortSignal): unknown {
  return signal.reason ?? new Error("MCP request cancelled");
}

async function withTimeout<T>(operation: (signal: AbortSignal) => Promise<T>, timeoutMs: number, label: string, parent?: AbortSignal): Promise<T> {
  if (parent?.aborted) throw abortReason(parent);
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(new McpError(`${label} timed out after ${timeoutMs}ms`)), timeoutMs);
  const onAbort = () => controller.abort(abortReason(parent!));
  parent?.addEventListener("abort", onAbort, { once: true });
  try { return await operation(controller.signal); }
  finally {
    clearTimeout(timer);
    parent?.removeEventListener("abort", onAbort);
  }
}

function asObject(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) return {};
  return value as Record<string, unknown>;
}

function asString(value: unknown): string | undefined {
  return typeof value === "string" ? value : undefined;
}

function modernParams(params: Record<string, unknown> = {}): Record<string, unknown> {
  const existingMeta = asObject(params._meta);
  return {
    ...params,
    _meta: {
      "io.modelcontextprotocol/protocolVersion": MCP_PROTOCOL_VERSION,
      "io.modelcontextprotocol/clientInfo": CLIENT_INFO,
      "io.modelcontextprotocol/clientCapabilities": CLIENT_CAPABILITIES,
      ...existingMeta,
    },
  };
}

function jsonRpcError(error: JsonRpcErrorShape, server?: string): McpError {
  return new McpError(error.message, {
    code: error.code,
    ...(error.data !== undefined ? { data: error.data } : {}),
    ...(server ? { server } : {}),
  });
}

function validateServerName(name: string): void {
  if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(name)) {
    throw new Error(`MCP server name must use letters, digits, dot, underscore, or dash: ${name}`);
  }
}

function normalizeConfiguration(configuration: McpServerConfiguration): McpServerConfiguration {
  validateServerName(configuration.name);
  if (configuration.transport === "stdio") {
    if (!configuration.command.trim()) throw new Error("MCP stdio command is required");
    return {
      ...configuration,
      command: configuration.command.trim(),
      ...(configuration.args ? { args: [...configuration.args] } : {}),
      ...(configuration.env ? { env: { ...configuration.env } } : {}),
    };
  }
  const url = new URL(configuration.url);
  if (url.protocol !== "http:" && url.protocol !== "https:") throw new Error("MCP HTTP URL must use http or https");
  return { ...configuration, url: url.toString() };
}

async function atomicJsonWrite(path: string, value: unknown): Promise<void> {
  await mkdir(dirname(path), { recursive: true, mode: 0o700 });
  const tmp = `${path}.tmp-${String(process.pid)}-${Math.random().toString(16).slice(2)}`;
  await writeFile(tmp, `${JSON.stringify(value, null, 2)}\n`, { encoding: "utf8", mode: 0o600 });
  await chmod(tmp, 0o600);
  await rename(tmp, path);
  await chmod(path, 0o600);
}

async function readConfig(path: string): Promise<McpConfigFile> {
  try {
    const parsed = JSON.parse(await readFile(path, "utf8")) as Partial<McpConfigFile>;
    return { version: 1, servers: parsed.servers ?? {} };
  } catch (error) {
    if ((error as { code?: string }).code === "ENOENT") return { version: 1, servers: {} };
    throw error;
  }
}

class StdioMcpConnection implements McpConnection {
  readonly configuration: McpStdioServerConfiguration;
  #child: any;
  #buffer = "";
  #nextId = 1;
  #pending = new Map<number, { resolve: (value: unknown) => void; reject: (error: unknown) => void }>();
  readonly #approvalHandler: NativeAppApprovalHandler | undefined;
  #era: "modern" | "legacy" | undefined;
  #protocol: string | undefined;
  #approvalControllers = new Set<AbortController>();

  constructor(configuration: McpStdioServerConfiguration, approvalHandler?: NativeAppApprovalHandler) {
    this.configuration = configuration;
    this.#approvalHandler = approvalHandler;
  }

  get era(): "modern" | "legacy" | undefined { return this.#era; }
  get protocol(): string | undefined { return this.#protocol; }

  async connect(signal?: AbortSignal): Promise<void> {
    if (this.#child) return;
    if (signal?.aborted) throw abortReason(signal);
    this.#spawnChild();

    try {
      await this.#rawRequest("server/discover", {}, true, signal);
      this.#era = "modern";
      this.#protocol = MCP_PROTOCOL_VERSION;
    } catch (error) {
      if (signal?.aborted) {
        await this.close();
        throw abortReason(signal);
      }
      const code = error instanceof McpError ? error.code : undefined;
      // Open Computer Use's JS adapter uses InternalError for an unsupported
      // discovery method. Accept only this explicit rejection, not arbitrary
      // internal failures, before falling back to the legacy handshake.
      const unsupportedDiscovery = code === -32603
        && error instanceof Error
        && /^Unsupported method: server\/discover$/i.test(error.message);
      if (code !== -32601 && code !== -32022 && code !== undefined && !unsupportedDiscovery) {
        await this.close();
        throw error;
      }
      // Some legacy stdio servers terminate the process when they receive an
      // unknown pre-initialize method instead of replying with MethodNotFound.
      // In that case the modern probe has already consumed the process, so a
      // legacy initialize must start on a fresh stdio connection.
      if (!this.#child) this.#spawnChild();
      const result = asObject(await this.#rawRequest("initialize", {
        protocolVersion: LEGACY_MCP_PROTOCOL_VERSION,
        capabilities: CLIENT_CAPABILITIES,
        clientInfo: CLIENT_INFO,
      }, false, signal));
      this.#era = "legacy";
      this.#protocol = asString(result.protocolVersion) ?? LEGACY_MCP_PROTOCOL_VERSION;
      this.#send({ jsonrpc: "2.0", method: "notifications/initialized", params: {} });
    }
  }

  async request(method: string, params: Record<string, unknown> = {}, _toolSchema?: Record<string, unknown>, signal?: AbortSignal): Promise<unknown> {
    await this.connect(signal);
    const cancelApprovals = () => {
      for (const controller of this.#approvalControllers) controller.abort(abortReason(signal!));
    };
    signal?.addEventListener("abort", cancelApprovals, { once: true });
    try { return await this.#rawRequest(method, params, this.#era === "modern", signal); }
    finally { signal?.removeEventListener("abort", cancelApprovals); }
  }

  async close(): Promise<void> {
    const child = this.#child;
    this.#child = undefined;
    this.#abortApprovals();
    if (!child) return;
    try { child.stdin.end(); } catch { /* ignore */ }
    try { child.kill("SIGTERM"); } catch { /* ignore */ }
    for (const pending of this.#pending.values()) pending.reject(new McpError(`MCP server ${this.configuration.name} disconnected`));
    this.#pending.clear();
  }

  #spawnChild(): void {
    const env = { ...process.env, ...(this.configuration.env ?? {}) };
    const child = spawn(this.configuration.command, this.configuration.args ?? [], {
      stdio: ["pipe", "pipe", "pipe"],
      windowsHide: true,
      env,
      ...(this.configuration.cwd ? { cwd: this.configuration.cwd } : {}),
    });
    this.#child = child;
    this.#buffer = "";
    child.stdout.on("data", (chunk: any) => this.#consume(String(chunk)));
    child.stderr.on("data", (_chunk: any) => undefined);
    child.stdin.on("error", (cause: NodeJS.ErrnoException) => {
      if (this.#child !== child) return;
      this.#child = undefined;
      this.#abortApprovals();
      const error = new McpError(`MCP server ${this.configuration.name} stdin failed: ${cause.message}`, { server: this.configuration.name });
      for (const pending of this.#pending.values()) pending.reject(error);
      this.#pending.clear();
    });
    child.on("error", (cause: Error) => {
      if (this.#child !== child) return;
      this.#child = undefined;
      this.#abortApprovals();
      const error = new McpError(`MCP server ${this.configuration.name} failed to start: ${cause.message}`, { server: this.configuration.name });
      for (const pending of this.#pending.values()) pending.reject(error);
      this.#pending.clear();
    });
    child.on("exit", (code: number | null, signal: string | null) => {
      if (this.#child !== child) return;
      this.#child = undefined;
      this.#abortApprovals();
      const error = new McpError(`MCP server ${this.configuration.name} exited (${String(code ?? signal ?? "unknown")})`, { server: this.configuration.name });
      for (const pending of this.#pending.values()) pending.reject(error);
      this.#pending.clear();
    });
  }

  #send(value: unknown): void {
    if (!this.#child?.stdin?.writable) throw new McpError(`MCP server ${this.configuration.name} is not writable`);
    this.#child.stdin.write(`${JSON.stringify(value)}\n`);
  }

  #abortApprovals(): void {
    for (const controller of this.#approvalControllers) controller.abort(new McpError("MCP approval cancelled"));
    this.#approvalControllers.clear();
  }

  #rawRequest(method: string, params: Record<string, unknown>, modern: boolean, signal?: AbortSignal): Promise<unknown> {
    if (signal?.aborted) return Promise.reject(abortReason(signal));
    const id = this.#nextId++;
    const body = { jsonrpc: "2.0", id, method, params: modern ? modernParams(params) : params };
    return new Promise((resolve, reject) => {
      const cleanup = () => signal?.removeEventListener("abort", onAbort);
      const onAbort = () => {
        if (!this.#pending.delete(id)) return;
        cleanup();
        try {
          this.#send({
            jsonrpc: "2.0",
            method: "notifications/cancelled",
            params: modern
              ? modernParams({ requestId: id, reason: "Cancelled by Yeet" })
              : { requestId: id, reason: "Cancelled by Yeet" },
          });
        } catch { /* best effort */ }
        reject(signal ? abortReason(signal) : new Error("MCP request cancelled"));
      };
      this.#pending.set(id, {
        resolve: (value) => { cleanup(); resolve(value); },
        reject: (error) => { cleanup(); reject(error); },
      });
      signal?.addEventListener("abort", onAbort, { once: true });
      try { this.#send(body); }
      catch (error) { this.#pending.delete(id); cleanup(); reject(error); }
    });
  }

  #consume(chunk: string): void {
    this.#buffer += chunk.replace(/\r\n/g, "\n");
    while (true) {
      const newline = this.#buffer.indexOf("\n");
      if (newline < 0) break;
      const line = this.#buffer.slice(0, newline).trim();
      this.#buffer = this.#buffer.slice(newline + 1);
      if (!line) continue;
      let message: JsonRpcResponse | JsonRpcRequest;
      try { message = JSON.parse(line) as JsonRpcResponse | JsonRpcRequest; }
      catch { continue; }
      if (typeof (message as JsonRpcRequest).method === "string" && message.id !== null) {
        void this.#handleServerRequest(message as JsonRpcRequest);
        continue;
      }
      const response = message as JsonRpcResponse;
      if (message.id === null || typeof message.id !== "number") continue;
      const pending = this.#pending.get(message.id);
      if (!pending) continue;
      this.#pending.delete(message.id);
      if (response.error) pending.reject(jsonRpcError(response.error, this.configuration.name));
      else pending.resolve(response.result);
    }
  }

  async #handleServerRequest(message: JsonRpcRequest): Promise<void> {
    if (message.method !== "elicitation/create") {
      this.#respond(message.id, { error: { code: -32601, message: `Unsupported MCP client request: ${message.method}` } });
      return;
    }
    const params = asObject(message.params);
    const meta = Object.keys(asObject(params._meta)).length > 0 ? asObject(params._meta) : asObject(params.meta);
    const toolParams = asObject(meta.tool_params);
    const rawApp = toolParams.app;
    const appString = typeof rawApp === "string" ? rawApp.trim() : undefined;
    const app = appString !== undefined
      ? (/^[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)+$/.test(appString) ? { bundleId: appString } : { name: appString })
      : asObject(rawApp);
    const bundleId = asString(app.bundleId) ?? asString(app.bundle_id)
      ?? asString(toolParams.bundleId) ?? asString(toolParams.bundle_id);
    const displayAppName = Array.isArray(meta.tool_params_display)
      ? meta.tool_params_display
        .map((value) => asObject(value))
        .find((value) => asString(value.name) === "app")
      : undefined;
    const appName = asString(app.name) ?? asString(app.appName) ?? asString(toolParams.appName)
      ?? asString(toolParams.app_name) ?? asString(displayAppName?.value);
    const approvalKind = asString(meta.codex_approval_kind);
    const mode = asString(params.mode);
    if (approvalKind !== "mcp_tool_call" || (mode !== undefined && mode !== "form") || (!bundleId && !appName)) {
      this.#respond(message.id, { result: { action: "decline" } });
      return;
    }
    const tool = asString(toolParams.tool) ?? asString(toolParams.name) ?? asString(meta.tool_name)
      ?? asString(meta.tool) ?? "unknown";
    const operation = asString(toolParams.operation) ?? asString(meta.operation) ?? asString(meta.tool_title)
      ?? tool;
    const elicitationMessage = asString(params.message) ?? asString(params.reason) ?? operation;
    let approved = false;
    const approvalController = new AbortController();
    this.#approvalControllers.add(approvalController);
    try {
      approved = this.#approvalHandler
        ? await this.#approvalHandler({
          requestId: String(message.id),
          server: this.configuration.name,
          tool,
          ...(bundleId ? { bundleId } : {}),
          ...(appName ? { appName } : {}),
          operation,
          message: elicitationMessage,
        }, approvalController.signal)
        : false;
    } catch {
      approved = false;
    } finally {
      this.#approvalControllers.delete(approvalController);
    }
    if (!approved) {
      this.#respond(message.id, { result: { action: "decline" } });
      return;
    }
    // Approval is deliberately scoped to this active session. Do not emit a
    // persistent/global approval marker understood by other hosts.
    this.#respond(message.id, { result: {
      action: "accept",
      content: { source: "yeet-computer-use-approval", scope: "session", ...(bundleId ? { bundleId } : {}), ...(appName ? { appName } : {}) },
      scope: "session",
    } });
  }

  #respond(id: string | number, response: Record<string, unknown>): void {
    try { this.#send({ jsonrpc: "2.0", id, ...response }); } catch { /* connection closed */ }
  }
}

function encodeHeaderValue(value: string): string {
  const visibleAscii = /^[\x20-\x7E]+$/.test(value);
  const trimmed = value.trim() === value;
  const sentinel = value.startsWith("=?base64?") && value.endsWith("?=");
  if (visibleAscii && trimmed && !sentinel) return value;
  return `=?base64?${Buffer.from(value, "utf8").toString("base64")}?=`;
}

interface HeaderBinding { path: string[]; name: string; type: "string" | "integer" | "boolean" }

function collectHeaderBindings(schema: Record<string, unknown>, path: string[] = []): HeaderBinding[] {
  const bindings: HeaderBinding[] = [];
  const properties = asObject(schema.properties);
  for (const [propertyName, rawProperty] of Object.entries(properties)) {
    const property = asObject(rawProperty);
    const nextPath = [...path, propertyName];
    const annotation = asString(property["x-mcp-header"]);
    const type = asString(property.type);
    if (annotation !== undefined) {
      if (!annotation || !/^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/.test(annotation)) {
        throw new McpError(`Invalid x-mcp-header annotation: ${annotation ?? ""}`);
      }
      if (type !== "string" && type !== "integer" && type !== "boolean") {
        throw new McpError(`x-mcp-header ${annotation} must annotate string, integer, or boolean`);
      }
      bindings.push({ path: nextPath, name: annotation, type });
    }
    if (type === "object" && property.properties) bindings.push(...collectHeaderBindings(property, nextPath));
  }
  const seen = new Set<string>();
  for (const binding of bindings) {
    const key = binding.name.toLowerCase();
    if (seen.has(key)) throw new McpError(`Duplicate x-mcp-header annotation: ${binding.name}`);
    seen.add(key);
  }
  return bindings;
}

function valueAtPath(value: Record<string, unknown>, path: string[]): unknown {
  let current: unknown = value;
  for (const segment of path) current = asObject(current)[segment];
  return current;
}

function toolParameterHeaders(schema: Record<string, unknown>, args: Record<string, unknown>): Record<string, string> {
  const headers: Record<string, string> = {};
  for (const binding of collectHeaderBindings(schema)) {
    const value = valueAtPath(args, binding.path);
    if (value === undefined) continue;
    if (binding.type === "string" && typeof value !== "string") continue;
    if (binding.type === "integer" && (!Number.isSafeInteger(value) || typeof value !== "number")) continue;
    if (binding.type === "boolean" && typeof value !== "boolean") continue;
    headers[`Mcp-Param-${binding.name}`] = encodeHeaderValue(String(value));
  }
  return headers;
}

class HTTPMcpConnection implements McpConnection {
  readonly configuration: McpHTTPServerConfiguration;
  readonly #fetch: FetchLike;
  #nextId = 1;
  #era: "modern" | "legacy" = "modern";
  #protocol = MCP_PROTOCOL_VERSION;
  #sessionId: string | undefined;
  #initializing: Promise<void> | undefined;

  constructor(configuration: McpHTTPServerConfiguration, fetchImpl: FetchLike) {
    this.configuration = configuration;
    this.#fetch = fetchImpl;
  }

  get era(): "modern" | "legacy" { return this.#era; }
  get protocol(): string { return this.#protocol; }

  async connect(signal?: AbortSignal): Promise<void> {
    if (signal?.aborted) throw abortReason(signal);
  }

  async close(): Promise<void> {
    const sessionId = this.#sessionId;
    this.#sessionId = undefined;
    if (!sessionId) return;
    try {
      await this.#fetch(this.configuration.url, {
        method: "DELETE",
        headers: {
          "MCP-Protocol-Version": this.#protocol,
          "MCP-Session-Id": sessionId,
          ...(this.configuration.headers ?? {}),
        },
      });
    } catch {
      // Best-effort session cleanup.
    }
  }

  async request(method: string, params: Record<string, unknown> = {}, toolSchema?: Record<string, unknown>, signal?: AbortSignal): Promise<unknown> {
    if (signal?.aborted) throw abortReason(signal);
    let id = this.#nextId++;
    const request = async (protocol: string, modern: boolean): Promise<unknown> => {
      const finalParams = modern ? modernParams(params) : params;
      const headers: Record<string, string> = {
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
        "MCP-Protocol-Version": protocol,
        "Mcp-Method": method,
        ...(this.configuration.headers ?? {}),
        ...(this.#sessionId ? { "MCP-Session-Id": this.#sessionId } : {}),
      };
      const name = method === "resources/read" ? asString(params.uri) : asString(params.name);
      if (name && (method === "tools/call" || method === "resources/read" || method === "prompts/get")) {
        headers["Mcp-Name"] = encodeHeaderValue(name);
      }
      if (method === "tools/call" && toolSchema) {
        Object.assign(headers, toolParameterHeaders(toolSchema, asObject(params.arguments)));
      }

      const response = await this.#fetch(this.configuration.url, {
        method: "POST",
        headers,
        body: JSON.stringify({ jsonrpc: "2.0", id, method, params: finalParams }),
        ...(signal ? { signal } : {}),
      });
      const contentType = response.headers.get("content-type") ?? "";
      if (!response.ok && !contentType.includes("application/json")) {
        throw new McpError(`MCP HTTP ${response.status}: ${await response.text()}`, { server: this.configuration.name });
      }

      let message: JsonRpcResponse | undefined;
      if (contentType.includes("text/event-stream")) {
        for await (const event of parseSSE(response)) {
          if (!event.data) continue;
          const candidate = JSON.parse(event.data) as JsonRpcResponse;
          if (candidate.id === id) message = candidate;
        }
      } else {
        message = await response.json() as JsonRpcResponse;
      }
      if (!message) throw new McpError("MCP HTTP response did not include the final JSON-RPC response", { server: this.configuration.name });
      if (message.error) throw jsonRpcError(message.error, this.configuration.name);
      return message.result;
    };

    const legacyRequest = async (): Promise<unknown> => {
      try {
        return await request(this.#protocol, false);
      } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        if (!/server not initialized/i.test(message)) throw error;
        await this.#initializeLegacySession(signal);
        id = this.#nextId++;
        return request(this.#protocol, false);
      }
    };

    if (this.#era === "legacy") return legacyRequest();
    try {
      return await request(this.#protocol, true);
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      if (/server not initialized/i.test(message)) {
        this.#era = "legacy";
        this.#protocol = LEGACY_MCP_PROTOCOL_VERSION;
        await this.#initializeLegacySession(signal);
        id = this.#nextId++;
        return request(this.#protocol, false);
      }
      if (!/unsupported protocol version/i.test(message)) throw error;
      this.#era = "legacy";
      this.#protocol = LEGACY_MCP_PROTOCOL_VERSION;
      id = this.#nextId++;
      return legacyRequest();
    }
  }

  async #initializeLegacySession(signal?: AbortSignal): Promise<void> {
    if (this.#sessionId) return;
    if (this.#initializing) {
      await this.#initializing;
      return;
    }

    this.#initializing = (async () => {
      const id = this.#nextId++;
      const headers: Record<string, string> = {
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
        "MCP-Protocol-Version": LEGACY_MCP_PROTOCOL_VERSION,
        "Mcp-Method": "initialize",
        ...(this.configuration.headers ?? {}),
      };
      const response = await this.#fetch(this.configuration.url, {
        method: "POST",
        headers,
        body: JSON.stringify({
          jsonrpc: "2.0",
          id,
          method: "initialize",
          params: {
            protocolVersion: LEGACY_MCP_PROTOCOL_VERSION,
            capabilities: CLIENT_CAPABILITIES,
            clientInfo: CLIENT_INFO,
          },
        }),
        ...(signal ? { signal } : {}),
      });
      const contentType = response.headers.get("content-type") ?? "";
      if (!response.ok && !contentType.includes("application/json")) {
        throw new McpError(`MCP HTTP ${response.status}: ${await response.text()}`, { server: this.configuration.name });
      }

      let message: JsonRpcResponse | undefined;
      if (contentType.includes("text/event-stream")) {
        for await (const event of parseSSE(response)) {
          if (!event.data) continue;
          const candidate = JSON.parse(event.data) as JsonRpcResponse;
          if (candidate.id === id) message = candidate;
        }
      } else {
        message = await response.json() as JsonRpcResponse;
      }
      if (!message) throw new McpError("MCP HTTP initialize did not include a JSON-RPC response", { server: this.configuration.name });
      if (message.error) throw jsonRpcError(message.error, this.configuration.name);

      const result = asObject(message.result);
      this.#protocol = asString(result.protocolVersion) ?? LEGACY_MCP_PROTOCOL_VERSION;
      this.#era = "legacy";
      this.#sessionId = response.headers.get("mcp-session-id") ?? undefined;

      const initializedHeaders: Record<string, string> = {
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
        "MCP-Protocol-Version": this.#protocol,
        "Mcp-Method": "notifications/initialized",
        ...(this.configuration.headers ?? {}),
        ...(this.#sessionId ? { "MCP-Session-Id": this.#sessionId } : {}),
      };
      const initialized = await this.#fetch(this.configuration.url, {
        method: "POST",
        headers: initializedHeaders,
        body: JSON.stringify({
          jsonrpc: "2.0",
          method: "notifications/initialized",
          params: {},
        }),
        ...(signal ? { signal } : {}),
      });
      if (!initialized.ok) {
        throw new McpError(`MCP HTTP ${initialized.status}: ${await initialized.text()}`, { server: this.configuration.name });
      }
    })();

    try {
      await this.#initializing;
    } finally {
      this.#initializing = undefined;
    }
  }
}

export interface McpManagerOptions {
  configDir?: string;
  fetch?: FetchLike;
  nativeAppApproval?: NativeAppApprovalHandler;
}

export class McpManager {
  readonly configDir: string;
  readonly configPath: string;
  readonly auth: McpAuth;
  readonly #fetch: FetchLike;
  readonly #nativeAppApproval: NativeAppApprovalHandler | undefined;
  readonly #connections = new Map<string, McpConnection>();
  readonly #runtimeServers = new Map<string, McpServerConfiguration>();

  constructor(options: McpManagerOptions = {}) {
    this.configDir = options.configDir ?? defaultConfigDirectory();
    this.configPath = join(this.configDir, "mcp.json");
    this.#fetch = options.fetch ?? fetch;
    this.auth = new McpAuth(this.configDir, this.#fetch);
    this.#nativeAppApproval = options.nativeAppApproval;
  }

  async ensure(): Promise<void> {
    await mkdir(this.configDir, { recursive: true, mode: 0o700 });
    await chmod(this.configDir, 0o700);
    try { await chmod(this.configPath, 0o600); }
    catch (error) {
      if ((error as { code?: string }).code !== "ENOENT") throw error;
      await atomicJsonWrite(this.configPath, { version: 1, servers: {} } satisfies McpConfigFile);
    }
  }

  async login(name: string, options: { token?: string; clientId?: string; scope?: string; finish?: boolean; logout?: boolean }): Promise<string> {
    await this.ensure();
    const [server] = await this.#targetServers(name);
    if (!server || server.transport !== "http") throw new McpError("MCP login requires an HTTP server");
    await this.disconnect(name);
    if (options.logout) { await this.auth.save(name); return ""; }
    if (options.finish) { await this.auth.finish(name); return ""; }
    if (options.token !== undefined) {
      if (!options.token.trim() || /[\r\n]/.test(options.token)) throw new McpError("Invalid bearer token");
      await this.auth.save(name, { url: server.url, access_token: options.token });
      return "";
    }
    return this.auth.start(name, server.url, options.clientId, options.scope);
  }

  async setServer(configuration: McpServerConfiguration): Promise<McpServerConfiguration> {
    await this.ensure();
    const normalized = normalizeConfiguration(configuration);
    await this.disconnect(normalized.name);
    const config = await readConfig(this.configPath);
    config.servers[normalized.name] = normalized;
    await atomicJsonWrite(this.configPath, config);
    return normalized;
  }

  async removeServer(name: string): Promise<boolean> {
    await this.ensure();
    await this.disconnect(name);
    const config = await readConfig(this.configPath);
    const existed = name in config.servers;
    delete config.servers[name];
    await this.auth.save(name);
    await atomicJsonWrite(this.configPath, config);
    return existed;
  }

  /**
   * Register an in-memory MCP-compatible runtime without writing it to
   * ~/.yeet/mcp.json or exposing it through the normal configured-server list.
   * This is used by first-party bridges such as Open Computer Use whose
   * transport is an implementation detail rather than a user MCP capability.
   */
  async setRuntimeServer(configuration: McpServerConfiguration): Promise<McpServerConfiguration> {
    const normalized = normalizeConfiguration(configuration);
    await this.disconnect(normalized.name);
    this.#runtimeServers.set(normalized.name, normalized);
    return normalized;
  }

  async removeRuntimeServer(name: string): Promise<boolean> {
    await this.disconnect(name);
    return this.#runtimeServers.delete(name);
  }

  async listServers(): Promise<McpServerStatus[]> {
    await this.ensure();
    const config = await readConfig(this.configPath);
    return Object.values(config.servers)
      .sort((a, b) => a.name.localeCompare(b.name))
      .map((server) => {
        const connection = this.#connections.get(server.name);
        return {
          ...server,
          connected: Boolean(connection),
          ...(connection?.protocol ? { protocol: connection.protocol } : {}),
          ...(connection?.era ? { era: connection.era } : {}),
        };
      });
  }

  async listTools(server?: string, signal?: AbortSignal): Promise<McpTool[]> {
    const servers = await this.#targetServers(server);
    const output: McpTool[] = [];
    for (const configuration of servers) {
      const connection = await this.#connection(configuration.name, signal);
      let cursor: string | undefined;
      do {
        const result = asObject(await withTimeout(
          (requestSignal) => connection.request("tools/list", cursor ? { cursor } : {}, undefined, requestSignal),
          MCP_REQUEST_TIMEOUT_MS,
          `MCP tools/list for ${configuration.name}`,
          signal,
        ));
        const tools = Array.isArray(result.tools) ? result.tools : [];
        for (const raw of tools) {
          const tool = asObject(raw);
          const name = asString(tool.name);
          if (!name) continue;
          const inputSchema = asObject(tool.inputSchema);
          if (configuration.transport === "http") {
            try { collectHeaderBindings(inputSchema); } catch { continue; }
          }
          output.push({
            server: configuration.name,
            name,
            qualifiedName: `${configuration.name}/${name}`,
            inputSchema,
            ...(asString(tool.title) ? { title: asString(tool.title)! } : {}),
            ...(asString(tool.description) ? { description: asString(tool.description)! } : {}),
            ...(tool.outputSchema ? { outputSchema: asObject(tool.outputSchema) } : {}),
            ...(tool.annotations ? { annotations: asObject(tool.annotations) } : {}),
          });
        }
        cursor = asString(result.nextCursor);
      } while (cursor);
    }
    return output.sort((left, right) => left.qualifiedName.localeCompare(right.qualifiedName));
  }

  async callTool(server: string, name: string, args: Record<string, unknown> = {}, signal?: AbortSignal): Promise<McpCallToolResult> {
    const connection = await this.#connection(server, signal);
    const tool = (await this.listTools(server, signal)).find((candidate) => candidate.name === name);
    if (!tool) throw new McpError(`Unknown MCP tool ${server}/${name}`, { server });
    const result = asObject(await connection.request("tools/call", { name, arguments: args }, tool.inputSchema, signal));
    return {
      content: Array.isArray(result.content) ? result.content : [],
      ...(result.structuredContent !== undefined ? { structuredContent: result.structuredContent } : {}),
      ...(typeof result.isError === "boolean" ? { isError: result.isError } : {}),
      ...(result.feedback !== undefined ? { feedback: result.feedback } : {}),
      ...(result._meta ? { _meta: asObject(result._meta) } : {}),
    };
  }

  async callQualifiedTool(qualifiedName: string, args: Record<string, unknown> = {}, signal?: AbortSignal): Promise<McpCallToolResult> {
    const slash = qualifiedName.indexOf("/");
    if (slash <= 0 || slash === qualifiedName.length - 1) throw new Error(`MCP tool must use server/tool form: ${qualifiedName}`);
    return this.callTool(qualifiedName.slice(0, slash), qualifiedName.slice(slash + 1), args, signal);
  }

  async listResources(server?: string): Promise<McpResource[]> {
    const servers = await this.#targetServers(server);
    const output: McpResource[] = [];
    for (const configuration of servers) {
      const connection = await this.#connection(configuration.name);
      let cursor: string | undefined;
      do {
        const result = asObject(await connection.request("resources/list", cursor ? { cursor } : {}));
        for (const raw of Array.isArray(result.resources) ? result.resources : []) {
          const resource = asObject(raw);
          const uri = asString(resource.uri);
          const name = asString(resource.name);
          if (!uri || !name) continue;
          output.push({
            server: configuration.name,
            uri,
            name,
            ...(asString(resource.title) ? { title: asString(resource.title)! } : {}),
            ...(asString(resource.description) ? { description: asString(resource.description)! } : {}),
            ...(asString(resource.mimeType) ? { mimeType: asString(resource.mimeType)! } : {}),
          });
        }
        cursor = asString(result.nextCursor);
      } while (cursor);
    }
    return output;
  }

  async readResource(server: string, uri: string): Promise<McpReadResourceResult> {
    const result = asObject(await (await this.#connection(server)).request("resources/read", { uri }));
    return {
      contents: Array.isArray(result.contents) ? result.contents : [],
      ...(result._meta ? { _meta: asObject(result._meta) } : {}),
    };
  }

  async listPrompts(server?: string): Promise<McpPrompt[]> {
    const servers = await this.#targetServers(server);
    const output: McpPrompt[] = [];
    for (const configuration of servers) {
      const connection = await this.#connection(configuration.name);
      let cursor: string | undefined;
      do {
        const result = asObject(await connection.request("prompts/list", cursor ? { cursor } : {}));
        for (const raw of Array.isArray(result.prompts) ? result.prompts : []) {
          const prompt = asObject(raw);
          const name = asString(prompt.name);
          if (!name) continue;
          const argumentsValue = Array.isArray(prompt.arguments)
            ? prompt.arguments.map((value) => {
                const argument = asObject(value);
                return {
                  name: asString(argument.name) ?? "",
                  ...(asString(argument.description) ? { description: asString(argument.description)! } : {}),
                  ...(typeof argument.required === "boolean" ? { required: argument.required } : {}),
                };
              }).filter((argument) => argument.name)
            : undefined;
          output.push({
            server: configuration.name,
            name,
            qualifiedName: `${configuration.name}/${name}`,
            ...(asString(prompt.title) ? { title: asString(prompt.title)! } : {}),
            ...(asString(prompt.description) ? { description: asString(prompt.description)! } : {}),
            ...(argumentsValue ? { arguments: argumentsValue } : {}),
          });
        }
        cursor = asString(result.nextCursor);
      } while (cursor);
    }
    return output;
  }

  async getPrompt(server: string, name: string, args: Record<string, string> = {}): Promise<McpGetPromptResult> {
    const result = asObject(await (await this.#connection(server)).request("prompts/get", { name, arguments: args }));
    return {
      messages: Array.isArray(result.messages) ? result.messages : [],
      ...(asString(result.description) ? { description: asString(result.description)! } : {}),
      ...(result._meta ? { _meta: asObject(result._meta) } : {}),
    };
  }

  async disconnect(name: string): Promise<void> {
    const connection = this.#connections.get(name);
    this.#connections.delete(name);
    await connection?.close();
  }

  async close(): Promise<void> {
    for (const pending of this.auth.pending.values()) pending.close();
    this.auth.pending.clear();
    const connections = [...this.#connections.values()];
    this.#connections.clear();
    await Promise.all(connections.map((connection) => connection.close()));
  }

  async #targetServers(server?: string): Promise<McpServerConfiguration[]> {
    if (server) {
      const runtime = this.#runtimeServers.get(server);
      if (runtime) return [runtime];
    }
    const config = await readConfig(this.configPath);
    if (server) {
      const found = config.servers[server];
      if (!found) throw new McpError(`Unknown MCP server: ${server}`, { server });
      return [found];
    }
    return Object.values(config.servers).sort((a, b) => a.name.localeCompare(b.name));
  }

  async #connection(name: string, signal?: AbortSignal): Promise<McpConnection> {
    const existing = this.#connections.get(name);
    if (existing) return existing;
    if (signal?.aborted) throw abortReason(signal);
    await this.ensure();
    const runtime = this.#runtimeServers.get(name);
    const config = runtime ? undefined : await readConfig(this.configPath);
    const configuration = runtime ?? config?.servers[name];
    if (!configuration) throw new McpError(`Unknown MCP server: ${name}`, { server: name });
    const connection: McpConnection = configuration.transport === "stdio"
      ? new StdioMcpConnection(configuration, this.#nativeAppApproval)
       : new HTTPMcpConnection(configuration, async (input, init) => {
        const token = await this.auth.bearer(name, configuration.url);
        if (!token) return this.#fetch(input, init);
        const headers = new Headers(init?.headers);
        headers.set("Authorization", `Bearer ${token}`);
        return this.#fetch(input, { ...init, headers, redirect: "error" });
      });
    await withTimeout(
      (connectSignal) => connection.connect(connectSignal),
      MCP_CONNECT_TIMEOUT_MS,
      `MCP connection to ${name}`,
      signal,
    );
    this.#connections.set(name, connection);
    return connection;
  }
}
```

#### `RuntimeSource/src/request-policy.ts` (§10.x)
```ts
import type { CallRequest } from "./types.js";
import { parseModelId } from "./types.js";

type ReasoningLevel = "low" | "medium" | "high" | "xhigh" | "max";

function record(value: unknown): Record<string, unknown> {
  return value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function selectedReasoningLevel(request: CallRequest): ReasoningLevel | undefined {
  const value = request.metadata?.reasoningLevel?.trim().toLowerCase();
  return (["low", "medium", "high", "xhigh", "max"] as const).find((level) => level === value);
}

function isAuxiliary(request: CallRequest): boolean {
  return request.metadata?.purpose === "session-title" || request.metadata?.purpose === "context-compaction";
}

function gptVersion(model: string): { major: number; minor: number } | undefined {
  const match = /^gpt-(\d+)(?:\.(\d+))?/.exec(model);
  if (!match) return undefined;
  return { major: Number(match[1]), minor: Number(match[2] ?? 0) };
}

function openAIAuxiliaryEffort(model: string): "minimal" | "none" | "low" {
  const version = gptVersion(model);
  if (!version) return "minimal";
  if (version.major > 5) return "low";
  if (version.major === 5 && version.minor >= 6) return "none";
  return "minimal";
}

function normalizeOpenAIEffort(model: string, requested: ReasoningLevel): ReasoningLevel {
  const version = gptVersion(model);
  if ((requested === "xhigh" || requested === "max")
      && !(version && (version.major > 5 || (version.major === 5 && version.minor >= 6)))) {
    return "high";
  }
  return requested;
}

/** Parse `claude-<family>-<major>[.-<minor>]` ignoring dated suffixes (8 digits) and case. */
function claudeVersion(model: string): { family: string; major: number; minor: number } | undefined {
  const match = /^claude-(fable|mythos|opus|sonnet|haiku)-(\d{1,2})(?:[.-](\d{1,2}))?(?![\d])/i.exec(model.trim());
  if (!match) return undefined;
  return { family: (match[1] ?? "").toLowerCase(), major: Number(match[2]), minor: Number(match[3] ?? 0) };
}

function anthropicEffort(model: string, requested: ReasoningLevel): ReasoningLevel | undefined {
  const version = claudeVersion(model);
  if (!version) return undefined;
  const modern = version.major >= 5 || (version.major === 4 && version.minor >= 6 && version.family !== "haiku");
  if (!modern) return undefined;
  if ((requested === "xhigh" || requested === "max") && version.major === 4 && version.minor === 6) return "high";
  return requested;
}

function supportsAnthropicProgressUpdates(model: string): boolean {
  return /^claude-(?:fable|mythos)-5(?:\.|-|$)/.test(model)
    || /^claude-(?:opus|sonnet)-5[.-](?:5|[6-9]|\d{2,})(?:-|$)/.test(model)
    || /^claude-(?:fable|mythos|opus|sonnet)-[6-9](?:\.|-|$)/.test(model);
}

function geminiThinkingConfig(model: string, requested: ReasoningLevel): Record<string, unknown> | undefined {
  if (/^gemini-3(?:\.|-|$)/.test(model)) {
    let thinkingLevel: "low" | "medium" | "high" = requested === "xhigh" || requested === "max"
      ? "high"
      : requested;
    if (/^gemini-3-pro-preview(?:-|$)/.test(model) && thinkingLevel === "medium") thinkingLevel = "high";
    if (/^gemini-3\.1-flash-lite-image(?:-|$)/.test(model) && thinkingLevel !== "high") thinkingLevel = "high";
    return { thinkingLevel };
  }
  if (/^gemini-2\.5-(?:pro|flash|flash-lite)(?:-|$)/.test(model)) {
    const thinkingBudget = requested === "low" ? 1_024 : requested === "medium" ? 8_192 : 24_576;
    return { thinkingBudget };
  }
  return undefined;
}

/** Apply one provider-aware reasoning policy without overriding explicit raw provider choices. */
export function withReasoningPolicy(request: CallRequest): CallRequest {
  const parsed = parseModelId(request.model);
  const requested = selectedReasoningLevel(request);
  const auxiliary = isAuxiliary(request);
  const existing = request.providerOptions ?? {};
  const openCode = parsed.provider === "opencode" || parsed.provider === "opencode-go";
  const routedModel = parsed.model.includes("/") ? parsed.model.slice(parsed.model.indexOf("/") + 1) : parsed.model;
  const anthropicRoute = parsed.provider === "anthropic"
    || parsed.provider === "claude"
    || parsed.provider === "claude-api"
    || (openCode && routedModel.startsWith("claude-"));
  const geminiRoute = parsed.provider === "gemini"
    || parsed.provider === "gemini-web"
    || (openCode && routedModel.startsWith("gemini-"));

  if (["openai", "codex-cli", "opencode", "opencode-go"].includes(parsed.provider)
      && /^(?:gpt-|o\d|muse-spark-|grok-)/.test(routedModel)) {
    if (existing.reasoning !== undefined) {
      const reasoning = record(existing.reasoning);
      return reasoning.summary !== undefined ? request : {
        ...request, providerOptions: { ...existing, reasoning: { ...reasoning, summary: "auto" } },
      };
    }
    const effort = requested
      ? normalizeOpenAIEffort(routedModel, requested)
      : auxiliary
        ? openAIAuxiliaryEffort(routedModel)
        : "low";
    return {
      ...request,
      providerOptions: { ...existing, reasoning: { effort, summary: "auto" } },
    };
  }

  if (anthropicRoute) {
    const outputConfig = record(existing.output_config);
    const effort = anthropicEffort(routedModel, requested ?? (auxiliary ? "low" : "high"));
    const adaptive = effort !== undefined || /^claude-mythos-preview(?:-|$)/.test(routedModel);
    const manual = /^claude-(?:sonnet|opus|haiku)-4(?:[.-](?:1|5))?(?:-|$)/.test(routedModel)
      || /^claude-3[.-]7-sonnet(?:-|$)/.test(routedModel);
    // Effort alone does not turn on Claude thinking. Both subscription OAuth
    // (Claude Code) and API-key routes need the native thinking option.
    // Forced tool choices and explicit temperatures must retain their execution
    // semantics rather than being silently rewritten to enable thinking.
    let thinking = existing.thinking;
    const compatible = request.toolChoice !== "required" && typeof request.toolChoice !== "object"
      && (request.temperature === undefined || request.temperature === 1);
    if (!auxiliary && compatible && thinking === undefined) {
      if (adaptive) {
        thinking = supportsAnthropicProgressUpdates(routedModel)
          ? { type: "adaptive", display: "updates" }
          : { type: "adaptive" };
      } else if (manual) {
        const maximum = request.maxTokens ?? 4_096;
        const desired = requested === "medium" ? 8_192 : requested && requested !== "low" ? 24_576 : 1_024;
        const budget = Math.min(desired, Math.floor(maximum / 2));
        if (budget >= 1_024) thinking = { type: "enabled", budget_tokens: budget };
      }
    }
    const addEffort = outputConfig.effort === undefined && effort && (requested || auxiliary);
    if (thinking === existing.thinking && !addEffort) return request;
    return {
      ...request,
      providerOptions: {
        ...existing,
        ...(thinking !== undefined ? { thinking } : {}),
        ...(addEffort ? { output_config: { ...outputConfig, effort } } : {}),
      },
    };
  }

  if (geminiRoute) {
    const generationConfig = record(existing.generationConfig);
    const supported = geminiThinkingConfig(routedModel, requested ?? "low");
    if (!supported) return request;
    const explicit = generationConfig.thinkingConfig;
    const thinkingConfig = {
      ...(explicit !== undefined ? record(explicit) : requested || auxiliary ? supported : {}),
      // Thought summaries power live reasoning status; leave explicit opt-outs intact.
      ...(!auxiliary && record(explicit).includeThoughts === undefined ? { includeThoughts: true } : {}),
    };
    if (auxiliary && explicit !== undefined) return request;
    return {
      ...request,
      providerOptions: {
        ...existing,
        generationConfig: { ...generationConfig, thinkingConfig },
      },
    };
  }

  if (parsed.provider === "exaone") {
    // K-EXAONE always reasons; reasoning_effort accepts low / high / max.
    // preserve_thinking keeps prior reasoning across agent tool turns, as the
    // EXAONE docs recommend for agentic and multi-turn use.
    const kwargs = record(existing.chat_template_kwargs);
    const effort = existing.reasoning_effort !== undefined ? undefined
      : requested === "low" ? "low"
      : requested === "medium" || requested === "high" ? "high"
      : requested === "xhigh" || requested === "max" ? "max"
      : auxiliary ? "low" : undefined;
    return {
      ...request,
      providerOptions: {
        ...existing,
        ...(effort ? { reasoning_effort: effort } : {}),
        chat_template_kwargs: { preserve_thinking: true, ...kwargs },
      },
    };
  }

  if (parsed.provider === "openrouter") {
    // Request returned reasoning even at the default effort. OpenRouter can
    // otherwise omit it, leaving the shared transcript with no middle phase.
    const reasoning = record(existing.reasoning);
    if (existing.reasoning !== undefined) {
      // Do not undo explicit opt-outs (enabled:false / exclude:true), token
      // budgets, or effort choices supplied by the caller.
      if (reasoning.enabled !== undefined || reasoning.effort !== undefined || reasoning.max_tokens !== undefined) return request;
      return { ...request, providerOptions: { ...existing, reasoning: { ...reasoning, enabled: true } } };
    }
    const [vendor, ...modelParts] = parsed.model.split("/");
    const routedModel = modelParts.join("/");
    const baseEffort = requested ?? "low";
    const effort = vendor === "openai" && routedModel
      ? normalizeOpenAIEffort(routedModel, baseEffort)
      : baseEffort;
    return {
      ...request,
      providerOptions: { ...existing, reasoning: requested || auxiliary ? { effort } : { enabled: true } },
    };
  }

  // Custom OpenAI-compatible providers can opt into the common reasoning field.
  // If they reject it, the adapter's selective unsupported-parameter retry removes
  // only `reasoning` while preserving native tools and the rest of the request.
  if ([
    "openai", "codex-cli", "opencode", "opencode-go", "openrouter", "exaone",
    "anthropic", "claude", "claude-api", "antigravity", "gemini", "gemini-web",
  ].includes(parsed.provider)) return request;

  if (requested && existing.reasoning === undefined
      && !["anthropic", "claude", "gemini", "gemini-web"].includes(parsed.provider)) {
    return {
      ...request,
      providerOptions: { ...existing, reasoning: { effort: requested } },
    };
  }

  return request;
}
```


#### `src/mcp_server/http/auth_support.rs`
```rust
use std::collections::HashMap;

use anyhow::{Result, bail};
use serde_json::{Value, json};
use url::Url;

use super::wire::HttpResponse;
use crate::mcp_server::auth::{AuthMode, AuthorizationRequest, OAuthRuntime, bearer_token};

pub(super) fn mcp_authorized(
    headers: &HashMap<String, String>,
    oauth: &OAuthRuntime,
    auth_mode: AuthMode,
    oauth_enabled: bool,
) -> Result<bool> {
    let header = headers.get("authorization").map(String::as_str);
    if auth_mode == AuthMode::None && !oauth_enabled {
        return Ok(true);
    }

    let Some(token) = bearer_token(header) else {
        return Ok(false);
    };

    // OAuth is additive to key authentication. In particular, selecting OAuth
    // as the primary mode must not disable an already configured access key.
    if matches!(auth_mode, AuthMode::Key | AuthMode::Oauth)
        && oauth.auth_store().verify_key(token)?
    {
        return Ok(true);
    }

    if oauth_enabled {
        oauth.verify_oauth_token(token)
    } else {
        Ok(false)
    }
}

pub(super) fn payload_contains_method(payload: &Value, method: &str) -> bool {
    let mut pending = vec![payload];
    while let Some(value) = pending.pop() {
        match value {
            Value::Array(items) => pending.extend(items.iter()),
            Value::Object(object)
                if object.get("method").and_then(Value::as_str) == Some(method) =>
            {
                return true;
            }
            _ => {}
        }
    }
    false
}

pub(super) fn ensure_oauth_mode(oauth: &OAuthRuntime) -> Result<()> {
    if !oauth.auth_store().status()?.oauth_enabled {
        bail!("OAuth authentication is not enabled for this MCP daemon");
    }
    Ok(())
}

pub(super) fn unauthorized_response(
    mode: AuthMode,
    oauth_enabled: bool,
    issuer: &Url,
) -> HttpResponse {
    let mut response = HttpResponse::json(401, json!({"error":"unauthorized"}));
    let challenge = if oauth_enabled || mode == AuthMode::Oauth {
        let metadata = issuer
            .join(".well-known/oauth-protected-resource")
            .expect("metadata URL");
        format!("Bearer resource_metadata=\"{}\", scope=\"mcp\"", metadata)
    } else {
        "Bearer".into()
    };
    response
        .headers
        .push(("WWW-Authenticate".into(), challenge));
    response
}

pub(super) fn attach_protocol_version(payload: &mut Value, version: &str) {
    if let Some(items) = payload.as_array_mut() {
        for item in items {
            attach_protocol_version(item, version);
        }
        return;
    }
    let Some(object) = payload.as_object_mut() else {
        return;
    };
    let params = object.entry("params").or_insert_with(|| json!({}));
    let Some(params) = params.as_object_mut() else {
        return;
    };
    let meta = params.entry("_meta").or_insert_with(|| json!({}));
    let Some(meta) = meta.as_object_mut() else {
        return;
    };
    meta.entry("io.modelcontextprotocol/protocolVersion")
        .or_insert_with(|| json!(version));
}

pub(super) fn authorization_page(request: &AuthorizationRequest) -> String {
    let state = request.state.as_deref().unwrap_or("");
    format!(
        "<!doctype html><meta charset=\"utf-8\"><title>Authorize Yeet MCP</title>\
<style>body{{font:16px system-ui;max-width:620px;margin:10vh auto;padding:24px}}input,button{{font:inherit;padding:10px;width:100%;box-sizing:border-box}}code{{overflow-wrap:anywhere}}</style>\
<h1>Authorize Yeet MCP</h1><p>Client: <code>{}</code></p><p>Resource: <code>{}</code></p>\
<form method=\"post\" action=\"/authorize\">\
<input type=\"hidden\" name=\"response_type\" value=\"code\">\
<input type=\"hidden\" name=\"client_id\" value=\"{}\">\
<input type=\"hidden\" name=\"redirect_uri\" value=\"{}\">\
<input type=\"hidden\" name=\"state\" value=\"{}\">\
<input type=\"hidden\" name=\"code_challenge\" value=\"{}\">\
<input type=\"hidden\" name=\"code_challenge_method\" value=\"S256\">\
<input type=\"hidden\" name=\"resource\" value=\"{}\">\
<input type=\"hidden\" name=\"scope\" value=\"{}\">\
<label>Authorization key<br><input autofocus type=\"password\" name=\"access_key\" autocomplete=\"current-password\" required></label><p><button type=\"submit\">Authorize</button></p></form>",
        html_escape(&request.client_id),
        html_escape(&request.resource),
        html_escape(&request.client_id),
        html_escape(&request.redirect_uri),
        html_escape(state),
        html_escape(&request.code_challenge),
        html_escape(&request.resource),
        html_escape(&request.scope),
    )
}

fn html_escape(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

/// Blocks browser-originated requests (DNS rebinding / cross-site calls) whose
/// `Origin` is neither loopback nor its configured public URL (a Host match is not enough: a rebound attacker domain matches its own Host).
/// Requests without `Origin` come from non-browser MCP clients.
pub(super) fn browser_origin_allowed(headers: &HashMap<String, String>, public_url: &Url) -> bool {
    let Some(origin) = headers.get("origin") else {
        return true;
    };
    let Ok(origin) = Url::parse(origin) else {
        return false;
    };
    let Some(host) = origin.host_str() else {
        return false;
    };
    if matches!(host, "localhost" | "127.0.0.1" | "[::1]" | "::1") {
        return true;
    }
    if origin.host_str() == public_url.host_str() && origin.port() == public_url.port() {
        return true;
    }
    false
}
```

#### `src/mcp_server/http/runtime_support.rs`
```rust
//! Small, side-effect-free helpers for MCP runtime admission and error shaping.

use super::{
    HttpResponse, LegacyAffinityState, MCP_LEGACY_HANDLE_IDLE_TTL, MCP_LEGACY_STICKY_IDLE_TTL,
};
use crate::mcp_server::jsonrpc_error;
use serde_json::Value;
use std::time::Instant;

impl LegacyAffinityState {
    pub(super) fn prune_expired_handles(&mut self, now: Instant) {
        self.handles.retain(|_, binding| {
            now.saturating_duration_since(binding.last_used) < MCP_LEGACY_HANDLE_IDLE_TTL
        });
        let handles = &self.handles;
        self.handle_order
            .retain(|handle| handles.contains_key(handle));
    }

    pub(super) fn prune_expired_sticky(&mut self, now: Instant) {
        self.sticky.retain(|_, binding| {
            now.saturating_duration_since(binding.last_used) < MCP_LEGACY_STICKY_IDLE_TTL
        });
    }

    pub(super) fn lane_is_pinned(&self, lane: usize) -> bool {
        self.handles.values().any(|binding| binding.lane == lane)
            || self.sticky.values().any(|binding| binding.lane == lane)
    }

    pub(super) fn forget_preferred_lane(&mut self, lane: usize) {
        self.preferred.retain(|_, owner| *owner != lane);
    }
}

#[cfg(test)]
#[test]
fn expired_sticky_affinity_no_longer_pins_lane() {
    let now = Instant::now();
    let mut affinity = LegacyAffinityState::default();
    affinity.sticky.insert(
        "shell:/tmp/expired".into(),
        super::LegacyStickyAffinity {
            lane: 3,
            last_used: now
                .checked_sub(MCP_LEGACY_STICKY_IDLE_TTL + std::time::Duration::from_secs(1))
                .expect("test instant supports sticky TTL"),
        },
    );

    assert!(affinity.lane_is_pinned(3));
    affinity.prune_expired_sticky(now);
    assert!(!affinity.lane_is_pinned(3));
}

#[derive(Debug)]
pub(super) struct JsonRpcErrorShape {
    ids: Vec<Value>,
    batch: bool,
}

impl JsonRpcErrorShape {
    pub(super) fn from_payload(payload: &Value) -> Self {
        fn response_id(value: &Value) -> Option<Value> {
            match value {
                Value::Object(object) => object.get("id").cloned(),
                _ => Some(Value::Null),
            }
        }
        match payload {
            Value::Array(items) => Self {
                ids: items.iter().filter_map(response_id).collect(),
                batch: true,
            },
            value => Self {
                ids: response_id(value).into_iter().collect(),
                batch: false,
            },
        }
    }

    pub(super) fn into_response(self, code: i64, message: String) -> HttpResponse {
        if self.ids.is_empty() {
            return HttpResponse::empty(202);
        }
        let mut responses = self
            .ids
            .into_iter()
            .map(|id| jsonrpc_error(id, code, message.clone()))
            .collect::<Vec<_>>();
        if self.batch {
            HttpResponse::json(200, Value::Array(responses))
        } else {
            HttpResponse::json(
                200,
                responses
                    .pop()
                    .expect("non-batch JSON-RPC error response has one id"),
            )
        }
    }
}

pub(super) fn mcp_jsonrpc_error_response(
    payload: &Value,
    code: i64,
    message: String,
) -> HttpResponse {
    JsonRpcErrorShape::from_payload(payload).into_response(code, message)
}
```

#### `src/mcp_server/http/wire.rs`
```rust
//! HTTP endpoint URL normalization plus bounded HTTP/1 request/response wire handling.

use super::*;

pub(super) fn inferred_public_url(bind_host: &str, address: SocketAddr) -> Result<Url> {
    if matches!(bind_host, "0.0.0.0" | "::") {
        bail!(
            "--public-url is required for wildcard MCP binds; use the externally reachable /mcp URL"
        );
    }
    let host = if bind_host.is_empty() {
        address.ip().to_string()
    } else {
        bind_host.to_owned()
    };
    let host = if host.contains(':') {
        format!("[{host}]")
    } else {
        host
    };
    Url::parse(&format!("http://{host}:{}/mcp", address.port())).map_err(Into::into)
}

pub(super) fn normalize_public_url(mut url: Url) -> Result<Url> {
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        bail!("--public-url must be an HTTP(S) MCP endpoint without credentials/query/fragment");
    }
    if url.path() == "/" || url.path().is_empty() {
        url.set_path("/mcp");
    }
    Ok(url)
}

pub(super) fn issuer_for_resource(resource: &Url) -> Result<Url> {
    let mut issuer = resource.clone();
    issuer.set_path("/");
    issuer.set_query(None);
    issuer.set_fragment(None);
    Ok(issuer)
}

#[derive(Debug)]
pub(super) struct HttpRequest {
    pub(super) method: String,
    pub(super) target: String,
    pub(super) headers: HashMap<String, String>,
    pub(super) body: Vec<u8>,
}

pub(super) fn read_request(stream: &mut TcpStream) -> Result<HttpRequest> {
    let mut buffer = Vec::new();
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        let count = stream.read(&mut chunk)?;
        if count == 0 {
            bail!("HTTP connection closed before request headers");
        }
        buffer.extend_from_slice(&chunk[..count]);
        if buffer.len() > MAX_HEADER_BYTES {
            bail!("HTTP headers exceed {MAX_HEADER_BYTES} bytes");
        }
        if let Some(index) = find_bytes(&buffer, b"\r\n\r\n") {
            break index + 4;
        }
    };
    let header_text = std::str::from_utf8(&buffer[..header_end - 4])?;
    let mut lines = header_text.split("\r\n");
    let request_line = lines
        .next()
        .ok_or_else(|| anyhow!("missing HTTP request line"))?;
    let mut request_parts = request_line.split_whitespace();
    let method = request_parts
        .next()
        .ok_or_else(|| anyhow!("missing HTTP method"))?
        .to_owned();
    let target = request_parts
        .next()
        .ok_or_else(|| anyhow!("missing HTTP target"))?
        .to_owned();
    let version = request_parts
        .next()
        .ok_or_else(|| anyhow!("missing HTTP version"))?;
    if !matches!(version, "HTTP/1.1" | "HTTP/1.0") {
        bail!("unsupported HTTP version: {version}");
    }
    let mut headers = HashMap::new();
    for line in lines {
        let (name, value) = line
            .split_once(':')
            .ok_or_else(|| anyhow!("malformed HTTP header"))?;
        headers.insert(name.trim().to_ascii_lowercase(), value.trim().to_owned());
    }
    let content_length = headers
        .get("content-length")
        .map(|value| value.parse::<usize>())
        .transpose()
        .context("invalid Content-Length")?
        .unwrap_or(0);
    if content_length > MAX_BODY_BYTES {
        bail!("HTTP body exceeds {MAX_BODY_BYTES} bytes");
    }
    while buffer.len() - header_end < content_length {
        let count = stream.read(&mut chunk)?;
        if count == 0 {
            bail!("HTTP connection closed before request body completed");
        }
        buffer.extend_from_slice(&chunk[..count]);
    }
    Ok(HttpRequest {
        method,
        target,
        headers,
        body: buffer[header_end..header_end + content_length].to_vec(),
    })
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

pub(super) fn split_target(target: &str) -> (&str, &str) {
    target.split_once('?').unwrap_or((target, ""))
}

pub(super) fn parse_form(bytes: &[u8]) -> HashMap<String, String> {
    form_urlencoded::parse(bytes)
        .into_owned()
        .collect::<HashMap<_, _>>()
}

pub(super) struct HttpResponse {
    pub(super) status: u16,
    pub(super) content_type: &'static str,
    pub(super) headers: Vec<(String, String)>,
    pub(super) body: Vec<u8>,
}

impl HttpResponse {
    pub(super) fn json(status: u16, value: Value) -> Self {
        Self {
            status,
            content_type: "application/json",
            headers: Vec::new(),
            body: serde_json::to_vec(&value).unwrap_or_else(|_| b"{}".to_vec()),
        }
    }

    pub(super) fn text(status: u16, value: &str) -> Self {
        Self {
            status,
            content_type: "text/plain; charset=utf-8",
            headers: Vec::new(),
            body: value.as_bytes().to_vec(),
        }
    }

    pub(super) fn html(status: u16, value: String) -> Self {
        Self {
            status,
            content_type: "text/html; charset=utf-8",
            headers: Vec::new(),
            body: value.into_bytes(),
        }
    }

    pub(super) fn redirect(location: &str) -> Self {
        Self {
            status: 302,
            content_type: "text/plain; charset=utf-8",
            headers: vec![("Location".into(), location.into())],
            body: b"Redirecting".to_vec(),
        }
    }

    pub(super) fn empty(status: u16) -> Self {
        Self {
            status,
            content_type: "text/plain",
            headers: Vec::new(),
            body: Vec::new(),
        }
    }
}

pub(super) fn write_response(stream: &mut TcpStream, response: HttpResponse) -> Result<()> {
    let reason = match response.status {
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        302 => "Found",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        _ => "Response",
    };
    write!(
        stream,
        "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nConnection: close\r\n",
        response.status,
        reason,
        response.content_type,
        response.body.len()
    )?;
    for (name, value) in response.headers {
        write!(stream, "{name}: {value}\r\n")?;
    }
    stream.write_all(b"\r\n")?;
    stream.write_all(&response.body)?;
    stream.flush()?;
    Ok(())
}
```
