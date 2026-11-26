//! Shell-tool execution, routing, and deterministic output summarization.
//!
//! Shell policy remains part of `ToolRegistry`, while command routing and
//! output heuristics are isolated from generic tool dispatch.

use super::*;

use super::shell_jobs::{
    COMPLETED_SHELL_JOB_RETENTION, FinishedShellJob, MAX_COMPLETED_SHELL_JOBS, ShellJobOptions,
    ShellJobWait,
};
use std::time::Duration;

impl ToolRegistry {
    /// Executes a shell command under sandbox/approval policy.
    pub(super) fn run_shell_tool(
        &mut self,
        object: &Map<String, Value>,
        model: &str,
        cancel: &AtomicBool,
    ) -> Result<String> {
        self.run_shell_tool_live(object, model, cancel, &mut |_| {})
    }

    /// Waits for a foreground job in short slices, reporting the job's real
    /// output tails whenever they change. Returns the same outcome as one long
    /// `wait_finished` would.
    fn wait_with_progress(
        &self,
        job_id: &str,
        command: &str,
        working_directory: &str,
        limit: Duration,
        cancel: &AtomicBool,
        progress: &mut dyn FnMut(String),
    ) -> Result<ShellJobWait> {
        const SLICE: Duration = Duration::from_millis(400);
        let deadline = std::time::Instant::now() + limit;
        let mut reported = (0usize, 0usize);
        loop {
            let remaining = deadline.saturating_duration_since(std::time::Instant::now());
            match self
                .shell_jobs
                .wait_finished(job_id, remaining.min(SLICE), cancel)?
            {
                ShellJobWait::TimedOut if !remaining.is_zero() && remaining > SLICE => {
                    if let Some(snapshot) = self.shell_jobs.progress(job_id) {
                        let bytes = (snapshot.stdout_bytes, snapshot.stderr_bytes);
                        if bytes != reported && bytes != (0, 0) {
                            reported = bytes;
                            progress(
                                json!({
                                    "jobId": job_id,
                                    "status": "running",
                                    "command": command,
                                    "workingDirectory": working_directory,
                                    "elapsedMilliseconds": self.shell_jobs.elapsed(job_id),
                                    "progress": snapshot,
                                })
                                .to_string(),
                            );
                        }
                    }
                }
                outcome => return Ok(outcome),
            }
        }
    }

