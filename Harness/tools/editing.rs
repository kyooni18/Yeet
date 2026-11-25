//! Structured editing and shared workspace-read cache maintenance.
//!
//! Edits require read snapshots independently of permission mode and invalidate only the
//! cache entries that may have become stale. Large results are externalized
//! through the registry's artifact store.

use super::*;
use crate::edit::{EditFailure, ReadResult};

impl ToolRegistry {
    /// Drops Rust-side evidence when the edit daemon has been replaced.
    /// Snapshot handles are daemon-local and must never survive a restart.
    pub(super) fn sync_edit_state(&mut self) {
        let Some(edit) = self.edit.as_ref() else {
            return;
        };
        let generation = edit.generation();
        if generation == self.edit_generation {
            return;
        }
        self.edit_generation = generation;
        self.invalidate_workspace_cache();
    }

    /// Applies validated structured file changes and records mutation diagnostics.
    pub(super) fn apply_file_edits(
        &mut self,
        arguments: &Value,
        cancel: &AtomicBool,
    ) -> Result<String> {
        self.apply_file_edits_inner(arguments, cancel)
            .map_err(|error| {
                let mut failure = match error.downcast::<EditFailure>() {
                    Ok(failure) => failure,
                    Err(error) => EditFailure::new("edit_rejected", "unchanged", error.to_string()),
                };
                if failure.mutation_outcome == "unchanged"
                    && is_read_evidence_rejection(&failure.message)
                {
                    let lines = self.read_range_edit_targets(arguments);
                    if !lines.is_empty() {
                        failure.message.push_str(
                            "\nCurrent contents of the targeted lines follow; they now count as read, so retry with line numbers checked against them (no read_file needed).\n",
                        );
                        failure.message.push_str(&lines);
                    }
                }
                failure.into()
            })
    }