    pub(super) fn run_shell_tool_live(
        &mut self,
        object: &Map<String, Value>,
        _model: &str,
        cancel: &AtomicBool,
        progress: &mut dyn FnMut(String),
    ) -> Result<String> {
        let background = object
            .get("background")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let direct = match object.get("executable") {
            Some(value) => {
                if object.contains_key("command") {
                    bail!("Provide either command or executable, not both");
                }
                if object.contains_key("shell")
                    || object.contains_key("loadConfig")
                    || object.contains_key("login")
                {
                    bail!("Shell options cannot be used with direct execution");
                }
                let executable = value
                    .as_str()
                    .filter(|s| !s.is_empty() && !s.contains('\0'))
                    .ok_or_else(|| {
                        anyhow::anyhow!("executable must be a non-empty string without NUL")
                    })?;
                let args = match object.get("args") {
                    None => Vec::new(),
                    Some(Value::Array(values)) => values
                        .iter()
                        .map(|v| {
                            v.as_str()
                                .filter(|s| !s.contains('\0'))
                                .map(str::to_owned)
                                .ok_or_else(|| {
                                    anyhow::anyhow!("args must contain strings without NUL")
                                })
                        })
                        .collect::<Result<Vec<_>>>()?,
                    _ => bail!("args must be an array of strings"),
                };
                // Resolves PATH + PATHEXT like Windows command lookup and
                // refuses batch files, whose argument re-parsing cannot be
                // made safe for arbitrary arguments.
                #[cfg(windows)]
                let executable = crate::shell::selection::resolve_windows_executable(executable)?;
                #[cfg(not(windows))]
                let executable = std::path::PathBuf::from(executable);
                Some(crate::shell::selection::LaunchSpec {
                    executable,
                    args,
                    verbatim: false,
                })
            }
            None => {
                if object.contains_key("args") {
                    bail!("args requires executable");
                }
                None
            }
        };
        let command = if let Some(spec) = &direct {
            format!(
                "direct process: {}",
                serde_json::to_string(&(spec.executable.to_string_lossy(), &spec.args))?
            )
        } else {
            string_arg(object, "command")?.trim().to_owned()
        };
        if command.is_empty() || command.contains('\0') {
            bail!("command must be a non-empty string without NUL");
        }
        let shell = object
            .get("shell")
            .map(|v| {
                v.as_str()
                    .ok_or_else(|| anyhow::anyhow!("shell must be a string"))
            })
            .transpose()?
            .unwrap_or("auto");
        if direct.is_none() {
            crate::shell::selection::select(shell)?;
        }
        let load_config = object
            .get("loadConfig")
            .map(|v| {
                v.as_bool()
                    .ok_or_else(|| anyhow::anyhow!("loadConfig must be a boolean"))
            })
            .transpose()?
            .unwrap_or(false);
        let login = object
            .get("login")
            .map(|v| {
                v.as_bool()
                    .ok_or_else(|| anyhow::anyhow!("login must be a boolean"))
            })
            .transpose()?
            .unwrap_or(false);
        let has_permit = self.permitted_shell_commands.remove(&command);
        let restricted = if direct.is_some() {
            Some("direct process execution".to_owned())
        } else {
            restricted_operation(&command)
        };
        let requested_working_directory = object.get("workingDirectory").and_then(Value::as_str);
        let mut effective_cwd = self.shell_working_directory(requested_working_directory)?;
        if !effective_cwd.is_dir() {
            bail!(
                "Invalid shell working directory: {}",
                effective_cwd.display()
            );
        }
        // Commands already start in effective_cwd, so a leading `cd <dir> &&` is
        // noise at best. A cd into the current directory is dropped; a cd into
        // another plain directory becomes the effective directory, so sandbox
        // and approval checks see where the command really runs and the cd
        // persists like it would in a live shell.
        let mut cd_note: Option<String> = None;
        let command = if direct.is_none() {
            match leading_cd_target(&command, &effective_cwd, dirs::home_dir().as_deref()) {
                Some((dir, rest)) => {
                    let rest = rest.to_owned();
                    if effective_cwd.canonicalize().ok().as_ref() == Some(&dir) {
                        cd_note = Some(
                            "Removed a redundant leading cd: commands already start in shellCwd."
                                .to_owned(),
                        );
                    } else {
                        cd_note = Some(format!(
                            "Moved the leading cd to the working directory ({}). Do not prefix cd; set workingDirectory instead, or rely on the directory persisting between calls.",
                            dir.display()
                        ));
                        effective_cwd = dir;
                    }
                    rest
                }
                None => command,
            }
        } else {
            command
        };
        let context_root = self.context.context_root_for_path(&effective_cwd).cloned();
        let shell_root = context_root
            .clone()
            .unwrap_or_else(|| self.context.workspace_root.clone());
        let effective_working_directory = effective_cwd.to_string_lossy().into_owned();
        let policy = SandboxStore::new(&shell_root)?.load()?;
        let hard_confined = self.context.hard_access_root.is_some();
        // A command the user allowed by prefix runs outside the sandbox
        // without asking, but only inside the project and never for a
        // read-only agent.
        let allowed_by_rule = direct.is_none()
            && !hard_confined
            && context_root.is_some()
            && !self.catalog.deny_writes
            && policy.mode != SandboxMode::Unlimited
            && crate::shell::allowed_by_command_rules(&command, &self.allowed_command_rules()?);
        let mut unrestricted = !hard_confined
            && (policy.mode == SandboxMode::Unlimited || has_permit || allowed_by_rule);
        let mut allow_write = false;
        if restricted.is_some() && self.catalog.deny_writes {
            bail!("File Write is disabled for this session; shell is read-only");
        }
        if context_root.is_none() {
            if hard_confined {
                bail!(
                    "MCP shell workingDirectory must stay inside the selected workspace; select a workspace within the configured MCP access root instead"
                );
            }
            if !unrestricted {
                let reason = object.get("purpose").and_then(Value::as_str).unwrap_or(
                    "The command needs to run outside the active session context roots.",
                );
                if !self.context.request_approval(
                    "shell",
                    &command,
                    "outside-context shell access",
                    reason,
                )? {
                    bail!("User denied outside-context shell access");
                }
                unrestricted = true;
            }
        }
        if let Some(operation) = restricted.as_deref()
            && !unrestricted
        {
            let reason = object
                .get("purpose")
                .and_then(Value::as_str)
                .unwrap_or("The command needs write access inside the current project.");
            if !self
                .context
                .request_approval("shell", &command, operation, reason)?
            {
                bail!("User denied shell operation '{operation}'");
            }
            allow_write = true;
        }
        let cache_safe_inspection =
            restricted.is_none() && crate::shell::is_read_only_inspection(&command);
        // Sandboxed commands may write inside the project, as builds and
        // generators need to; outside writes and network stay blocked, and the
        // operations classified above still asked first. Read-only agents keep
        // a read-only workspace.
        let workspace_writable = allow_write || !self.catalog.deny_writes;
        // `mode` no longer changes anything; older callers may still send it.
        let requested_mode = object.get("mode").and_then(Value::as_str).unwrap_or("auto");
        if !matches!(requested_mode, "auto" | "direct" | "actor") {
            bail!("run_shell mode must be auto, direct, or actor");
        }
        // A foreground command that outlives its window keeps running as a job
        // instead of being killed, so the window only bounds how long the model
        // is blocked. An explicit timeoutSeconds is a real deadline.
        let hard_timeout = match object.get("timeoutSeconds") {
            Some(value) => Some(
                value
                    .as_u64()
                    .filter(|v| (1..=86_400).contains(v))
                    .ok_or_else(|| anyhow::anyhow!("timeoutSeconds must be between 1 and 86400"))?,
            ),
            None => None,
        };
        let yield_seconds = match usize_arg(object, "yieldSeconds") {
            Some(0) => bail!("yieldSeconds must be at least 1"),
            other => other.map(|seconds| seconds as u64),
        };
        // Zero means no caller deadline; sandbox wall-time limits still apply.
        let job_timeout = hard_timeout.unwrap_or(0);
        let wait_limit = Duration::from_secs(yield_seconds.unwrap_or(120));
        let job_id = self.shell_jobs.start(ShellJobOptions {
            command: command.clone(),
            pty: match object.get("pty") {
                Some(value) => value
                    .as_bool()
                    .ok_or_else(|| anyhow::anyhow!("pty must be a boolean"))?,
                None => false,
            },
            direct,
            shell: Some(shell.to_owned()),
            load_config,
            login,
            root: shell_root.clone(),
            directory: effective_cwd.clone(),
            timeout_seconds: job_timeout,
            capture_bytes: 64 * 1024,
            track_cwd: !background,
            allow_write: workspace_writable,
            unrestricted,
            force_sandboxed: hard_confined,
            artifacts: self.artifacts_enabled.then(|| self.artifacts.clone()),
        })?;
        if background {
            self.evidence.workspace_write_generation =
                self.evidence.workspace_write_generation.wrapping_add(1);
            self.invalidate_workspace_cache();
            let hint = if self.artifacts_enabled {
                "Use shell_job action=wait to suspend until completion without model polling. Set reportEverySeconds only when periodic monitoring is useful; use check only for an immediate snapshot."
            } else {
                "Use run_shell with job:{action:\"wait\",jobId:<id>} to suspend until completion without model polling. Add reportEverySeconds only when periodic monitoring is useful."
            };
            return Ok(
                json!({"jobId":job_id,"status":"running","state":"running","command":command,"hint":hint})
                    .to_string(),
            );
        }
        let shell_cwd = self
            .shell_cwd
            .as_deref()
            .unwrap_or(&self.context.working_directory)
            .display()
            .to_string();
        match self.wait_with_progress(
            &job_id,
            &command,
            &effective_working_directory,
            wait_limit,
            cancel,
            progress,
        )? {
            ShellJobWait::Finished => {}
            ShellJobWait::Cancelled => {
                // Let the worker observe the stop flag and reap its process group.
                let _ = self.shell_jobs.wait_finished(
                    &job_id,
                    Duration::from_secs(10),
                    &AtomicBool::new(false),
                );
                let _ = self.shell_jobs.take_finished(&job_id);
                if workspace_writable || unrestricted {
                    self.evidence.workspace_write_generation =
                        self.evidence.workspace_write_generation.wrapping_add(1);
                    self.invalidate_workspace_cache();
                }
                bail!(
                    "cancelled; shell jobId: {job_id}. The stop was requested; check the job to confirm cleanup and read retained output."
                );
            }
            ShellJobWait::TimedOut => {
                // The command is still running and already changed what it changed.
                self.evidence.workspace_write_generation =
                    self.evidence.workspace_write_generation.wrapping_add(1);
                self.invalidate_workspace_cache();
                let mut value = json!({
                    "jobId": job_id,
                    "status": "running",
                    "state": "running",
                    "waitOutcome": "yielded",
                    "command": command,
                    "workingDirectory": effective_working_directory,
                    "shellCwd": shell_cwd,
                    "outputHandedOff": true,
                    "elapsedMilliseconds": self.shell_jobs.elapsed(&job_id),
                    "progress": self.shell_jobs.progress(&job_id),
                });
                let hint = self.shell_jobs.transcript_id(&job_id).map_or_else(
                    || if self.artifacts_enabled {
                        "The command exceeded its foreground window and keeps running in the background. Use shell_job action=wait with this jobId to collect the result.".to_owned()
                    } else {
                        "The command exceeded its foreground window and keeps running in the background. Use run_shell job:{action:\"wait\",jobId:<id>} to collect the result.".to_owned()
                    },
                    |artifact| {
                        value["artifactId"] = json!(artifact);
                        "The command exceeded its foreground window and keeps running in the background; output so far is in artifactId (read_artifact pages it). Use shell_job action=wait with this jobId to collect the result.".to_owned()
                    },
                );
                value["hint"] = json!(hint);
                if let Some(note) = cd_note {
                    value["cdNote"] = json!(note);
                }
                return Ok(value.to_string());
            }
        }
        let FinishedShellJob {
            result,
            transcript,
            event_log,
        } = self.shell_jobs.take_finished(&job_id)?;
        // A failed or timed-out command may already have changed files. Do not
        // keep cached workspace evidence merely because no ShellResult arrived.
        let output = result.map_err(|error| {
            if workspace_writable || unrestricted {
                self.evidence.workspace_write_generation =
                    self.evidence.workspace_write_generation.wrapping_add(1);
                self.invalidate_workspace_cache();
            }
            let retrieval = if self.artifacts_enabled {
                format!("Read retained output with shell_job action=output, jobId={job_id}, offset=0.")
            } else {
                format!("Read retained output with run_shell job:{{action:\"output\",jobId:\"{job_id}\",offset:0}}.")
            };
            match &transcript {
                Some((id, log)) => anyhow!(
                    "{error}\nShell jobId: {job_id}. {retrieval}\nShell transcript artifactId: {id}; {}",
                    serde_json::to_string(&log.snapshot()).unwrap_or_default()
                ),
                None => anyhow!("{error}\nShell jobId: {job_id}. {retrieval}"),
            }
        })?;
        let mut output = output;
        output.command = command.clone();
        let previous_cwd = self.shell_cwd.clone();
        let cwd_note = self.track_shell_cwd(&mut output, &effective_cwd);
        if requested_working_directory.is_some() {
            self.shell_cwd = previous_cwd;
        }
        let shell_cwd = self
            .shell_cwd
            .as_deref()
            .unwrap_or(&self.context.working_directory)
            .display()
            .to_string();
        let result = self.shell_result(
            &command,
            output,
            allow_write,
            restricted.is_some(),
            unrestricted || workspace_writable,
            cache_safe_inspection,
        )?;
        let mut value: Value = serde_json::from_str(&result)?;
        // grep-like commands exit 1 for "nothing found", which is not a failure.
        if value["exitCode"] == json!(1)
            && value["stdout"]
                .as_str()
                .is_none_or(|text| text.trim().is_empty())
            && value["stderr"]
                .as_str()
                .is_none_or(|text| text.trim().is_empty())
            && is_search_command(&command)
        {
            value["noMatches"] = json!(true);
        }
        if !unrestricted
            && value["succeeded"] == json!(false)
            && let Some(note) = sandbox_denial_note(&value, &shell_root, workspace_writable)
        {
            value["sandboxNote"] = json!(note);
        }
        let capture = event_log.snapshot();
        value["jobId"] = json!(job_id);
        value["state"] = json!("exited");
        value["waitOutcome"] = json!("finished");
        value["outputAvailable"] = json!(true);
        value["captureComplete"] = json!(!capture.truncated && capture.error.is_none());
        value["captureTruncated"] = json!(capture.truncated);
        if let Some(error) = capture.error {
            value["captureError"] = json!(error);
        }
        value["retentionSeconds"] = json!(COMPLETED_SHELL_JOB_RETENTION.as_secs());
        value["retainedCompletedLimit"] = json!(MAX_COMPLETED_SHELL_JOBS);
        if value["responseTruncated"].as_bool().unwrap_or(false) {
            value["outputHint"] = json!(if self.artifacts_enabled {
                "Read retained output with shell_job action=output, this jobId, and offset=0; follow nextOffset while hasMore."
            } else {
                "Read retained output with run_shell job:{action:\"output\",jobId:<id>,offset:0}; follow nextOffset while hasMore."
            });
        }
        if let Some((id, log)) = transcript {
            value["artifactId"] = json!(id);
            value["artifactComplete"] = json!(log.snapshot().complete);
            value["transcript"] = serde_json::to_value(log.snapshot())?;
        }
        value["workingDirectory"] = json!(effective_working_directory);
        value["shellCwd"] = json!(shell_cwd);
        if let Some(note) = cwd_note {
            value["cwdNote"] = json!(note);
        }
        if let Some(note) = cd_note {
            value["cdNote"] = json!(note);
        }
        Ok(value.to_string())
    }

    /// Records where the command left the shell. Only directories inside the
    /// session's context roots persist; anything else falls back to the
    /// session cwd so a stray `cd /` cannot widen later commands' scope.
    fn track_shell_cwd(
        &mut self,
        output: &mut crate::shell::ShellResult,
        started_in: &Path,
    ) -> Option<String> {
        let captured_bytes = output.stdout.as_ref().map_or(0, String::len);
        let reported = output
            .final_working_directory
            .take()
            .or_else(|| output.stdout.as_mut().and_then(take_cwd_report));
        let trailer_bytes = captured_bytes - output.stdout.as_ref().map_or(0, String::len);
        output.stdout_bytes = output.stdout_bytes.saturating_sub(trailer_bytes);
        let ended_in = PathBuf::from(reported?);
        self.apply_shell_cwd(ended_in, started_in)
    }

    /// Moves the session cwd to where a finished command left the shell, keeping
    /// it only inside an accessible context root.
    pub(super) fn apply_shell_cwd(
        &mut self,
        ended_in: PathBuf,
        started_in: &Path,
    ) -> Option<String> {
        let ended_in = ended_in.canonicalize().unwrap_or(ended_in);
        if ended_in == started_in {
            return None;
        }
        if ended_in.is_dir() && self.shell_may_start_in(&ended_in) {
            let note = ended_in.display().to_string();
            self.shell_cwd = Some(ended_in);
            Some(note)
        } else {
            self.shell_cwd = None;
            Some(format!(
                "{} is outside the session context; next command starts in {}",
                ended_in.display(),
                self.context.working_directory.display()
            ))
        }
    }