    /// Reads the current lines that a rejected request's line-range edits
    /// target (with a little context), through read_file so the result
    /// counts as read evidence for the retry. Best effort and bounded.
    fn read_range_edit_targets(&mut self, arguments: &Value) -> String {
        const CONTEXT: usize = 2;
        const MAX_LINES: usize = 160;
        let mut request = arguments.clone();
        normalize_request_shape(&mut request);
        normalize_legacy_edit_shapes(&mut request);
        let mut targets: Vec<(String, Vec<(usize, usize)>)> = Vec::new();
        for change in request
            .get("changes")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            let Some(path) = change.get("path").and_then(Value::as_str) else {
                continue;
            };
            let ranges = change
                .get("edits")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(concrete_edit_range)
                .map(|(start, end)| (start.saturating_sub(CONTEXT).max(1), end + CONTEXT))
                .collect::<Vec<_>>();
            if !ranges.is_empty() {
                targets.push((path.to_owned(), merged_ranges(ranges)));
            }
        }
        let mut budget = MAX_LINES;
        let mut rendered = String::new();
        for (path, ranges) in targets {
            for (start, end) in ranges {
                if budget == 0 {
                    return rendered;
                }
                let end = end.min(start + budget - 1);
                let arguments = json!({"path": path, "startLine": start, "endLine": end});
                let Ok(output) = self.read_file(arguments.as_object().expect("object")) else {
                    continue;
                };
                let Ok(value) = serde_json::from_str::<Value>(&output) else {
                    continue;
                };
                let (Some(lines), Some(first), Some(last)) = (
                    value.get("lines").and_then(Value::as_str),
                    value.get("startLine").and_then(Value::as_u64),
                    value.get("endLine").and_then(Value::as_u64),
                ) else {
                    continue;
                };
                budget = budget.saturating_sub((last + 1).saturating_sub(first) as usize);
                rendered.push_str(&format!("{path} (lines {first}-{last}):\n{lines}\n"));
            }
        }
        rendered
    }

    fn apply_file_edits_inner(&mut self, arguments: &Value, cancel: &AtomicBool) -> Result<String> {
        self.sync_edit_state();
        let mut request = arguments.clone();
        normalize_request_shape(&mut request);
        if let Some(patch) = request.get("patch").and_then(Value::as_str) {
            if request.get("changes").is_some() {
                bail!("apply_file_edits takes either patch or changes, not both");
            }
            let changes = super::text_edit::parse_patch(patch)?;
            let object = request
                .as_object_mut()
                .ok_or_else(|| anyhow!("apply_file_edits arguments must be an object"))?;
            object.remove("patch");
            object.insert("changes".into(), json!(changes));
        }
        normalize_legacy_edit_shapes(&mut request);
        let unlimited = SandboxStore::new(&self.context.workspace_root)?
            .load()?
            .mode
            == SandboxMode::Unlimited;
        let mut match_modes = Vec::new();
        if let Some(Value::String(encoded)) = request.get("changes") {
            // normalize_request_shape decodes valid JSON strings; this one is
            // malformed, almost always from escaping code twice.
            let detail = serde_json::from_str::<Value>(encoded)
                .err()
                .map(|error| format!(" ({error})"))
                .unwrap_or_default();
            bail!(
                "`changes` arrived as a string that is not valid JSON{detail}. Send `changes` as an array of objects, not a JSON-encoded string. For large code edits prefer `patch`, which needs no JSON escaping inside the code."
            );
        }
        let paths = {
            let changes = request
                .get_mut("changes")
                .and_then(Value::as_array_mut)
                .ok_or_else(|| {
                    anyhow!(
                        "apply_file_edits requires `patch` or `changes`: [{{path:\"FILE\",edits:[...]}}]"
                    )
                })?;
            if changes.is_empty() {
                bail!("apply_file_edits requires at least one change");
            }
            let mut paths = Vec::new();
            for change in changes.iter_mut() {
                let object = change
                    .as_object_mut()
                    .ok_or_else(|| anyhow!("changes must be objects"))?;
                let requested_path = object
                    .get("path")
                    .and_then(Value::as_str)
                    .ok_or_else(|| {
                        anyhow!(
                            "Each change needs its own path: changes:[{{path:\"FILE\",edits:[...]}}]"
                        )
                    })?
                    .to_owned();
                let path = self
                    .context
                    .resolve_session_path(&requested_path)?
                    .to_string_lossy()
                    .into_owned();
                let cache_path =
                    super::paths::stable_workspace_path_key(&self.context.workspace_root, &path)?;
                object.insert("path".into(), json!(path.clone()));
                self.context.ensure_not_protected_write_path(&path)?;
                self.context.ensure_file_scope(&path, true)?;
                let requested_destination = object
                    .get("fileOp")
                    .and_then(Value::as_object)
                    .and_then(|op| op.get("destination"))
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                if let Some(requested_destination) = requested_destination {
                    let destination = self
                        .context
                        .resolve_session_path(&requested_destination)?
                        .to_string_lossy()
                        .into_owned();
                    self.context.ensure_not_protected_write_path(&destination)?;
                    self.context.ensure_file_scope(&destination, true)?;
                    if let Some(operation) = object.get_mut("fileOp").and_then(Value::as_object_mut)
                    {
                        operation.insert("destination".into(), json!(destination));
                    }
                }
                paths.push(path.clone());
                let is_create = object
                    .get("fileOp")
                    .and_then(Value::as_object)
                    .and_then(|op| op.get("kind"))
                    .and_then(Value::as_str)
                    == Some("create");
                let has_edits = object
                    .get("edits")
                    .and_then(Value::as_array)
                    .is_some_and(|edits| !edits.is_empty());
                let has_file_operation = object.get("fileOp").and_then(Value::as_object).is_some();
                if !has_edits && !has_file_operation {
                    bail!(
                        "File change for {path} has no operation. For an existing file use edits:[{{kind:\"replaceText\",oldText:\"...\",newText:\"...\"}}] (or a line-range edit); for a new file use fileOp:{{kind:\"create\",text:\"...\"}}."
                    );
                }
                // Text, patch, and symbol edits carry their own anchor: they
                // resolve against current contents or fail. They therefore
                // bind a fresh snapshot instead of requiring read_file line
                // coverage, which shell reads and own writes cannot provide.
                let anchor_binding = if !is_create
                    && object.get("snapshot").is_none()
                    && change_is_self_anchored(object)
                {
                    Some(self.bind_anchor_snapshot(&cache_path, &path, unlimited)?)
                } else {
                    None
                };
                if let Some(binding) = &anchor_binding {
                    object.insert("snapshot".into(), json!(binding.daemon_snapshot));
                }
                if !is_create
                    && anchor_binding.is_none()
                    && let Some(provided) = object.get("snapshot").and_then(Value::as_str)
                    && self.cached_snapshot(&cache_path).as_deref() != Some(provided)
                {
                    bail!(
                        "Snapshot {provided} is not the retained read revision for {path}; call read_file again before editing."
                    );
                }
                if !is_create
                    && object.get("snapshot").is_none()
                    && let Some(snapshot) = self.cached_snapshot(&cache_path)
                {
                    object.insert("snapshot".into(), json!(snapshot));
                }
                if !is_create
                    && anchor_binding.is_none()
                    && let Some(snapshot) = object
                        .get("snapshot")
                        .and_then(Value::as_str)
                        .map(str::to_owned)
                    && super::io::is_local_snapshot(&snapshot)
                {
                    let daemon_snapshot =
                        self.rehydrate_local_snapshot(&cache_path, &path, &snapshot, unlimited)?;
                    object.insert("snapshot".into(), json!(daemon_snapshot));
                }
                if !is_create && object.get("snapshot").and_then(Value::as_str).is_none() {
                    bail!(
                        "Editing existing file {path} requires fresh read coverage. Call read_file first, then retry apply_file_edits; the runtime attaches the cached snapshot automatically."
                    );
                }
                let (has_text_edits, has_semantic_edits) = object
                    .get("edits")
                    .and_then(Value::as_array)
                    .map_or((false, false), |edits| {
                        (
                            super::text_edit::has_text_edits(edits),
                            super::syntax_edit::has_semantic_edits(edits),
                        )
                    });
                if has_text_edits || has_semantic_edits {
                    let snapshot_text = if let Some(snapshot) = object
                        .get("snapshot")
                        .and_then(Value::as_str)
                        .map(str::to_owned)
                    {
                        self.edit_mut()?.snapshot_text(&snapshot).with_context(|| {
                            format!("load edit snapshot for semantic targeting in {path}")
                        })?
                    } else {
                        std::fs::read_to_string(&path)
                            .with_context(|| format!("read {path} for semantic targeting"))?
                    };
                    let edits = object
                        .get_mut("edits")
                        .and_then(Value::as_array_mut)
                        .expect("semantic edit array exists");
                    match_modes.push(super::text_edit::concretize_text_edits(
                        &path,
                        &snapshot_text,
                        edits,
                    )?);
                    super::syntax_edit::concretize_semantic_edits(
                        Path::new(&path),
                        &snapshot_text,
                        edits,
                    )?;
                } else {
                    match_modes.push(Vec::new());
                }
                if let Some(binding) = anchor_binding {
                    // Keep the model's real read evidence plus the lines its
                    // anchors proved; never promote the binding to a full read.
                    let mut ranges = binding.prior_ranges;
                    if let Some(edits) = object.get("edits").and_then(Value::as_array) {
                        ranges.extend(edits.iter().filter_map(concrete_edit_range));
                    }
                    let ranges = merged_ranges(ranges);
                    self.edit_mut()?.limit_snapshot_coverage(
                        &binding.daemon_snapshot,
                        binding.revision.trim_start_matches("r_"),
                        &ranges,
                    )?;
                    if let Some(modes) = match_modes.last_mut() {
                        modes.push(json!({"binding": "anchor"}));
                    }
                }
            }
            paths
        };
        // Approval and semantic preparation must not hold the cross-session
        // lock. The backend revalidates file identities and digests on commit.
        let edit_guard = edit_lock::WorkspaceEditLock::acquire(
            &crate::platform::default_config_directory(),
            &self.context.workspace_root,
            cancel,
        )?;
        let mut result: ApplyResult = match self.edit_mut()?.apply(&request, unlimited) {
            Ok(result) => result,
            Err(error) => {
                // A transport failure can happen after the daemon has
                // committed the transaction but before the response reaches
                // Rust. Drop all evidence in that ambiguous case; the next
                // read will restart the daemon if needed and obtain a fresh
                // snapshot instead of editing from stale cache state.
                if self.edit.as_ref().is_some_and(|edit| edit.is_broken())
                    || error
                        .downcast_ref::<EditFailure>()
                        .is_some_and(|failure| failure.mutation_outcome != "unchanged")
                {
                    self.invalidate_workspace_cache();
                }
                return Err(error);
            }
        };
        drop(edit_guard);
        for (file, modes) in result.files.iter_mut().zip(match_modes) {
            file.match_modes = modes;
            // Public handles remain content revisions, not daemon-local IDs.
            file.snapshot = file
                .revision
                .as_ref()
                .map(|revision| format!("r_{revision}"));
        }
        self.sync_edit_state();
        let error_count = result
            .diagnostics
            .iter()
            .filter(|diagnostic| diagnostic.severity.eq_ignore_ascii_case("error"))
            .count()
            + usize::from(result.diagnostics_error.is_some());
        let mut changed_paths = paths.into_iter().collect::<HashSet<_>>();
        for file in &result.files {
            changed_paths.insert(file.path.clone());
            if let Some(destination) = &file.destination {
                changed_paths.insert(destination.clone());
            }
        }
        let changed_path_set = changed_paths;
        let mut changed_paths = changed_path_set.iter().cloned().collect::<Vec<_>>();
        changed_paths.sort();
        self.invalidate_workspace_cache_for_paths(&changed_path_set);
        self.record_post_edit_snapshots(&result);
        self.evidence.latest_mutation = Some(MutationValidation {
            error_count,
            changed_paths,
        });
        self.evidence.workspace_write_generation =
            self.evidence.workspace_write_generation.wrapping_add(1);
        serde_json::to_value(result)
            .map_err(anyhow::Error::from)
            .and_then(|value| self.externalize_if_large(value, 16 * 1024, None))
            .map_err(|error| {
                EditFailure::new(
                    "edit_result_failed",
                    "applied",
                    format!("Edit was applied but its response could not be rendered: {error}"),
                )
                .into()
            })
    }

    /// Converts one cached source range into the standard read-file payload.
    pub(super) fn read_payload(&self, entry: &ReadCacheEntry, replay: bool) -> Result<Value> {
        let entries = self
            .evidence
            .read_cache
            .get(&entry.path)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let complete = coverage_complete(entry.total, entries);
        let next = (entry.end < entry.total).then_some(entry.end + 1);
        let first_unread = next_uncovered(entry.total, entries);
        Ok(json!({
            "path":entry.path,"snapshot":entry.snapshot,"startLine":entry.start,"endLine":entry.end,"totalLines":entry.total,
            "lines":entry.anchored,"fileFullyRead":complete,"nextStartLine":next,"firstUnreadLine":first_unread,"refreshReplay":replay
        }))
    }

    /// Stores oversized tool output as an artifact and returns compact metadata.
    pub(super) fn externalize_if_large(
        &mut self,
        value: Value,
        threshold: usize,
        read: Option<&ReadResult>,
    ) -> Result<String> {
        let encoded = serde_json::to_string(&value)?;
        if encoded.len() <= threshold || !self.artifacts_enabled {
            return Ok(encoded);
        }
        let content = read
            .map(|read| read.anchored.as_str())
            .unwrap_or(encoded.as_str());
        let artifact = self.artifacts.store(content)?;
        let preview = artifact_output::bounded_utf8_bytes(content, 4 * 1024);
        let preview_bytes = preview.len();
        let mut metadata = Map::new();
        metadata.insert("artifactId".into(), json!(artifact));
        metadata.insert("externalized".into(), json!(true));
        metadata.insert("bytes".into(), json!(content.len()));
        metadata.insert("preview".into(), json!(preview));
        metadata.insert("previewBytes".into(), json!(preview_bytes));
        metadata.insert("hint".into(), json!("Large output was externalized. Reuse this bounded preview; use a narrow read_artifact range for specific missing evidence, and search_artifact only when the needed text cannot be located by range."));
        if let Some(outcome) = value.get("mutationOutcome").and_then(Value::as_str)
            && let Some(files) = value.get("files").and_then(Value::as_array)
        {
            // A short edit response must still say whether the write happened.
            // Its complete result remains in the artifact, including revisions,
            // coverage, diffs, and diagnostics omitted from this summary.
            metadata.insert("mutationOutcome".into(), json!(outcome));
            if let Some(status) = value.get("diagnosticsStatus").and_then(Value::as_str) {
                metadata.insert("diagnosticsStatus".into(), json!(status));
            }
            if let Some(error) = value.get("diagnosticsError").and_then(Value::as_str) {
                metadata.insert(
                    "diagnosticsError".into(),
                    json!(artifact_output::bounded_utf8_bytes(error, 1024)),
                );
                metadata.insert(
                    "diagnosticsErrorTruncated".into(),
                    json!(error.len() > 1024),
                );
            }
            let summaries = files
                .iter()
                .take(6)
                .map(|file| {
                    let mut summary = Map::new();
                    for key in ["path", "destination"] {
                        if let Some(path) = file.get(key).and_then(Value::as_str) {
                            summary.insert(
                                key.into(),
                                json!(artifact_output::bounded_utf8_bytes(path, 384)),
                            );
                            if path.len() > 384 {
                                summary.insert(format!("{key}Truncated"), json!(true));
                            }
                        }
                    }
                    if let Some(operation) = file.get("operation").and_then(Value::as_str) {
                        summary.insert("operation".into(), json!(operation));
                    }
                    Value::Object(summary)
                })
                .collect::<Vec<_>>();
            metadata.insert("fileCount".into(), json!(files.len()));
            metadata.insert("files".into(), json!(summaries));
            metadata.insert("filesSummaryOnly".into(), json!(true));
            metadata.insert("filesTruncated".into(), json!(files.len() > 6));
        }
        if let Some(read) = read {
            metadata.insert("path".into(), json!(read.path));
            metadata.insert("snapshot".into(), json!(read.snapshot));
            metadata.insert("startLine".into(), json!(read.start_line));
            metadata.insert("endLine".into(), json!(read.end_line));
            metadata.insert("totalLines".into(), json!(read.total_lines));
        }
        Ok(Value::Object(metadata).to_string())
    }

    pub(super) fn record_edit_read_coverage(&mut self, path: &str, snapshot: &str) {
        let empty_file = self
            .evidence
            .read_cache
            .get(path)
            .into_iter()
            .flatten()
            .any(|entry| entry.snapshot == snapshot && entry.total == 0);
        let ranges = self
            .evidence
            .read_cache
            .get(path)
            .into_iter()
            .flatten()
            .filter(|entry| entry.snapshot == snapshot && entry.end >= entry.start)
            .map(|entry| (entry.start, entry.end))
            .collect::<Vec<_>>();
        if ranges.is_empty() && !empty_file {
            return;
        }
        let evidence = self
            .evidence
            .edit_read_coverage
            .entry(path.to_owned())
            .or_insert_with(|| EditReadCoverage {
                snapshot: snapshot.to_owned(),
                ranges: Vec::new(),
            });
        if evidence.snapshot != snapshot {
            evidence.snapshot = snapshot.to_owned();
            evidence.ranges.clear();
        }
        evidence.ranges.extend(ranges);
        evidence.ranges = merged_ranges(std::mem::take(&mut evidence.ranges));
        self.evidence
            .edit_snapshots
            .insert(path.to_owned(), snapshot.to_owned());
    }

    fn rehydrate_local_snapshot(
        &mut self,
        cache_path: &str,
        path: &str,
        snapshot: &str,
        unsafe_access: bool,
    ) -> Result<String> {
        let cached_snapshot = self.cached_snapshot(cache_path).ok_or_else(|| {
            anyhow!("Snapshot {snapshot} is no longer backed by read_file coverage for {path}; read the file again before editing")
        })?;
        if cached_snapshot != snapshot {
            bail!(
                "Snapshot {snapshot} is stale for {path}; the newest read snapshot is {cached_snapshot}. Read the file again before editing."
            );
        }
        let current = super::io::local_snapshot_handle_for_path(Path::new(path))?;
        if current != snapshot {
            bail!(
                "File {path} changed after it was read. Call read_file again before applying edits."
            );
        }
        let evidence = self.evidence.edit_read_coverage
            .get(cache_path)
            .cloned()
            .ok_or_else(|| {
                anyhow!("Snapshot {snapshot} has no retained read coverage for {path}; read the file again before editing.")
            })?;
        if evidence.snapshot != snapshot {
            bail!("Snapshot {snapshot} is stale for {path}; read the file again before editing.");
        }

        let mut daemon_snapshot = None::<String>;
        for &(start, end) in &evidence.ranges {
            let read = self
                .edit_mut()?
                .read(path, Some(start), Some(end), unsafe_access)?;
            match daemon_snapshot.as_deref() {
                Some(existing) if existing != read.snapshot => {
                    bail!("Edit snapshot changed while rehydrating {path}; read the file again")
                }
                Some(_) => {}
                None => daemon_snapshot = Some(read.snapshot),
            }
        }
        if daemon_snapshot.is_none() {
            let (_, lines) = super::io::local_snapshot_for_path(Path::new(path))?;
            if lines != 0 {
                bail!(
                    "Snapshot {snapshot} has no retained read coverage for {path}; read the file again before editing."
                );
            }
            daemon_snapshot = Some(
                self.edit_mut()?
                    .read(path, None, None, unsafe_access)?
                    .snapshot,
            );
        }
        let daemon_snapshot = daemon_snapshot.expect("covered ranges or an empty file");
        // The daemon may remember a wider earlier read of the same digest.
        // Restrict that evidence to what survived the model-output boundary.
        self.edit_mut()?.limit_snapshot_coverage(
            &daemon_snapshot,
            snapshot.trim_start_matches("r_"),
            &evidence.ranges,
        )?;
        // edit_snapshots keeps the local content hash: daemon handles do not
        // survive a daemon restart and cannot be re-checked against the file.
        Ok(daemon_snapshot)
    }

    /// Binds a daemon snapshot of the file's current contents for an edit
    /// whose anchors verify themselves. Prior read ranges survive only when
    /// they describe these exact contents.
    fn bind_anchor_snapshot(
        &mut self,
        cache_path: &str,
        path: &str,
        unsafe_access: bool,
    ) -> Result<AnchorBinding> {
        let (revision, lines) = match super::io::local_snapshot_for_path(Path::new(path)) {
            Ok(found) => found,
            Err(_) if !Path::new(path).exists() => bail!(
                "{path} does not exist. Relative paths resolve from the session directory {}; pass the absolute path if the file belongs to another project. To make a new file use fileOp:{{kind:\"create\",text:\"...\"}}.",
                self.context.working_directory.display()
            ),
            Err(error) => return Err(error),
        };
        let read = if lines == 0 {
            self.edit_mut()?.read(path, None, None, unsafe_access)?
        } else {
            self.edit_mut()?
                .read(path, Some(1), Some(lines), unsafe_access)?
        };
        let prior_ranges = self
            .evidence
            .edit_read_coverage
            .get(cache_path)
            .filter(|coverage| coverage.snapshot == revision)
            .map(|coverage| coverage.ranges.clone())
            .unwrap_or_default();
        Ok(AnchorBinding {
            daemon_snapshot: read.snapshot,
            revision,
            prior_ranges,
        })
    }

    /// Preserve the backend's transformed prior coverage and supplied text,
    /// never promote a small successful edit into a full-file read.
    fn record_post_edit_snapshots(&mut self, result: &ApplyResult) {
        for file in &result.files {
            if file.operation == "delete" {
                continue;
            }
            let target = file.destination.as_deref().unwrap_or(&file.path);
            let Some(revision) = &file.revision else {
                continue;
            };
            let snapshot = format!("r_{revision}");
            let Ok(path) = self.context.resolve_session_path(target) else {
                continue;
            };
            if super::io::local_snapshot_handle_for_path(&path)
                .ok()
                .as_deref()
                != Some(snapshot.as_str())
            {
                // A later external write must not acquire this edit's coverage.
                continue;
            }
            let Ok(cache_path) = super::paths::stable_workspace_path_key(
                &self.context.workspace_root,
                &path.to_string_lossy(),
            ) else {
                continue;
            };
            self.evidence.edit_read_coverage.insert(
                cache_path.clone(),
                EditReadCoverage {
                    snapshot: snapshot.clone(),
                    ranges: file
                        .seen_ranges
                        .iter()
                        .map(|range| (range.start, range.end))
                        .collect(),
                },
            );
            self.evidence.edit_snapshots.insert(cache_path, snapshot);
        }
    }

    /// Returns the newest snapshot identifier established by read_file.
    /// This cache is task/edit safety state, not model-visible duplicate coverage.
    fn cached_snapshot(&self, path: &str) -> Option<String> {
        self.evidence.edit_snapshots.get(path).cloned()
    }

    /// Invalidates source/search/list caches affected by known changed paths.
    pub(super) fn invalidate_workspace_cache_for_paths(&mut self, changed_paths: &HashSet<String>) {
        self.evidence.invalidate_paths(changed_paths);
    }

    /// Invalidates all workspace evidence after a shell mutation with unknown scope.
    pub(super) fn invalidate_workspace_cache(&mut self) {
        self.evidence.invalidate_workspace();
    }
}