    /// Whether a later command could launch in `directory` without approval:
    /// inside a context root, and readable under that root's sandbox policy.
    fn shell_may_start_in(&self, directory: &Path) -> bool {
        let Some(root) = self.context.context_root_for_path(directory) else {
            return false;
        };
        let Ok(policy) = SandboxStore::new(root).and_then(|store| store.load()) else {
            return false;
        };
        if directory == root || policy.mode == SandboxMode::Unlimited {
            return true;
        }
        directory.strip_prefix(root).is_ok_and(|relative| {
            policy
                .workspace_read
                .allows(&relative.to_string_lossy().replace('\\', "/"))
        })
    }

    /// `may_write` is whether the command could change the workspace at all
    /// (unrestricted, or a writable sandbox).
    fn shell_result(
        &mut self,
        command: &str,
        output: crate::shell::ShellResult,
        allow_write: bool,
        restricted: bool,
        may_write: bool,
        cache_safe_inspection: bool,
    ) -> Result<String> {
        let command = command.to_owned();
        if allow_write || (may_write && !cache_safe_inspection) {
            if allow_write || restricted {
                self.evidence.workspace_write_generation =
                    self.evidence.workspace_write_generation.wrapping_add(1);
            }
            self.invalidate_workspace_cache();
        }
        self.shell_output_result(&command, output)
    }