/// Rejections that more read evidence (or a fresher read) would resolve.
fn is_read_evidence_rejection(message: &str) -> bool {
    [
        "read coverage",
        "did not display required lines",
        "changed after it was read",
        "is stale",
        "no longer backed by read_file",
    ]
    .iter()
    .any(|needle| message.contains(needle))
}

struct AnchorBinding {
    daemon_snapshot: String,
    /// Local `r_<digest>` handle of the contents the daemon snapshot holds.
    revision: String,
    prior_ranges: Vec<(usize, usize)>,
}

const SELF_ANCHORED_EDITS: [&str; 7] = [
    "replaceText",
    "patchHunk",
    "replaceNode",
    "replaceBody",
    "deleteNode",
    "insertBefore",
    "insertAfter",
];

/// A change verifies itself when every edit locates its target by text or
/// symbol name, or when it only deletes or moves the file. Line-addressed
/// edits still need read coverage: a line number proves nothing by itself.
fn change_is_self_anchored(change: &Map<String, Value>) -> bool {
    let operation = change
        .get("fileOp")
        .and_then(|op| op.get("kind"))
        .and_then(Value::as_str);
    if operation.is_some_and(|kind| !matches!(kind, "delete" | "move")) {
        return false;
    }
    match change.get("edits").and_then(Value::as_array) {
        Some(edits) if !edits.is_empty() => edits.iter().all(|edit| {
            edit.get("kind")
                .and_then(Value::as_str)
                .is_some_and(|kind| SELF_ANCHORED_EDITS.contains(&kind))
        }),
        _ => operation.is_some(),
    }
}

/// Lines a concretized edit must have been shown (mirrors the daemon's
/// `requiredSeenRanges`).
fn concrete_edit_range(edit: &Value) -> Option<(usize, usize)> {
    let line = |value: Option<&Value>| value.and_then(Value::as_u64).map(|n| n as usize);
    match edit.get("kind").and_then(Value::as_str)? {
        "replace" | "delete" => {
            let range = edit.get("range")?;
            Some((line(range.get("start"))?, line(range.get("end"))?))
        }
        "insert" => {
            let at = edit.get("at")?;
            match at.get("kind").and_then(Value::as_str)? {
                "before" | "after" => line(at.get("line")).map(|n| (n, n)),
                _ => None,
            }
        }
        _ => None,
    }
}

/// Repairs request shapes models commonly send whose intent is unambiguous:
/// `changes` encoded as a JSON (or patch) string, a single top-level `path`
/// for path-less changes, top-level `edits`, and bare edits placed directly
/// in `changes`. Anything still ambiguous is left for validation to reject.
fn normalize_request_shape(request: &mut Value) {
    let Some(object) = request.as_object_mut() else {
        return;
    };
    if let Some(Value::String(encoded)) = object.get("changes") {
        if encoded.trim_start().starts_with("*** Begin Patch") {
            if !object.contains_key("patch") {
                let patch = object.remove("changes").expect("changes present");
                object.insert("patch".into(), patch);
            }
        } else if let Ok(decoded) = serde_json::from_str::<Value>(encoded) {
            let decoded = match decoded {
                Value::Object(_) => Value::Array(vec![decoded]),
                other => other,
            };
            object.insert("changes".into(), decoded);
        }
    }
    let top_path = object
        .get("path")
        .and_then(Value::as_str)
        .map(str::to_owned);
    if !object.contains_key("changes")
        && !object.contains_key("patch")
        && let Some(path) = &top_path
        && (object.contains_key("edits") || object.contains_key("fileOp"))
    {
        let mut change = Map::new();
        change.insert("path".into(), json!(path));
        for key in ["edits", "fileOp", "snapshot"] {
            if let Some(value) = object.remove(key) {
                change.insert(key.into(), value);
            }
        }
        object.insert("changes".into(), json!([change]));
    }
    let Some(changes) = object.get_mut("changes").and_then(Value::as_array_mut) else {
        return;
    };
    let is_bare_edit = |value: &Value| {
        value.get("kind").is_some() && value.get("edits").is_none() && value.get("fileOp").is_none()
    };
    let mut repaired: Vec<Value> = Vec::with_capacity(changes.len());
    for mut change in changes.drain(..) {
        if is_bare_edit(&change) {
            let target = change
                .get("path")
                .and_then(Value::as_str)
                .map(str::to_owned)
                .or_else(|| top_path.clone());
            if let Some(object) = change.as_object_mut() {
                object.remove("path");
            }
            // Join the previous change for the same file, else start one.
            let previous = repaired.last_mut().filter(|last| {
                target.is_none() || last.get("path").and_then(Value::as_str) == target.as_deref()
            });
            match previous.and_then(|last| last.get_mut("edits").and_then(Value::as_array_mut)) {
                Some(edits) => edits.push(change),
                None => match target {
                    Some(path) => repaired.push(json!({"path": path, "edits": [change]})),
                    None => repaired.push(change),
                },
            }
            continue;
        }
        if let (Some(path), Some(object)) = (&top_path, change.as_object_mut())
            && !object.contains_key("path")
        {
            object.insert("path".into(), json!(path));
        }
        repaired.push(change);
    }
    *changes = repaired;
    if top_path.is_some() {
        object.remove("path");
    }
}