    /// Shows the model the real output: whole when it fits, otherwise a head
    /// and tail window with retained output accessible through the job. Replacing large
    /// output with a keyword-matched summary hid results (a grep reported as
    /// "Command succeeded" plus an unrelated line), so the summary is gone and
    /// diagnostics are added only to failures whose middle was omitted.
    pub(super) fn shell_output_result(
        &mut self,
        command: &str,
        output: crate::shell::ShellResult,
    ) -> Result<String> {
        let stdout = output.stdout.clone().unwrap_or_default();
        let stderr = output.stderr.clone().unwrap_or_default();
        let complete = !output.stdout_truncated && !output.stderr_truncated;
        if complete && stdout.len() + stderr.len() <= SHELL_INLINE_OUTPUT_BYTES {
            let mut value = serde_json::to_value(&output)?;
            value["responseTruncated"] = json!(false);
            return Ok(value.to_string());
        }
        let diagnostics = if output.succeeded {
            Vec::new()
        } else {
            shell_diagnostic_lines(&output, 8)
        };
        let value = json!({
            "command": command,
            "workingDirectory": output.working_directory,
            "exitCode": output.exit_code,
            "succeeded": output.succeeded,
            "durationMilliseconds": output.duration_milliseconds,
            "stdoutBytes": output.stdout_bytes,
            "stderrBytes": output.stderr_bytes,
            "stdoutTruncated": output.stdout_truncated,
            "stderrTruncated": output.stderr_truncated,
            "outputWindowed": true,
            "responseTruncated": true,
            "stdout": output_window(&stdout, SHELL_STDOUT_WINDOW_BYTES),
            "stderr": output_window(&stderr, SHELL_STDERR_WINDOW_BYTES),
            "diagnostics": diagnostics,
        });
        Ok(value.to_string())
    }
}

const SHELL_INLINE_OUTPUT_BYTES: usize = 16 * 1024;
const SHELL_STDOUT_WINDOW_BYTES: usize = 12 * 1024;
const SHELL_STDERR_WINDOW_BYTES: usize = 4 * 1024;

/// Keeps the first quarter and last three quarters of `max_bytes`, cut at
/// line boundaries where possible, and marks what was omitted in between.
pub(super) fn output_window(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_owned();
    }
    let mut head_end = max_bytes / 4;
    while !text.is_char_boundary(head_end) {
        head_end -= 1;
    }
    let head_end = text[..head_end]
        .rfind('\n')
        .filter(|index| *index >= head_end / 2)
        .map_or(head_end, |index| index + 1);
    let mut tail_start = text.len() - (max_bytes - max_bytes / 4);
    while !text.is_char_boundary(tail_start) {
        tail_start += 1;
    }
    let tail_len = text.len() - tail_start;
    let tail_start = text[tail_start..]
        .find('\n')
        .filter(|index| *index < tail_len / 4)
        .map_or(tail_start, |index| tail_start + index + 1);
    let omitted = tail_start.saturating_sub(head_end);
    format!(
        "{}... [{omitted} bytes omitted] ...\n{}",
        &text[..head_end],
        &text[tail_start..]
    )
}

fn shell_diagnostic_lines(output: &crate::shell::ShellResult, limit: usize) -> Vec<String> {
    const NEEDLES: &[&str] = &[
        "error",
        "warning",
        "failed",
        "failure",
        "panic",
        "fatal",
        "exception",
        "assert",
    ];
    let mut diagnostics = Vec::new();
    for text in [output.stderr.as_deref(), output.stdout.as_deref()]
        .into_iter()
        .flatten()
    {
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let lower = trimmed.to_ascii_lowercase();
            if !NEEDLES.iter().any(|needle| lower.contains(needle)) {
                continue;
            }
            let bounded = trimmed.chars().take(320).collect::<String>();
            if !diagnostics.contains(&bounded) {
                diagnostics.push(bounded);
            }
            if diagnostics.len() >= limit {
                return diagnostics;
            }
        }
    }
    if !output.succeeded && diagnostics.is_empty() {
        let fallback = output
            .stderr
            .as_deref()
            .and_then(|text| text.lines().find(|line| !line.trim().is_empty()))
            .or_else(|| {
                output
                    .stdout
                    .as_deref()
                    .and_then(|text| text.lines().find(|line| !line.trim().is_empty()))
            });
        if let Some(line) = fallback {
            diagnostics.push(line.trim().chars().take(320).collect());
        }
    }
    diagnostics
}

const CWD_REPORT_MARKER: &str = "__YEET_SHELL_CWD__=";

/// Splits a leading `cd <dir> &&` / `cd <dir>;` into the literal target and the
/// remaining command. Only plain targets qualify: no globs, escapes, command
/// substitution or variables other than a leading `~`, `$HOME` or `${HOME}`.
fn split_leading_cd(command: &str) -> Option<(&str, &str)> {
    let rest = command.strip_prefix("cd")?;
    if !rest.starts_with(char::is_whitespace) {
        return None;
    }
    let rest = rest.trim_start();
    let rest = match rest.strip_prefix("--") {
        Some(after) if after.starts_with(char::is_whitespace) => after.trim_start(),
        _ => rest,
    };
    let (target, rest, single_quoted) = match rest.chars().next()? {
        quote @ ('\'' | '"') => {
            let inner = &rest[1..];
            let end = inner.find(quote)?;
            (&inner[..end], &inner[end + 1..], quote == '\'')
        }
        _ => {
            let end = rest
                .find(|c: char| c.is_whitespace() || ";&|<>()".contains(c))
                .unwrap_or(rest.len());
            (&rest[..end], &rest[end..], false)
        }
    };
    let literal = home_relative(target)
        .filter(|_| !single_quoted)
        .map_or(target, |(_, tail)| tail);
    if target.is_empty() || literal.contains(['$', '`', '\\', '*', '?', '~', '[', '{', '\n']) {
        return None;
    }
    let rest = rest.trim_start_matches([' ', '\t']);
    let rest = rest
        .strip_prefix("&&")
        .or_else(|| rest.strip_prefix(';'))
        .or_else(|| rest.strip_prefix('\n'))?
        .trim_start();
    if rest.is_empty() {
        return None;
    }
    Some((target, rest))
}