/// Accepts the flat range shape used by older Yeet prompts and sessions.
///
/// Current edits place line anchors under `range`. Models can retain the older
/// `{kind:"replace",start,end,startHash,endHash,text}` shape across context
/// windows, so normalize that shape before the edit daemon validates it. This
/// is intentionally limited to unambiguous replace/delete ranges.
fn normalize_legacy_edit_shapes(request: &mut Value) {
    let Some(changes) = request.get_mut("changes").and_then(Value::as_array_mut) else {
        return;
    };
    merge_same_path_edits(changes);
    for change in changes {
        let Some(edits) = change.get_mut("edits").and_then(Value::as_array_mut) else {
            continue;
        };
        for edit in edits {
            let Some(object) = edit.as_object_mut() else {
                continue;
            };
            // `insert` takes `at`; a range here means "insert at this line".
            if object.get("kind").and_then(Value::as_str) == Some("insert")
                && !object.contains_key("at")
                && let Some(line) = object
                    .remove("range")
                    .and_then(|range| range.get("start").cloned())
                    .or_else(|| object.get("line").cloned())
            {
                object.remove("line");
                object.insert("at".into(), json!({"kind": "before", "line": line}));
                continue;
            }
            if object.contains_key("range")
                || !matches!(
                    object.get("kind").and_then(Value::as_str),
                    Some("replace" | "delete")
                )
            {
                continue;
            }
            let (Some(start), Some(end)) =
                (object.get("start").cloned(), object.get("end").cloned())
            else {
                continue;
            };
            let mut range = serde_json::Map::new();
            range.insert("start".into(), start);
            range.insert("end".into(), end);
            if let Some(value) = object.get("startHash").cloned() {
                range.insert("startHash".into(), value);
            }
            if let Some(value) = object.get("endHash").cloned() {
                range.insert("endHash".into(), value);
            }
            object.remove("start");
            object.remove("end");
            object.remove("startHash");
            object.remove("endHash");
            object.insert("range".into(), Value::Object(range));
        }
    }
}

/// Folds several edit-only change objects for one path into the first, since
/// the daemon rejects multiple changes that target the same file.
fn merge_same_path_edits(changes: &mut Vec<Value>) {
    let edit_only =
        |value: &Value| value.get("fileOp").is_none() && value.get("snapshot").is_none();
    let mut merged: Vec<Value> = Vec::with_capacity(changes.len());
    for change in changes.drain(..) {
        let edits = change.get("edits").and_then(Value::as_array).cloned();
        let path = change
            .get("path")
            .and_then(Value::as_str)
            .map(str::to_owned);
        if let (Some(edits), Some(path)) = (edits, path)
            && edit_only(&change)
            && let Some(existing) = merged.iter_mut().find(|candidate| {
                candidate.get("path").and_then(Value::as_str) == Some(path.as_str())
                    && edit_only(candidate)
            })
            && let Some(list) = existing.get_mut("edits").and_then(Value::as_array_mut)
        {
            list.extend(edits);
            continue;
        }
        merged.push(change);
    }
    *changes = merged;
}

#[cfg(test)]
mod contract_tests {
    use super::*;

    #[test]
    fn common_misshapen_requests_are_repaired() {
        let edit = json!({"kind":"replaceText","oldText":"a","newText":"b"});
        // Shapes observed in failed session calls.
        let cases = [
            json!({"changes": json!([{"path":"x.rs","edits":[edit]}]).to_string()}),
            json!({"path":"x.rs","changes": json!([{"edits":[edit]}]).to_string()}),
            json!({"path":"x.rs","changes":[{"edits":[edit]}]}),
            json!({"path":"x.rs","changes":[edit]}),
            json!({"path":"x.rs","edits":[edit]}),
        ];
        for mut request in cases {
            normalize_request_shape(&mut request);
            assert_eq!(
                request,
                json!({"changes":[{"path":"x.rs","edits":[edit]}]}),
                "repaired shape"
            );
        }
        let mut stray = json!({"changes":[{"path":"a.rs","edits":[edit]}, edit]});
        normalize_request_shape(&mut stray);
        assert_eq!(
            stray,
            json!({"changes":[{"path":"a.rs","edits":[edit, edit]}]})
        );
        let mut patch = json!({"changes":"*** Begin Patch\n*** End Patch"});
        normalize_request_shape(&mut patch);
        assert!(patch.get("patch").is_some() && patch.get("changes").is_none());
    }