/// `~`, `$HOME` or `${HOME}` followed by nothing or a `/...` tail.
fn home_relative(target: &str) -> Option<((), &str)> {
    let tail = target
        .strip_prefix("${HOME}")
        .or_else(|| target.strip_prefix("$HOME"))
        .or_else(|| target.strip_prefix('~'))?;
    (tail.is_empty() || tail.starts_with('/')).then_some(((), tail))
}

/// The canonical directory a leading `cd` moves into (relative targets resolve
/// from `cwd`) and the command that follows it. None unless it names an existing
/// directory.
fn leading_cd_target<'a>(
    command: &'a str,
    cwd: &Path,
    home: Option<&Path>,
) -> Option<(PathBuf, &'a str)> {
    let (target, rest) = split_leading_cd(command)?;
    let path = match home_relative(target) {
        Some((_, tail)) => home?.join(tail.trim_start_matches('/')),
        None if Path::new(target).is_absolute() => PathBuf::from(target),
        None => cwd.join(target),
    };
    let dir = path.canonicalize().ok()?;
    dir.is_dir().then_some((dir, rest))
}

/// Removes a legacy cwd trailer from captured stdout and returns the directory.
fn take_cwd_report(stdout: &mut String) -> Option<String> {
    let start = stdout.rfind(CWD_REPORT_MARKER)?;
    let path = stdout[start + CWD_REPORT_MARKER.len()..]
        .lines()
        .next()
        .unwrap_or_default()
        .to_owned();
    let cut = stdout[..start].strip_suffix('\n').map_or(start, str::len);
    stdout.truncate(cut);
    (!path.is_empty()).then_some(path)
}

fn is_search_command(command: &str) -> bool {
    let mut words = command.split_whitespace();
    match words.next() {
        Some("grep" | "egrep" | "fgrep" | "rg") => true,
        Some("git") => words.next() == Some("grep"),
        _ => false,
    }
}

/// Names the sandbox rule behind a failed sandboxed command, so the model
/// can ask for the right permission instead of guessing at EPERM.
fn sandbox_denial_note(result: &Value, root: &Path, workspace_writable: bool) -> Option<String> {
    const NETWORK: &[&str] = &[
        "Could not resolve host",
        "nodename nor servname",
        "Name or service not known",
        "Temporary failure in name resolution",
        "Network is unreachable",
        "getaddrinfo",
        "ENOTFOUND",
        "EAI_AGAIN",
    ];
    const FILES: &[&str] = &[
        "Operation not permitted",
        "Permission denied",
        "Read-only file system",
        "EPERM",
        "EACCES",
    ];
    let output = [&result["stderr"], &result["stdout"]]
        .into_iter()
        .filter_map(Value::as_str)
        .collect::<Vec<_>>()
        .join("\n");
    let ask = "If the command needs it, call request_shell_permission with the exact command and a reason, adding prefixRule (such as [\"cargo\", \"build\"]) when similar commands will need it again.";
    if NETWORK.iter().any(|marker| output.contains(marker)) {
        return Some(format!(
            "Ran in Yeet's sandbox, which blocks network access. {ask}"
        ));
    }
    FILES.iter().any(|marker| output.contains(marker)).then(|| {
        let writes = if workspace_writable {
            format!("writes are allowed only inside {}", root.display())
        } else {
            format!("{} is read-only for this session", root.display())
        };
        format!(
            "Ran in Yeet's sandbox: {writes} and in a scratch HOME/TMPDIR, and most files outside the project (including your home directory) are not readable. {ask}"
        )
    })
}