    #[test]
    fn externalized_edit_preserves_outcome_and_full_retrievable_result() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path().to_path_buf();
        let mut registry = ToolRegistry::new_with_bridge_handle(
            BridgeHandle::lazy_for_workspace(root.clone()),
            root,
            WorkerRegistry::new(Vec::new()).unwrap(),
            PermissionBroker::default(),
        )
        .unwrap();
        let result = json!({
            "mutationOutcome":"applied",
            "diagnosticsStatus":"failed",
            "diagnosticsError":"진단 오류 ".repeat(1000),
            "diagnostics":[],
            "files":(0..10).map(|index| json!({
                "path":format!("src/file-{index}.rs"), "operation":"update",
                "diff":{"text":"large change\n".repeat(2000)},
            })).collect::<Vec<_>>(),
        });
        let rendered = registry
            .externalize_if_large(result.clone(), 16 * 1024, None)
            .unwrap();
        let compact: Value = serde_json::from_str(&rendered).unwrap();
        assert_eq!(compact["mutationOutcome"], "applied");
        assert_eq!(compact["diagnosticsStatus"], "failed");
        assert_eq!(compact["diagnosticsErrorTruncated"], true);
        assert!(compact["diagnosticsError"].as_str().unwrap().len() < 1200);
        assert_eq!(compact["fileCount"], 10);
        assert_eq!(compact["filesTruncated"], true);
        assert_eq!(compact["files"][0]["path"], "src/file-0.rs");
        assert_eq!(compact["files"][0]["operation"], "update");
        assert!(rendered.len() < 10 * 1024);
        let artifact = compact["artifactId"].as_str().unwrap();
        let retained: Value =
            serde_json::from_slice(&std::fs::read(registry.artifacts.path(artifact)).unwrap())
                .unwrap();
        assert_eq!(retained, result);
    }
}