impl ToolRegistry {
    /// Asks the user a question with up to three options and returns the answer.
    pub(super) fn ask_user_tool(
        &mut self,
        object: &Map<String, Value>,
        cancel: &AtomicBool,
    ) -> Result<String> {
        let question = string_arg(object, "question")?.trim().to_owned();
        if question.is_empty() {
            bail!("ask_user requires a question");
        }
        let mut options: Vec<String> = object
            .get("options")
            .and_then(Value::as_array)
            .map(|values| {
                values
                    .iter()
                    .filter_map(Value::as_str)
                    .map(|value| value.trim().to_owned())
                    .filter(|value| !value.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        options.dedup();
        options.truncate(3);
        let allow_custom = object
            .get("allowCustom")
            .and_then(Value::as_bool)
            .unwrap_or(true)
            || options.is_empty();
        let answer = self.context.permission.ask(
            crate::model::UserQuestion {
                id: uuid::Uuid::new_v4().to_string(),
                question: question.clone(),
                options: options.clone(),
                allow_custom,
            },
            cancel,
        );
        Ok(match answer {
            Some(answer) => {
                let custom = !options.contains(&answer);
                json!({"question": question, "answer": answer, "custom": custom})
            }
            None => json!({
                "question": question,
                "answer": null,
                "dismissed": true,
                "note": "The user dismissed the question. Proceed with your best judgment or stop and explain."
            }),
        }
        .to_string())
    }

    /// Command prefixes the user allowed for this project.
    fn allowed_command_rules(&self) -> Result<std::collections::BTreeSet<Vec<String>>> {
        Ok(SandboxStore::new(&self.context.workspace_root)?
            .load()?
            .allowed_commands)
    }

    /// Requests a one-time, exact-command shell permit from the user, and
    /// with `prefixRule` a saved rule for every command starting with it.
    pub(super) fn request_shell_permission_tool(
        &mut self,
        object: &Map<String, Value>,
    ) -> Result<String> {
        let command = string_arg(object, "command")?.trim().to_owned();
        let reason = string_arg(object, "reason")?.trim().to_owned();
        if command.is_empty() || reason.is_empty() {
            bail!("request_shell_permission requires command and reason");
        }
        let rule = match object.get("prefixRule") {
            None | Some(Value::Null) => None,
            Some(value) => Some(
                value
                    .as_array()
                    .and_then(|words| {
                        words
                            .iter()
                            .map(|word| word.as_str().map(str::to_owned))
                            .collect::<Option<Vec<_>>>()
                    })
                    .ok_or_else(|| anyhow::anyhow!("prefixRule must be an array of strings"))?,
            ),
        };
        if let Some(rule) = &rule {
            crate::harness::sandbox::validate_command_rule(rule)?;
            if let Some(problem) = crate::shell::command_rule_problem(rule) {
                bail!("prefixRule is too broad: {problem}");
            }
            if !crate::shell::allowed_by_command_rules(&command, &[rule.clone()].into()) {
                bail!(
                    "prefixRule must cover the command: every command in it must start with the prefix, with no file redirection"
                );
            }
        }
        let restricted = restricted_operation(&command);
        let mut operation = restricted
            .clone()
            .unwrap_or_else(|| "unrestricted shell access".into());
        if let Some(rule) = &rule {
            operation = format!(
                "{operation}; always allow `{} …` outside the sandbox in this project",
                rule.join(" ")
            );
        }
        if restricted.is_some() && self.catalog.deny_writes {
            bail!(
                "File Write is disabled for this session; mutating shell commands cannot be permitted"
            );
        }
        let store = SandboxStore::new(&self.context.workspace_root)?;
        let mut policy = store.load()?;
        // Unlimited and auto-approve modes answer without showing the user
        // anything, so they never save a rule the user did not see.
        let prompted = policy.mode != SandboxMode::Unlimited && !policy.auto_approve;
        let granted = self
            .context
            .request_approval("shell", &command, &operation, &reason)?;
        let mut rule_saved = false;
        if granted {
            self.permitted_shell_commands.insert(command.clone());
            if let Some(rule) = rule.clone()
                && prompted
            {
                policy.allowed_commands.insert(rule);
                store.save(&policy)?;
                rule_saved = true;
            }
        }
        let mut result = json!({"granted": granted, "permissionRequired": true, "command": command, "operation": operation, "oneTime": !rule_saved});
        if let Some(rule) = rule {
            result["prefixRule"] = json!(rule);
            result["ruleSaved"] = json!(rule_saved);
        }
        Ok(result.to_string())
    }
}

#[cfg(all(test, unix))]
mod process_execution_tests {
    use super::*;

    #[test]
    fn tool_direct_execution_uses_arguments_and_existing_session_cwd() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        std::fs::create_dir(root.join("sub")).unwrap();
        let store = SandboxStore::new(&root).unwrap();
        let mut policy = store.load().unwrap();
        policy.mode = SandboxMode::Unlimited;
        store.save(&policy).unwrap();
        let mut registry = ToolRegistry::new_with_bridge_handle(
            BridgeHandle::lazy_for_workspace(root.clone()),
            root.clone(),
            WorkerRegistry::new(Vec::new()).unwrap(),
            PermissionBroker::default(),
        )
        .unwrap();
        let cancel = AtomicBool::new(false);
        let cd = json!({"command":"cd sub", "shell":"sh", "mode":"direct"});
        registry
            .run_shell_tool(cd.as_object().unwrap(), "", &cancel)
            .unwrap();
        let direct = json!({"executable":"/bin/pwd", "args":[], "mode":"direct"});
        let result: Value = serde_json::from_str(
            &registry
                .run_shell_tool(direct.as_object().unwrap(), "", &cancel)
                .unwrap(),
        )
        .unwrap();
        assert_eq!(
            result["stdout"].as_str().unwrap().trim(),
            root.join("sub").to_str().unwrap()
        );
        let invalid = json!({"command":"echo x", "executable":"/bin/echo"});
        assert!(
            registry
                .run_shell_tool(invalid.as_object().unwrap(), "", &cancel)
                .is_err()
        );
    }
}

#[cfg(all(test, target_os = "macos"))]
mod sandbox_write_tests {
    use super::*;

    #[test]
    fn an_approved_prefix_rule_runs_matching_commands_outside_the_sandbox() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        let store = SandboxStore::new(&root).unwrap();
        let mut policy = store.load().unwrap();
        policy.mode = SandboxMode::Sandboxed;
        policy.auto_approve = false;
        policy.workspace_read = crate::harness::sandbox::WorkspaceRead::All;
        store.save(&policy).unwrap();
        let broker = PermissionBroker::default();
        let mut registry = ToolRegistry::new_with_bridge_handle(
            BridgeHandle::lazy_for_workspace(root.clone()),
            root.clone(),
            WorkerRegistry::new(Vec::new()).unwrap(),
            broker.clone(),
        )
        .unwrap();
        let cancel = AtomicBool::new(false);
        // Only sandboxed commands see YEET_SANDBOX.
        let sandbox_flag = |registry: &mut ToolRegistry| {
            let call = json!({"command": "printenv YEET_SANDBOX"});
            let result: Value = serde_json::from_str(
                &registry
                    .run_shell_tool(call.as_object().unwrap(), "", &cancel)
                    .unwrap(),
            )
            .unwrap();
            result["stdout"]
                .as_str()
                .unwrap_or_default()
                .trim()
                .to_owned()
        };
        assert_eq!(sandbox_flag(&mut registry), "1");

        let approver = std::thread::spawn(move || {
            loop {
                if let Some(request) = broker.pending_shell() {
                    assert!(request.operation.contains("always allow `printenv …`"));
                    broker.resolve_request(&request.id, true);
                    break;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
        });
        let request = json!({
            "command": "printenv YEET_SANDBOX",
            "reason": "test",
            "prefixRule": ["printenv"],
        });
        let granted: Value = serde_json::from_str(
            &registry
                .request_shell_permission_tool(request.as_object().unwrap())
                .unwrap(),
        )
        .unwrap();
        approver.join().unwrap();
        assert_eq!(granted["ruleSaved"], true);
        assert!(
            store
                .load()
                .unwrap()
                .allowed_commands
                .contains(&vec!["printenv".to_owned()])
        );
        // The second run has no one-time permit left, so the rule is what
        // keeps it outside the sandbox.
        assert_eq!(sandbox_flag(&mut registry), "");
        assert_eq!(sandbox_flag(&mut registry), "");
    }

    #[test]
    fn sandboxed_commands_write_the_project_unless_the_agent_is_read_only() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().canonicalize().unwrap();
        let store = SandboxStore::new(&root).unwrap();
        let mut policy = store.load().unwrap();
        policy.mode = SandboxMode::Sandboxed;
        policy.workspace_read = crate::harness::sandbox::WorkspaceRead::All;
        store.save(&policy).unwrap();
        let mut registry = ToolRegistry::new_with_bridge_handle(
            BridgeHandle::lazy_for_workspace(root.clone()),
            root.clone(),
            WorkerRegistry::new(Vec::new()).unwrap(),
            PermissionBroker::default(),
        )
        .unwrap();
        let cancel = AtomicBool::new(false);
        let write = |name: &str| json!({"command": format!("echo built > {name}")});
        registry
            .run_shell_tool(write("built.txt").as_object().unwrap(), "", &cancel)
            .unwrap();
        assert!(root.join("built.txt").exists());
        // The sandbox policy and git metadata stay out of reach, or a command
        // could switch the sandbox off or plant a hook that runs unsandboxed.
        let policy_file = root.join(".yeet/sandbox.json");
        let saved_policy = std::fs::read(&policy_file).unwrap();
        std::fs::create_dir(root.join(".git")).unwrap();
        for target in [".yeet/sandbox.json", ".git/config"] {
            registry
                .run_shell_tool(write(target).as_object().unwrap(), "", &cancel)
                .unwrap();
        }
        assert_eq!(std::fs::read(&policy_file).unwrap(), saved_policy);
        assert!(!root.join(".git/config").exists());

        registry.restrict_execution(true, false);
        let result: Value = serde_json::from_str(
            &registry
                .run_shell_tool(write("denied.txt").as_object().unwrap(), "", &cancel)
                .unwrap(),
        )
        .unwrap();
        assert!(!root.join("denied.txt").exists());
        assert!(
            result["sandboxNote"]
                .as_str()
                .unwrap()
                .contains("read-only")
        );
    }
}

#[cfg(all(test, unix))]
mod redundant_cd_tests {
    use super::leading_cd_target;
    use std::path::Path;

    fn strip_redundant_cd<'a>(command: &'a str, cwd: &Path) -> Option<&'a str> {
        let (dir, rest) = leading_cd_target(command, cwd, None)?;
        (dir == cwd.canonicalize().ok()?).then_some(rest)
    }

    #[test]
    fn strips_only_cd_into_current_directory() {
        let dir = tempfile::tempdir().unwrap();
        let cwd = dir.path().canonicalize().unwrap();
        std::fs::create_dir(cwd.join("sub")).unwrap();
        let abs = cwd.display();
        assert_eq!(
            strip_redundant_cd(&format!("cd {abs} && ls"), &cwd),
            Some("ls")
        );
        assert_eq!(
            strip_redundant_cd(&format!("cd '{abs}'; ls -a"), &cwd),
            Some("ls -a")
        );
        assert_eq!(strip_redundant_cd("cd . && pwd", &cwd), Some("pwd"));
        assert_eq!(strip_redundant_cd("cd sub && ls", &cwd), None);
        assert_eq!(strip_redundant_cd(&format!("cd {abs}"), &cwd), None);
        assert_eq!(strip_redundant_cd("cd $HOME && ls", &cwd), None);
        assert_eq!(strip_redundant_cd("cdx . && ls", &cwd), None);
    }

    #[test]
    fn resolves_leading_cd_into_other_directories() {
        let dir = tempfile::tempdir().unwrap();
        let cwd = dir.path().canonicalize().unwrap();
        let sub = cwd.join("sub");
        std::fs::create_dir(&sub).unwrap();
        let sub = sub.canonicalize().unwrap();
        assert_eq!(
            leading_cd_target("cd sub && ls", &cwd, None),
            Some((sub.clone(), "ls"))
        );
        assert_eq!(
            leading_cd_target("cd $HOME/sub && ls", &cwd, Some(&cwd)),
            Some((sub.clone(), "ls"))
        );
        assert_eq!(
            leading_cd_target("cd ~ && ls", &cwd, Some(&cwd)),
            Some((cwd.clone(), "ls"))
        );
        assert_eq!(leading_cd_target("cd missing && ls", &cwd, None), None);
        assert_eq!(
            leading_cd_target("cd $OTHER/sub && ls", &cwd, Some(&cwd)),
            None
        );
        assert_eq!(
            leading_cd_target("cd '$HOME/sub' && ls", &cwd, Some(&cwd)),
            None
        );
        assert_eq!(leading_cd_target("cd ~root && ls", &cwd, Some(&cwd)), None);
    }
}
