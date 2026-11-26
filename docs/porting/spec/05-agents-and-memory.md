# Chapter 05 — Agent groups and memory

Sources: `Harness/agents/**` (mod, state, registry, handle, actions, supervisor, group/*, member/*, runtime/*, task/*), `Harness/memory/*` (mod, types, store, chunking, embedding, local, cloud, retrieval, capture, management, model_install). Test modules and `tests.rs` omitted.

Method: §A–§B give contracts, constants and on-disk formats in tables; §C reproduces the complete non-test reference source, normative for every branch. Where prose and source differ, source wins.

## A. Agent groups

### A.1 Purpose and boundaries
An *Agent Group* lets the primary (“main”) agent delegate bounded work to worker members that run as their own coordinators (Ch02) built by `AgentRuntimeFactory` (Ch04 §2). `AgentGroupSupervisor` owns the active group; `handle()` returns a cheap `AgentGroupHandle` given to the primary coordinator via `set_agent_group(Some(handle))` (None ⇒ `AgentMode::Single`). Group tools exposed to the model are specified in Ch03 (agent/worker tools); the registry/state machine here backs them.

### A.2 Types
- `AgentId` = UUID. `AgentStatus` serialized snake_case: `idle`, `running`.
- `AgentState` JSON: `{id,name,model,workspace,decisions:[{summary}],coworkers:[id],parent_agent:id|null,status}` (`spawned_by` is serialized as `parent_agent`; lineage grants no authority).
- Decisions are explicit short summaries, never private reasoning or streaming deltas.
- `AgentGroupPolicy{write_policy, auto_deploy}` from `AgentGroupSettings`: `write_policy == "primary_only"` → `PrimaryOnly`, anything else → `SingleWriter`. `group_guidance()` = (when `auto_deploy`) the string `Delegate independent or parallelizable work to Group Agents when doing so improves the result.`
- Worker prompt (verbatim): `Role: {role} worker. Complete this bounded delegated task and return concise findings with concrete evidence for the primary agent.\n\nTask:\n{objective trimmed}`.
- Worker reasoning level: model name (lowercased) contains `luna` → `low`, else `medium`.

### A.3 State machine / concurrency
Group lifecycle (create → start/resume → running → completed/cancelled/stopped), member lifecycle, scheduler and write-lock policy are in `group/{state,scheduler,runtime,worker,commands,control_commands,snapshot}.rs` and `registry.rs`, `handle.rs`, `actions.rs` (§C). `SingleWriter` means at most one member may hold the workspace write grant at a time (scheduler arbitrates); `PrimaryOnly` means only the primary may write. Members run on dedicated threads; all shared state is mutex-guarded and exposed to the UI as snapshots (`group_item()`, `task_items()` in Ch04 service state).

### A.4 Frontend commands touching groups (Ch04 §3)
CreateAgentGroup(objective) → `create_group(objective, current_session_id)`; Start/Resume → `start_group_background(group_id, resume)`; Cancel/Stop/Inspect (unknown group → `unknown Agent Group: {id}`); MessageAgent; StopAgent; RemoveAgent; SpawnAgent(role,description,prompt) → creates a group with objective `Complete this shared objective. The caller requested an initial {role} focus ({description}). The Group Agent coordinator decides whether and how to delegate members.\n\n{prompt}` and starts it.

## B. Memory

### B.1 Purpose and boundaries
Native, local persistent memory: records with FTS5 text search and optional embedding vectors, strictly partitioned into a *shared* database (`main` schema, model-visible) and a *protected* database (`protected` schema, local-only, never model-visible: “Model access is shared-only until protected context provenance is enforced across every generation path”).

### B.2 Types (JSON, `serde`)
- `MemoryKind`: `explicit` | `whole-session` (kebab-case); key strings the same.
- `Privacy`: `shared` (schema `main`) | `local-only` (schema `protected`).
- `MemoryScope`: `{"kind":"workspace","workspaceId":"…"}` | `{"kind":"user-global"}`; key = workspace id or `""`.
- `MemoryAccess{workspace_id, management}`; `local_management(ws)` requires non-empty ws (`workspace identity is required`) and `management=true`; `shared_consumer(ws)` = same with `management=false`. `allows(scope, privacy)` = `(privacy==Shared || management) && (scope==UserGlobal || scope==Workspace(ws))`.
- `KindSettings{enabled, localOnly, sharedProfileId, localProfileId}`, `MemorySettings{revision, explicit, wholeSession}` — both `deny_unknown_fields`, camelCase.
- `MemorySource{sessionId, windowId, sourceRevision, start, end}` (deny unknown).
- `MemoryRecord{id, revision, kind, scope, privacy, text, tags, source|null, edited, createdAt, updatedAt, indexingStatus}`.
- `SaveMemory::validate`: text non-blank and ≤131072 bytes (`memory text must contain 1..131072 bytes`); ≤32 tags each ≤128 bytes (`invalid memory tags`); workspace id non-empty ≤256 (`invalid workspace identity`); whole-session requires source (`session memory requires provenance`); source needs non-empty session_id and source_revision and `start<=end` (`invalid source provenance`).
- `MemoryFilter{kind,privacy,query,after,limit}`; `MemoryPage{records,nextCursor}`.

### B.3 SQLite layout (rusqlite → SQLite3 in Swift; FTS5 required)
Files under `<config>/memory/`: `shared.sqlite3` (main) and a protected database file ATTACHed as `protected` (0600). `busy_timeout` 5 s. Per schema: `journal_mode=DELETE` (do NOT use WAL: atomic attached commits), `synchronous=FULL`, `secure_delete=ON`; `user_version` must be ≤3 (`memory database requires a newer Yeet version`); migration runs in one `BEGIN IMMEDIATE`; version 1 → drop `vectors`, set every record body `indexingStatus='pending'`, jobs `pending`.
```sql
CREATE TABLE IF NOT EXISTS {schema}.records (id TEXT PRIMARY KEY, revision INTEGER NOT NULL, workspace TEXT NOT NULL, kind TEXT NOT NULL, body TEXT, source_key TEXT UNIQUE);
CREATE INDEX IF NOT EXISTS {schema}.records_scope ON records(workspace,kind,id);
CREATE VIRTUAL TABLE IF NOT EXISTS {schema}.search USING fts5(id UNINDEXED,text);
CREATE TABLE IF NOT EXISTS {schema}.suppressions (workspace TEXT NOT NULL, session TEXT NOT NULL, window TEXT NOT NULL, start INTEGER NOT NULL, end INTEGER NOT NULL, PRIMARY KEY(workspace,session,window,start,end));
CREATE TABLE IF NOT EXISTS {schema}.vectors (id TEXT NOT NULL, revision INTEGER NOT NULL, fingerprint TEXT NOT NULL, start INTEGER NOT NULL, end INTEGER NOT NULL, vector TEXT NOT NULL, PRIMARY KEY(id,fingerprint,start,end));
CREATE TABLE IF NOT EXISTS {schema}.jobs (id TEXT PRIMARY KEY, revision INTEGER NOT NULL, status TEXT NOT NULL);
PRAGMA {schema}.user_version=3;
-- main DB only (unqualified):
CREATE TABLE IF NOT EXISTS settings(workspace TEXT PRIMARY KEY, body TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS profiles(id TEXT PRIMARY KEY, body TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS capture_epochs(workspace TEXT PRIMARY KEY, since TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS captured_sessions(workspace TEXT NOT NULL, session TEXT NOT NULL, updated_at TEXT NOT NULL, PRIMARY KEY(workspace,session));
```
`records.body` is the JSON of `MemoryRecord` (NULL = tombstone retained for suppression); `vector` is a JSON array text.

### B.4 Chunking (`chunk_text(text, max_chars, overlap_chars)`)
Require `64 <= max_chars <= 16000` and `overlap < max_chars/2` (`invalid chunk bounds`). Work in Unicode scalar indices. Loop: `end = min(start+max_chars, len)`; if `end < len`, search backward from `end-1` down to `start+max_chars/2` for a `"\n"` char; if found `end = i+1`. Emit chunk (byte offsets `start,end`, text) unless whitespace-only. If `end==len` stop; else `start = max(end - overlap, start+1)`.

### B.5 Embedding profile
`EmbeddingProfile{id, execution: cloud|managed-local, model, source, resolvedModel, dimensions, preprocessingRevision}` (camelCase, deny unknown). `fingerprint()`: validates id non-empty ≤128 of `[A-Za-z0-9._-]`, other strings non-empty, dimensions 1..=65536 (`invalid embedding profile`); fingerprint = lowercase hex SHA-256 of the JSON serialization of the tuple `[execution, model, source, resolvedModel, dimensions, preprocessingRevision]` (a JSON array). `validate_vectors(vectors,count,dims)`: count 1..=64, dims 1..=65536, `vectors.len()==count` else `invalid embedding shape`; each vector has length dims, all finite, not all zero else `invalid embedding values`.

### B.6 Porting (candle → Core ML/MLX)
`local.rs` runs a managed local embedder (candle MiniLM per `model_install.rs` manifest); Swift: Core ML / MLX with the identical tokenizer, pooling and normalization — the fingerprint's `resolvedModel` + `preprocessingRevision` must change whenever numerics change so stale vectors are rebuilt. Cloud profiles are probed by `probe_cloud_profile` (cloud.rs).

## C. Reference source (normative, non-test)

#### `Harness/agents/actions.rs`
```rust
//! Harness commands shared by run hosts and frontends.
//!
//! Adapters interpret these intents; this module never renders UI.

use crate::model::{AgentGroupSettings, AgentMode, AutonomyMode, SandboxAction};
use serde::{Deserialize, Serialize};

// FrontendCommand is defined here and re-exported by model for wire compatibility.

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum FrontendCommand {
    RequestTasks,
    ManageTask {
        action: crate::harness::tasks::TaskAction,
        request_id: String,
    },
    StartDebate {
        topic: String,
        #[serde(default)]
        models: Option<crate::debate::DebateModels>,
    },
    Submit {
        text: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        images: Vec<crate::core::ImageAttachment>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        attachment_ids: Vec<String>,
    },
    Interrupt,
    /// Session-scoped access to an already approved shell job. Never starts a process.
    ShellJob {
        job_id: String,
        action: String,
        request_id: String,
        #[serde(default)]
        offset: usize,
        #[serde(default)]
        data: String,
        #[serde(default)]
        rows: u16,
        #[serde(default)]
        cols: u16,
    },
    RegenerateLast,
    EditLast {
        text: String,
    },
    /// Resolves only the permission request presented to the caller.
    ResolvePermission {
        request_id: String,
        granted: bool,
        /// With `granted`, keep the approval for the rest of this session.
        #[serde(default)]
        session: bool,
    },
    /// Answers the pending main-agent question; `None` dismisses it.
    AnswerQuestion {
        request_id: String,
        #[serde(default)]
        answer: Option<String>,
    },
    AllowShell,
    DenyShell,
    AllowNativeApp,
    DenyNativeApp,
    RequestModels,
    SelectModel {
        model: String,
    },
    SelectReasoning {
        level: String,
    },
    SetGoal {
        enabled: bool,
    },
    SetAgentMode {
        mode: AgentMode,
    },
    SetAutonomyMode {
        mode: AutonomyMode,
    },
    /// Creates one durable Group Agent for a shared objective.
    CreateAgentGroup {
        objective: String,
    },
    /// Starts the stored Group Agent coordinator asynchronously.
    StartAgentGroup {
        group_id: String,
    },
    ResumeAgentGroup {
        group_id: String,
    },
    CancelAgentGroup {
        group_id: String,
    },
    StopAgentGroup {
        group_id: String,
    },
    InspectAgentGroup {
        group_id: String,
    },
    /// Advanced member control scoped to the active Group Agent.
    MessageAgent {
        agent_id: String,
        message: String,
    },
    /// Compatibility shortcut: turns the supplied task into a Group Agent objective.
    SpawnAgent {
        role: String,
        description: String,
        prompt: String,
    },
    /// Removes a member from the group, or every stopped member when
    /// `agent_id` is `None`.
    RemoveAgent {
        #[serde(default)]
        agent_id: Option<String>,
    },
    /// Stops a group member, or every member when `agent_id` is `None`.
    StopAgent {
        #[serde(default)]
        agent_id: Option<String>,
    },
    RequestSessions,
    RenameSession {
        session_id: String,
        title: String,
    },
    MoveSession {
        session_id: String,
        workspace_path: String,
    },
    DeleteSession {
        session_id: String,
    },
    LoadSession {
        session_id: String,
    },
    NewSession,
    RequestCapabilities,
    ToggleCapability {
        id: String,
    },
    RequestAuth,
    AuthLogin {
        provider: String,
    },
    AuthLogout {
        provider: String,
    },
    AuthSetApiKey {
        provider: String,
        key: String,
    },
    RequestProviders,
    SaveProvider {
        id: String,
        base_url: String,
        require_api_key: bool,
    },
    RemoveProvider {
        id: String,
    },
    RequestSettings,
    SetAppearance {
        appearance: String,
    },
    SetTheme {
        mode: String,
        value: String,
    },
    SetContextLength {
        length: Option<u64>,
    },
    SetAgentGroupSettings {
        settings: AgentGroupSettings,
    },
    SetOpenAiFlex {
        enabled: bool,
    },
    SetServiceBackend {
        service: String,
        backend: String,
        #[serde(default)]
        server: Option<String>,
    },
    RequestWebSearchStatus,
    PlanWebSearchSetup,
    InstallWebSearch {
        target: String,
    },
    TestWebSearch,
    SetWebSearchEndpoint {
        url: Option<String>,
    },
    RequestSandbox,
    UpdateSandbox {
        action: SandboxAction,
    },
    ExtensionCommand {
        command: String,
        #[serde(default)]
        args: Vec<String>,
    },
    Shutdown,
}
```

#### `Harness/memory/capture.rs`
```rust
//! Deterministic post-commit capture. This ingests canonical text only; it never
//! downloads, embeds, summarizes or calls a provider. Transcript storage remains
//! authoritative and independently preserved.

use super::{
    store::{clear_derived, insert_record, suppressed},
    *,
};
use crate::{
    model::ConversationKind,
    session_store::{RunStatus, StoredSession},
};
use anyhow::{Result, ensure};
use chrono::{DateTime, Utc};
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use uuid::Uuid;

impl MemoryStore {
    /// Retry post-commit ingestion after restart. This deliberately uses the
    /// same enablement epoch as live capture; it cannot turn into backfill.
    pub fn reconcile_workspace(
        &mut self,
        sessions: &crate::session_store::SessionStore,
        workspace: &std::path::Path,
        cancel: &std::sync::atomic::AtomicBool,
    ) -> Result<usize> {
        let id = crate::session_store::ensure_workspace_id(workspace)?;
        let settings = self.settings(&id)?;
        if !settings.whole_session.enabled || settings.whole_session.local_only {
            return Ok(0);
        }
        let mut captured = 0;
        for summary in sessions.list(workspace)? {
            ensure!(
                !cancel.load(std::sync::atomic::Ordering::Acquire),
                "cancelled"
            );
            let session = sessions.load(&summary.id)?;
            if session.workspace_id.as_deref() != Some(&id) {
                continue;
            }
            captured += self.capture_session(&session)?;
        }
        Ok(captured)
    }
    /// Capture only runs begun after explicit enablement. Reconciliation of an
    /// existing session is NOT historical backfill. Unknown/legacy enablement
    /// is baselined at first observation rather than silently importing history.
    pub fn capture_session(&mut self, session: &StoredSession) -> Result<usize> {
        let Some(workspace) = session.workspace_id.as_deref() else {
            return Ok(0);
        };
        let settings = self.settings(workspace)?;
        if !settings.whole_session.enabled || settings.whole_session.local_only {
            return Ok(0);
        }
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        // Recheck under the write transaction so disable/privacy changes fence
        // a concurrently prepared snapshot before any text is committed.
        let settings = store::read_settings(&tx, workspace)?;
        if !settings.whole_session.enabled || settings.whole_session.local_only {
            return Ok(0);
        }
        tx.execute(
            "INSERT OR IGNORE INTO capture_epochs VALUES (?1,?2)",
            params![workspace, Utc::now().to_rfc3339()],
        )?;
        let since: String = tx.query_row(
            "SELECT since FROM capture_epochs WHERE workspace=?1",
            [workspace],
            |r| r.get(0),
        )?;
        let since = DateTime::parse_from_rfc3339(&since)?.with_timezone(&Utc);
        let previous: Option<String> = tx
            .query_row(
                "SELECT updated_at FROM captured_sessions WHERE workspace=?1 AND session=?2",
                params![workspace, session.id],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(previous) = previous
            && DateTime::parse_from_rfc3339(&previous)?.with_timezone(&Utc) > session.updated_at
        {
            return Ok(0);
        }

        let mut episodes = BTreeMap::new();
        for (start, entry) in session.conversation.iter().enumerate() {
            if !matches!(entry.kind, ConversationKind::User { .. }) {
                continue;
            }
            let Some(run) = session
                .runs
                .iter()
                .rev()
                .find(|run| run.user_entry_id.as_deref() == Some(entry.id.as_str()))
            else {
                continue;
            };
            if run.status == RunStatus::Running {
                episodes.insert(entry.id.clone(), (String::new(), String::new(), false));
                continue;
            }
            let end = session.conversation[start + 1..]
                .iter()
                .position(|e| matches!(e.kind, ConversationKind::User { .. }))
                .map_or(session.conversation.len(), |offset| start + 1 + offset);
            let mut text = String::new();
            for entry in &session.conversation[start..end] {
                // No hidden reasoning, request-only context, activity/status
                // messages or recursive native-memory tool envelopes.
                let kind = match &entry.kind {
                    ConversationKind::User { .. } => Some(entry.kind.clone()),
                    ConversationKind::Assistant {
                        content,
                        tool_calls,
                    } => Some(ConversationKind::Assistant {
                        content: content.clone(),
                        tool_calls: tool_calls
                            .iter()
                            .filter(|call| !call.name.starts_with("memory_"))
                            .cloned()
                            .collect(),
                    }),
                    ConversationKind::ToolCall { tool_call }
                        if !tool_call.name.starts_with("memory_") =>
                    {
                        Some(entry.kind.clone())
                    }
                    ConversationKind::Skill { .. } | ConversationKind::Mcp { .. } => {
                        Some(entry.kind.clone())
                    }
                    _ => None,
                };
                if let Some(kind) = kind {
                    text.push_str(&serde_json::to_string(&kind)?);
                    text.push('\n');
                }
            }
            // Version the deterministic rendering and hash; byte offsets refer
            // to this episode rendering, linked by immutable conversation IDs.
            let revision = format!("conversation-v1:{:x}", Sha256::digest(text.as_bytes()));
            episodes.insert(entry.id.clone(), (revision, text, run.started_at >= since));
        }
        let scope = MemoryScope::Workspace(workspace.into());
        // Retire stale automatic records atomically with publishing their
        // replacements. User overrides and source suppression always win.
        for privacy in [Privacy::Shared, Privacy::LocalOnly] {
            let schema = privacy.schema();
            let records = {
                let mut statement = tx.prepare(&format!("SELECT body FROM {schema}.records WHERE workspace=?1 AND kind='whole-session' AND body IS NOT NULL"))?;
                statement
                    .query_map([workspace], |r| r.get::<_, String>(0))?
                    .collect::<std::result::Result<Vec<_>, _>>()?
            };
            for body in records {
                let record: MemoryRecord = serde_json::from_str(&body)?;
                let Some(source) = &record.source else {
                    continue;
                };
                if source.session_id != session.id || record.edited || privacy == Privacy::LocalOnly
                {
                    continue;
                }
                if episodes
                    .get(&source.window_id)
                    .is_some_and(|(revision, _, _)| revision == &source.source_revision)
                {
                    continue;
                }
                clear_derived(&tx, privacy, &record.id)?;
                tx.execute(&format!("UPDATE {schema}.records SET body=NULL,source_key=NULL,revision=revision+1 WHERE id=?1"), [&record.id])?;
            }
        }
        let mut inserted = 0;
        for (window, (revision, text, eligible)) in episodes {
            if !eligible {
                continue;
            }
            for chunk in chunk_text(&text, 3200, 320)? {
                let source = MemorySource {
                    session_id: session.id.clone(),
                    window_id: window.clone(),
                    source_revision: revision.clone(),
                    start: chunk.start as u64,
                    end: chunk.end as u64,
                };
                let key = format!(
                    "{:x}",
                    Sha256::digest(serde_json::to_vec(&(
                        scope.key(),
                        MemoryKind::WholeSession.key(),
                        &source
                    ))?)
                );
                let exists: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM main.records WHERE source_key=?1 UNION ALL SELECT 1 FROM protected.records WHERE source_key=?1)", [&key], |r| r.get(0))?;
                if exists || suppressed(&tx, &scope, &source)? {
                    continue;
                }
                let now = Utc::now().to_rfc3339();
                let input = SaveMemory {
                    kind: MemoryKind::WholeSession,
                    scope: scope.clone(),
                    privacy: Privacy::Shared,
                    text: chunk.text,
                    tags: vec![],
                    source: Some(source),
                };
                input.validate()?;
                ensure!(inserted < 100_000, "session_capture_capacity");
                let record = MemoryRecord {
                    id: Uuid::new_v4().to_string(),
                    revision: 1,
                    kind: input.kind,
                    scope: input.scope,
                    privacy: input.privacy,
                    text: input.text,
                    tags: input.tags,
                    source: input.source,
                    edited: false,
                    created_at: now.clone(),
                    updated_at: now,
                    indexing_status: "pending".into(),
                };
                insert_record(&tx, &record, Some(&key))?;
                inserted += 1;
            }
        }
        tx.execute("INSERT INTO captured_sessions VALUES (?1,?2,?3) ON CONFLICT(workspace,session) DO UPDATE SET updated_at=excluded.updated_at",params![workspace,session.id,session.updated_at.to_rfc3339()])?;
        tx.commit()?;
        Ok(inserted)
    }
}
```

#### `Harness/memory/chunking.rs`
```rust
//! Deterministic UTF-8-safe source spans. Conservative character bounds avoid
//! assuming a tokenizer until a validated embedding profile supplies one.

use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Chunk {
    pub start: usize,
    pub end: usize,
    pub text: String,
}

/// Cut one authorized episode. Offsets are bytes in original text; never call
/// across privacy, tool-group or source-revision boundaries.
pub fn chunk_text(text: &str, max_chars: usize, overlap_chars: usize) -> Result<Vec<Chunk>> {
    ensure!(
        (64..=16_000).contains(&max_chars) && overlap_chars < max_chars / 2,
        "invalid chunk bounds"
    );
    let boundaries: Vec<usize> = text
        .char_indices()
        .map(|(i, _)| i)
        .chain([text.len()])
        .collect();
    let length = boundaries.len() - 1;
    let mut result = Vec::new();
    let mut start = 0;
    while start < length {
        let mut end = (start + max_chars).min(length);
        if end < length {
            let floor = start + max_chars / 2;
            if let Some(i) = (floor..end)
                .rev()
                .find(|&i| &text[boundaries[i]..boundaries[i + 1]] == "\n")
            {
                end = i + 1;
            }
        }
        let chunk = &text[boundaries[start]..boundaries[end]];
        if !chunk.trim().is_empty() {
            result.push(Chunk {
                start: boundaries[start],
                end: boundaries[end],
                text: chunk.into(),
            });
        }
        if end == length {
            break;
        }
        start = end.saturating_sub(overlap_chars).max(start + 1);
    }
    Ok(result)
}
```

#### `Harness/memory/cloud.rs`
```rust
//! Cloud profile validation sends only an explicit bundled non-sensitive probe.
//! Real memory dispatch is gated until durable egress/job fencing is integrated.

use super::*;
use crate::core::BridgeClient;
use anyhow::{Result, ensure};
use serde_json::json;
use std::sync::atomic::AtomicBool;

/// Caller must obtain permission to contact the selected endpoint. No user
/// history, document or management-search query is accepted by this API.
pub fn probe_cloud_profile(
    bridge: &BridgeClient,
    id: String,
    model: String,
    cancel: &AtomicBool,
) -> Result<EmbeddingProfile> {
    ensure!(
        !id.is_empty() && model.contains('/'),
        "profile ID and provider/model are required"
    );
    let input = vec![
        "Yeet embedding compatibility probe: document.",
        "Yeet embedding compatibility probe: query.",
    ];
    let fields = json!({"model":model,"input":input})
        .as_object()
        .unwrap()
        .clone();
    let frame = bridge.request_cancellable("embed", fields, cancel)?;
    let batch: EmbeddingBatch = serde_json::from_value(
        frame
            .get("result")
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("missing embedding response"))?,
    )?;
    let dimensions = batch.vectors.first().map_or(0, Vec::len);
    validate_vectors(&batch.vectors, 2, dimensions)?;
    ensure!(batch.model == model, "embedding model mismatch");
    let profile = EmbeddingProfile {
        id,
        execution: EmbeddingExecution::Cloud,
        model,
        source: batch.source,
        resolved_model: batch.resolved_model,
        dimensions,
        preprocessing_revision: "plain-text-v1".into(),
    };
    profile.fingerprint()?;
    Ok(profile)
}
```

#### `Harness/agents/group/commands.rs`
```rust
//! The model-facing agent tools: schemas and argument parsing.
//!
//! The Group Agent coordinator's member delegation tools.

use anyhow::{Result, anyhow, bail};
use serde_json::{Map, Value, json};

use crate::{
    agents::{member::AgentRole, task::SpawnRequest},
    core::ToolDefinition,
};

pub(crate) const AGENT_TOOL: &str = "delegate_task";
/// Hidden compatibility alias for restored sessions created before the
/// agent tool; never exposed as a schema.
pub(crate) const LEGACY_PROPOSE_TOOL: &str = "propose_agent_tasks";

pub(crate) const TOOL_NAMES: [&str; 1] = [AGENT_TOOL];

const LEGACY_DESCRIPTION_CHARS: usize = 60;

pub(crate) fn tool_definitions() -> Vec<ToolDefinition> {
    vec![ToolDefinition::new(
        AGENT_TOOL,
        "Delegate one bounded, role-specific task to a member of this Group Agent. Include only the context that member needs; the group supplies its shared objective and relevant promoted findings. The call returns a member checkpoint to the coordinator. Multiple delegations in one response run concurrently and are all integrated into group state.",
        json!({
            "type":"object",
            "properties":{
                "description":{"type":"string","minLength":1,"maxLength":120,"description":"A short (3-8 word) label for the task."},
                "prompt":{"type":"string","minLength":1,"maxLength":12000,"description":"The complete, self-contained task for the agent."},
                "role":{"type":"string","enum":["researcher","implementer","verifier"]},
            },
            "required":["description","prompt","role"],
            "additionalProperties":false
        }),
    )]
}

pub(crate) fn parse_spawn(arguments: &Map<String, Value>) -> Result<SpawnRequest> {
    Ok(SpawnRequest {
        role: AgentRole::parse(required_str(arguments, "role")?)?,
        description: required_str(arguments, "description")?.to_owned(),
        prompt: required_str(arguments, "prompt")?.to_owned(),
        background: false,
    })
}

/// Parses the legacy `propose_agent_tasks` batch as foreground spawns.
pub(crate) fn parse_legacy_proposals(arguments: &Map<String, Value>) -> Result<Vec<SpawnRequest>> {
    let tasks = arguments
        .get("tasks")
        .and_then(Value::as_array)
        .ok_or_else(|| anyhow!("tasks must be an array"))?;
    if tasks.is_empty() {
        bail!("tasks must not be empty");
    }
    tasks
        .iter()
        .map(|value| {
            let object = value
                .as_object()
                .ok_or_else(|| anyhow!("each task must be an object"))?;
            let prompt = required_str(object, "task")?;
            Ok(SpawnRequest {
                role: AgentRole::parse(required_str(object, "role")?)?,
                description: prompt.chars().take(LEGACY_DESCRIPTION_CHARS).collect(),
                prompt: prompt.to_owned(),
                background: false,
            })
        })
        .collect()
}

fn required_str<'a>(arguments: &'a Map<String, Value>, key: &str) -> Result<&'a str> {
    let value = arguments
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or_default();
    if value.is_empty() {
        bail!("{key} is required");
    }
    Ok(value)
}
```

#### `Harness/agents/group/control_commands.rs`
```rust
//! Main-Agent facing Group Agent lifecycle operations.

use crate::core::ToolDefinition;
use serde_json::json;

pub(crate) const CREATE_TOOL: &str = "create_agent_group";
pub(crate) const START_TOOL: &str = "start_agent_group";
pub(crate) const RESUME_TOOL: &str = "resume_agent_group";
pub(crate) const CANCEL_TOOL: &str = "cancel_agent_group";
pub(crate) const STOP_TOOL: &str = "stop_agent_group";
pub(crate) const INSPECT_TOOL: &str = "inspect_agent_group";

pub(crate) const TOOL_NAMES: [&str; 6] = [
    CREATE_TOOL,
    START_TOOL,
    RESUME_TOOL,
    CANCEL_TOOL,
    STOP_TOOL,
    INSPECT_TOOL,
];

pub(crate) fn tool_definitions() -> Vec<ToolDefinition> {
    vec![
        ToolDefinition::new(
            CREATE_TOOL,
            "Create a Group Agent for one shared objective. The group owns decomposition, role-specific delegation, shared findings, and the integrated result.",
            json!({
                "type":"object",
                "properties":{"objective":{"type":"string","minLength":1,"maxLength":12000}},
                "required":["objective"],
                "additionalProperties":false
            }),
        ),
        ToolDefinition::new(
            START_TOOL,
            "Start the Group Agent coordinator for a created objective. Member work and findings remain inside the group; this returns one integrated group result.",
            group_id_schema(),
        ),
        ToolDefinition::new(
            RESUME_TOOL,
            "Resume a paused Group Agent from its saved coordinator context and member checkpoints.",
            group_id_schema(),
        ),
        ToolDefinition::new(
            CANCEL_TOOL,
            "Cancel the Group Agent coordinator and its active member work.",
            group_id_schema(),
        ),
        ToolDefinition::new(
            STOP_TOOL,
            "Stop the Group Agent and retire its member execution contexts.",
            group_id_schema(),
        ),
        ToolDefinition::new(
            INSPECT_TOOL,
            "Inspect the Group Agent lifecycle, member states, shared findings, and event stream.",
            group_id_schema(),
        ),
    ]
}

fn group_id_schema() -> serde_json::Value {
    json!({
        "type":"object",
        "properties":{"group_id":{"type":"string","format":"uuid"}},
        "required":["group_id"],
        "additionalProperties":false
    })
}
```

#### `Harness/memory/embedding.rs`
```rust
//! Embedding identity and response validation. Privacy checks happen before
//! transport; compatibility is stricter than matching dimensions.

use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum EmbeddingExecution {
    Cloud,
    ManagedLocal,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct EmbeddingProfile {
    pub id: String,
    pub execution: EmbeddingExecution,
    pub model: String,
    /// Endpoint identity returned by transport, not a secret URL.
    pub source: String,
    pub resolved_model: String,
    pub dimensions: usize,
    pub preprocessing_revision: String,
}

impl EmbeddingProfile {
    pub fn fingerprint(&self) -> Result<String> {
        ensure!(
            !self.id.is_empty()
                && self.id.len() <= 128
                && self
                    .id
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_' | b'.'))
                && !self.source.is_empty()
                && !self.model.is_empty()
                && !self.resolved_model.is_empty()
                && !self.preprocessing_revision.is_empty()
                && (1..=65536).contains(&self.dimensions),
            "invalid embedding profile"
        );
        let identity = (
            self.execution,
            &self.model,
            &self.source,
            &self.resolved_model,
            self.dimensions,
            &self.preprocessing_revision,
        );
        Ok(format!(
            "{:x}",
            Sha256::digest(serde_json::to_vec(&identity)?)
        ))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EmbeddingBatch {
    pub model: String,
    pub resolved_model: String,
    pub source: String,
    pub vectors: Vec<Vec<f32>>,
}

pub fn validate_vectors(vectors: &[Vec<f32>], count: usize, dimensions: usize) -> Result<()> {
    ensure!(
        count > 0 && count <= 64 && (1..=65536).contains(&dimensions) && vectors.len() == count,
        "invalid embedding shape"
    );
    ensure!(
        vectors.iter().all(|v| v.len() == dimensions
            && v.iter().all(|n| n.is_finite())
            && v.iter().any(|n| *n != 0.0)),
        "invalid embedding values"
    );
    Ok(())
}
```

#### `Harness/agents/runtime/factory.rs`
```rust
//! Builds independent `AgentCoordinator` instances with fresh history and
//! tool state for primary and delegated agents.

use std::path::PathBuf;

use anyhow::Result;

use crate::{
    agent::AgentCoordinator,
    permission::PermissionBroker,
    project_settings::ProjectSettingsStore,
    session_store::SessionStore,
    tools::{BridgeHandle, ToolRegistry},
    workers::WorkerRegistry,
};

#[derive(Clone)]
pub(crate) struct AgentRuntimeFactory {
    bridge: BridgeHandle,
    workspace_root: PathBuf,
    workers: WorkerRegistry,
    permission: PermissionBroker,
    project_settings: ProjectSettingsStore,
    store: SessionStore,
}

impl AgentRuntimeFactory {
    pub(crate) fn new(
        bridge: BridgeHandle,
        workspace_root: PathBuf,
        workers: WorkerRegistry,
        permission: PermissionBroker,
        project_settings: ProjectSettingsStore,
        store: SessionStore,
    ) -> Self {
        Self {
            bridge,
            workspace_root,
            workers,
            permission,
            project_settings,
            store,
        }
    }

    /// Builds a coordinator with independent history and tool state.
    ///
    /// Project-backed service settings are loaded for each build so workers
    /// created later do not inherit stale Web configuration.
    pub(crate) fn build(&self, active_session_id: Option<String>) -> Result<AgentCoordinator> {
        self.build_with_session(active_session_id, false)
    }

    /// Builds a nested Group coordinator with the owner's session tools but
    /// volatile model history, isolated from the Main Agent context file.
    pub(crate) fn build_group_scoped(
        &self,
        active_session_id: Option<String>,
    ) -> Result<AgentCoordinator> {
        self.build_with_session(active_session_id, true)
    }

    fn build_with_session(
        &self,
        active_session_id: Option<String>,
        volatile_group_context: bool,
    ) -> Result<AgentCoordinator> {
        let project = self.project_settings.load()?;
        self.bridge.set_openai_flex(project.openai_flex);

        let mut registry = ToolRegistry::new_with_bridge_handle(
            self.bridge.clone(),
            self.workspace_root.clone(),
            self.workers.clone(),
            self.permission.clone(),
        )?;
        registry.configure_web_backend(project.web.backend, project.web.server);
        registry.configure_searxng_url(project.web.searxng_url);
        if !volatile_group_context {
            // Questions are a main-agent capability; Group agents never prompt.
            registry.enable_user_questions();
        }

        let mut coordinator = AgentCoordinator::new(self.bridge.clone(), registry);
        if let Some(session_id) = active_session_id.as_ref() {
            coordinator.set_protected_write_paths([self.store.directory.join(session_id)]);
        }
        coordinator.set_session_runtime(self.store.clone(), active_session_id);
        if volatile_group_context {
            coordinator.use_volatile_group_context();
        }
        Ok(coordinator)
    }
}
```

#### `Harness/agents/handle.rs`
```rust
//! Narrow access to either Group Agent lifecycle controls or coordinator-only
//! member delegation. The Main Agent receives lifecycle controls; members
//! never receive a handle that can create another group.

use std::{
    collections::HashMap,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

use anyhow::{Result, anyhow, bail};
use serde_json::{Map, Value, json};

use crate::{
    agent::{AgentCoordinator, AgentEvent, AgentRunOutcome, AgentRunRequest},
    agents::{runtime::AgentRuntimeFactory, task::AgentTaskId},
    core::{ToolCall, ToolDefinition},
};

use super::{
    AgentId,
    group::{
        AgentGroupRuntime,
        commands::{self, AGENT_TOOL, LEGACY_PROPOSE_TOOL, TOOL_NAMES},
        control_commands, task_result,
    },
};

type Launch = std::result::Result<(AgentId, AgentTaskId), String>;

#[derive(Default)]
struct GroupCoordinatorSlot {
    group_id: Option<String>,
    coordinator: Option<AgentCoordinator>,
    run_sequence: u64,
}

#[derive(Clone)]
enum Surface {
    Main {
        factory: AgentRuntimeFactory,
        coordinator: Arc<Mutex<GroupCoordinatorSlot>>,
    },
    Members,
}

#[derive(Clone)]
pub(crate) struct AgentGroupHandle {
    runtime: AgentGroupRuntime,
    surface: Surface,
    /// Member tasks from one model response are started before waiting on any
    /// individual result, so independent work genuinely overlaps.
    prestarted: Arc<Mutex<HashMap<String, Launch>>>,
}

impl AgentGroupHandle {
    pub(super) fn new(runtime: AgentGroupRuntime, factory: AgentRuntimeFactory) -> Self {
        Self {
            runtime,
            surface: Surface::Main {
                factory,
                coordinator: Arc::new(Mutex::new(GroupCoordinatorSlot::default())),
            },
            prestarted: Arc::default(),
        }
    }

    pub(crate) fn members(runtime: AgentGroupRuntime) -> Self {
        Self {
            runtime,
            surface: Surface::Members,
            prestarted: Arc::default(),
        }
    }

    pub(crate) fn tool_definitions(&self) -> Vec<ToolDefinition> {
        match self.surface {
            Surface::Main { .. } => control_commands::tool_definitions(),
            Surface::Members => commands::tool_definitions(),
        }
    }

    pub(crate) fn tool_names(&self) -> &'static [&'static str] {
        match self.surface {
            Surface::Main { .. } => &control_commands::TOOL_NAMES,
            Surface::Members => &TOOL_NAMES,
        }
    }

    /// Guidance for the Main Agent when group delegation is enabled.
    pub(crate) fn group_guidance(&self) -> Option<String> {
        match self.surface {
            Surface::Main { .. } => self.runtime.group_guidance(),
            Surface::Members => None,
        }
    }

    pub(crate) fn bind_primary_agent(&self, id: AgentId) {
        self.runtime.bind_primary_agent(id);
    }

    pub(crate) fn reset_group_context(&self) {
        if let Surface::Main { coordinator, .. } = &self.surface {
            let mut state = lock_slot(coordinator);
            state.group_id = None;
            state.coordinator = None;
            state.run_sequence = 0;
        }
    }

    pub(crate) fn create_group(
        &self,
        objective: String,
        session: Option<String>,
    ) -> Result<String> {
        let Surface::Main {
            factory,
            coordinator,
        } = &self.surface
        else {
            bail!("only the Main Agent can create a Group Agent");
        };
        self.create_group_with(factory, coordinator, objective, session)
    }

    pub(crate) fn run_group_lifecycle(
        &self,
        group_id: &str,
        model: &str,
        session: Option<String>,
        cancel: &AtomicBool,
        resume: bool,
    ) -> Result<String> {
        let Surface::Main {
            factory,
            coordinator,
        } = &self.surface
        else {
            bail!("only the Main Agent can control a Group Agent lifecycle");
        };
        let result = self.run_group(
            factory,
            coordinator,
            group_id,
            model,
            session,
            resume,
            cancel,
        )?;
        Ok(result.to_string())
    }

    pub(crate) fn cancel_group(&self, group_id: &str) -> Result<()> {
        self.validate_runtime_group_id(group_id)?;
        self.runtime.cancel_group();
        Ok(())
    }

    pub(crate) fn stop_group(&self, group_id: &str) -> Result<()> {
        self.validate_runtime_group_id(group_id)?;
        self.runtime.stop_group();
        Ok(())
    }

    pub(crate) fn prestart(&self, calls: &[ToolCall], model: &str, session: Option<String>) {
        if !matches!(self.surface, Surface::Members) {
            return;
        }
        let requests = calls
            .iter()
            .filter(|call| call.name == AGENT_TOOL)
            .filter_map(|call| {
                let request = commands::parse_spawn(call.arguments.as_object()?).ok()?;
                Some((call.id.clone(), request))
            })
            .collect::<Vec<_>>();
        if requests.len() < 2 {
            return;
        }
        for (call_id, request) in requests {
            let launched = self
                .runtime
                .spawn(request, model, session.clone())
                .map_err(|error| error.to_string());
            self.lock_prestarted().insert(call_id, launched);
        }
    }

    pub(crate) fn execute(
        &self,
        call: &ToolCall,
        arguments: &Map<String, Value>,
        model: &str,
        session: Option<String>,
        cancel: &AtomicBool,
    ) -> Result<String> {
        let value = match &self.surface {
            Surface::Main {
                factory,
                coordinator,
            } => self.execute_group_control(
                factory,
                coordinator,
                call,
                arguments,
                model,
                session,
                cancel,
            )?,
            Surface::Members => {
                self.execute_member_delegation(call, arguments, model, session, cancel)?
            }
        };
        Ok(value.to_string())
    }

    #[allow(clippy::too_many_arguments)]
    fn execute_group_control(
        &self,
        factory: &AgentRuntimeFactory,
        slot: &Arc<Mutex<GroupCoordinatorSlot>>,
        call: &ToolCall,
        arguments: &Map<String, Value>,
        model: &str,
        session: Option<String>,
        cancel: &AtomicBool,
    ) -> Result<Value> {
        match call.name.as_str() {
            control_commands::CREATE_TOOL => {
                let objective = required_str(arguments, "objective")?.to_owned();
                let group_id = self.create_group_with(factory, slot, objective, session)?;
                Ok(json!({"groupId":group_id,"status":"created"}))
            }
            control_commands::START_TOOL => {
                let group_id = required_str(arguments, "group_id")?;
                self.run_group(factory, slot, group_id, model, session, false, cancel)
            }
            control_commands::RESUME_TOOL => {
                let group_id = required_str(arguments, "group_id")?;
                self.run_group(factory, slot, group_id, model, session, true, cancel)
            }
            control_commands::CANCEL_TOOL => {
                let group_id = required_str(arguments, "group_id")?;
                self.cancel_group(group_id)?;
                Ok(json!({"groupId":group_id,"status":"cancelled"}))
            }
            control_commands::STOP_TOOL => {
                let group_id = required_str(arguments, "group_id")?;
                self.stop_group(group_id)?;
                Ok(json!({"groupId":group_id,"status":"stopped"}))
            }
            control_commands::INSPECT_TOOL => {
                let group_id = required_str(arguments, "group_id")?;
                self.validate_runtime_group_id(group_id)?;
                Ok(json!({
                    "group":self.runtime.group_item(),
                    "tasks":self.runtime.task_items(),
                }))
            }
            LEGACY_PROPOSE_TOOL => {
                let objective = serde_json::to_string(arguments)?;
                let objective = format!(
                    "Continue the legacy task proposal as one coordinated Group Agent objective. Requested task set: {objective}"
                );
                let group_id = self.create_group_with(factory, slot, objective, session.clone())?;
                self.run_group(factory, slot, &group_id, model, session, false, cancel)
            }
            other => Err(anyhow!("unknown Group Agent lifecycle operation: {other}")),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn run_group(
        &self,
        factory: &AgentRuntimeFactory,
        slot: &Arc<Mutex<GroupCoordinatorSlot>>,
        group_id: &str,
        model: &str,
        session: Option<String>,
        continuation: bool,
        primary_cancel: &AtomicBool,
    ) -> Result<Value> {
        self.validate_runtime_group_id(group_id)?;
        let fresh_coordinator = { lock_slot(slot).coordinator.is_none() };
        if fresh_coordinator {
            let mut coordinator = match factory.build_group_scoped(session) {
                Ok(coordinator) => coordinator,
                Err(error) => {
                    self.runtime.fail_group(&error.to_string());
                    return Err(error);
                }
            };
            coordinator.set_agent_group(Some(Self::members(self.runtime.clone())));
            coordinator.set_permission_label("Group Agent coordinator".into());
            let mut state = lock_slot(slot);
            state.group_id = Some(group_id.to_owned());
            state.coordinator = Some(coordinator);
        } else {
            let mut state = lock_slot(slot);
            if state
                .group_id
                .as_deref()
                .is_some_and(|current| current != group_id)
            {
                bail!("the Group Agent coordinator belongs to a different group");
            }
            state.group_id = Some(group_id.to_owned());
        }
        let objective = self
            .runtime
            .group_item()
            .objective
            .ok_or_else(|| anyhow!("Agent Group has no objective"))?;
        self.runtime.begin_group(group_id)?;
        let group_cancel = self.runtime.coordinator_cancel();
        let (outcome, result_text) = {
            let mut state = lock_slot(slot);
            state.run_sequence = state.run_sequence.saturating_add(1);
            let run_sequence = state.run_sequence;
            let coordinator = state
                .coordinator
                .as_mut()
                .ok_or_else(|| anyhow!("Group Agent coordinator is unavailable"))?;
            let input = if continuation && !fresh_coordinator {
                "Resume the Group Agent objective from its coordinator history and member checkpoints.".to_owned()
            } else if continuation {
                self.runtime.resume_context()
            } else {
                objective
            };
            let goal_mode = Arc::new(AtomicBool::new(false));
            let infinite_goal = Arc::new(AtomicBool::new(false));
            let mut usage_sequence = 0u64;
            let monitor_done = AtomicBool::new(false);
            let monitor_cancel = group_cancel.clone();
            let monitor = thread::scope(|scope| {
                let monitor = scope.spawn(|| {
                    while !monitor_done.load(Ordering::Acquire) {
                        if primary_cancel.load(Ordering::Acquire) {
                            monitor_cancel.store(true, Ordering::Release);
                            break;
                        }
                        thread::sleep(Duration::from_millis(10));
                    }
                });
                let run = coordinator.run(
                    AgentRunRequest {
                        input: &input,
                        images: Vec::new(),
                        model,
                        reasoning_level: "auto",
                        attached_capabilities: None,
                        disabled_capabilities: Vec::new(),
                        goal_mode,
                        infinite_goal,
                        cancel: group_cancel.clone(),
                        continuation: continuation && !fresh_coordinator,
                    },
                    |event| match event {
                        AgentEvent::ModelAttemptFinished(_, Some(usage)) => {
                            usage_sequence = usage_sequence.saturating_add(1);
                            self.runtime.record_coordinator_usage(
                                &format!("{group_id}:{run_sequence}:usage:{usage_sequence}"),
                                &usage,
                            );
                        }
                        AgentEvent::AuxiliaryUsage {
                            usage,
                            already_counted_calls: 0,
                        } => {
                            usage_sequence = usage_sequence.saturating_add(1);
                            self.runtime.record_coordinator_usage(
                                &format!("{group_id}:{run_sequence}:aux:{usage_sequence}"),
                                &usage,
                            );
                        }
                        AgentEvent::Start | AgentEvent::ReasoningStart => {
                            self.runtime.record_coordinator_event(
                                "reasoning_started",
                                "Group coordinator is reasoning",
                            )
                        }
                        AgentEvent::ProviderActivity { title, detail } => {
                            self.runtime.record_coordinator_event(
                                "provider_activity",
                                detail.as_deref().map_or(title.as_str(), |detail| detail),
                            )
                        }
                        AgentEvent::ToolExecutionStarted(call) => {
                            self.runtime.record_coordinator_event(
                                "coordinator_tool_started",
                                &call.name.to_string(),
                            )
                        }
                        AgentEvent::ToolExecutionFinished {
                            call, succeeded, ..
                        } => self.runtime.record_coordinator_event(
                            if succeeded {
                                "coordinator_tool_finished"
                            } else {
                                "coordinator_tool_failed"
                            },
                            &call.name,
                        ),
                        _ => {}
                    },
                );
                monitor_done.store(true, Ordering::Release);
                let _ = monitor.join();
                run
            });
            let outcome = match monitor {
                Ok(outcome) => outcome,
                Err(error) => {
                    if group_cancel.load(Ordering::Acquire) {
                        self.runtime.cancel_group();
                    } else {
                        self.runtime.fail_group(&error.to_string());
                    }
                    return Err(error);
                }
            };
            let result = coordinator
                .model_history()
                .iter()
                .rev()
                .find(|message| {
                    message.role == crate::core::MessageRole::Assistant
                        && message
                            .content
                            .as_deref()
                            .is_some_and(|text| !text.trim().is_empty())
                })
                .and_then(|message| message.content.clone())
                .unwrap_or_default();
            (outcome, result)
        };
        match outcome {
            AgentRunOutcome::Completed | AgentRunOutcome::CompletedUnverified { .. } => {
                self.runtime.complete_group(result_text.clone());
            }
            AgentRunOutcome::GoalPaused { reason } | AgentRunOutcome::AutonomousIdle { reason } => {
                self.runtime.pause_group(&reason);
            }
        }
        if group_cancel.load(Ordering::Acquire) {
            self.runtime.cancel_group();
        }
        Ok(json!({
            "groupId":group_id,
            "status":self.runtime.group_item().status,
            "result":result_text,
        }))
    }

    fn create_group_with(
        &self,
        factory: &AgentRuntimeFactory,
        slot: &Arc<Mutex<GroupCoordinatorSlot>>,
        objective: String,
        session: Option<String>,
    ) -> Result<String> {
        let group_id = self.runtime.create_group(objective)?;
        let mut coordinator = match factory.build_group_scoped(session) {
            Ok(coordinator) => coordinator,
            Err(error) => {
                self.runtime.fail_group(&error.to_string());
                return Err(error);
            }
        };
        coordinator.set_agent_group(Some(Self::members(self.runtime.clone())));
        coordinator.set_permission_label("Group Agent coordinator".into());
        let mut state = lock_slot(slot);
        state.group_id = Some(group_id.clone());
        state.coordinator = Some(coordinator);
        state.run_sequence = 0;
        Ok(group_id)
    }

    fn validate_runtime_group_id(&self, requested: &str) -> Result<()> {
        if self.runtime.group_item().group_id != requested {
            bail!("unknown Agent Group: {requested}");
        }
        Ok(())
    }

    fn execute_member_delegation(
        &self,
        call: &ToolCall,
        arguments: &Map<String, Value>,
        model: &str,
        session: Option<String>,
        cancel: &AtomicBool,
    ) -> Result<Value> {
        match call.name.as_str() {
            AGENT_TOOL => self.delegate(call, arguments, model, session, cancel),
            LEGACY_PROPOSE_TOOL => self.legacy_propose(arguments, model, session, cancel),
            other => Err(anyhow!("unknown Group Agent coordination tool: {other}")),
        }
    }

    fn delegate(
        &self,
        call: &ToolCall,
        arguments: &Map<String, Value>,
        model: &str,
        session: Option<String>,
        cancel: &AtomicBool,
    ) -> Result<Value> {
        let request = commands::parse_spawn(arguments)?;
        let launch = self.lock_prestarted().remove(&call.id);
        let (_, task_id) = match launch {
            Some(launched) => launched.map_err(|error| anyhow!(error))?,
            None => self.runtime.spawn(request, model, session)?,
        };
        let task = self.runtime.wait(task_id, cancel)?;
        if !self.runtime.has_active_tasks() {
            self.runtime.begin_synthesis();
        }
        Ok(task_result(&task))
    }

    fn legacy_propose(
        &self,
        arguments: &Map<String, Value>,
        model: &str,
        session: Option<String>,
        cancel: &AtomicBool,
    ) -> Result<Value> {
        let launched = commands::parse_legacy_proposals(arguments)?
            .into_iter()
            .map(|request| self.runtime.spawn(request, model, session.clone()))
            .collect::<Vec<_>>();
        let findings = launched
            .into_iter()
            .map(|launch| match launch {
                Ok((_, task_id)) => match self.runtime.wait(task_id, cancel) {
                    Ok(task) => task_result(&task),
                    Err(error) => json!({"status":"failed","error":error.to_string()}),
                },
                Err(error) => json!({"status":"rejected","error":error.to_string()}),
            })
            .collect::<Vec<_>>();
        if !self.runtime.has_active_tasks() {
            self.runtime.begin_synthesis();
        }
        let admitted = findings
            .iter()
            .filter(|finding| finding["status"] != "rejected")
            .count();
        Ok(json!({"admitted": admitted, "findings": findings}))
    }

    fn lock_prestarted(&self) -> std::sync::MutexGuard<'_, HashMap<String, Launch>> {
        self.prestarted
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

fn lock_slot(
    slot: &Mutex<GroupCoordinatorSlot>,
) -> std::sync::MutexGuard<'_, GroupCoordinatorSlot> {
    slot.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn required_str<'a>(arguments: &'a Map<String, Value>, key: &str) -> Result<&'a str> {
    let value = arguments
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or_default();
    if value.is_empty() {
        bail!("{key} is required");
    }
    Ok(value)
}
```

#### `Harness/memory/local.rs`
```rust
//! CPU-native managed embeddings using pinned safetensors and tokenizer data.
//! No Python, chat-provider daemon, downloaded executable or inference network.

use super::*;
use anyhow::{Context, Result, ensure};
use candle_core::{DType, Device, Tensor};
use candle_nn::VarBuilder;
use candle_transformers::models::bert::{BertModel, Config};
use std::{
    fs::{self, File},
    sync::atomic::{AtomicBool, Ordering},
};
use tokenizers::Tokenizer;

/// One loaded encoder, with a shared installation lease. Hosts should serialize
/// requests and reuse this handle; dropping it releases weights and the lease.
pub struct LocalEmbedder {
    model: BertModel,
    tokenizer: Tokenizer,
    profile: EmbeddingProfile,
    max_tokens: usize,
    _lease: File,
}

impl LocalEmbedder {
    pub fn load(models: &ManagedModels, model_id: &str, profile_id: String) -> Result<Self> {
        let manifest = models.manifest(model_id)?;
        let lease = models.read_lease(model_id)?;
        let directory = models.directory(model_id)?;
        let config: Config = serde_json::from_slice(&fs::read(directory.join("config.json"))?)?;
        let tokenizer = Tokenizer::from_file(directory.join("tokenizer.json"))
            .map_err(|e| anyhow::anyhow!("tokenizer: {e}"))?;
        let tokenizer = prepare_tokenizer(tokenizer)?;
        let device = Device::Cpu;
        let weights = fs::read(directory.join("model.safetensors"))?;
        let variables = VarBuilder::from_buffered_safetensors(weights, DType::F32, &device)?;
        let model = BertModel::load(variables, &config)?;
        let profile = EmbeddingProfile {
            id: profile_id,
            execution: EmbeddingExecution::ManagedLocal,
            model: manifest.repository.into(),
            source: format!("{}@{}", manifest.repository, manifest.revision),
            resolved_model: manifest.revision.into(),
            dimensions: manifest.dimensions,
            preprocessing_revision: format!(
                "{}:{}:tokens{}:unpadded:leaves240o24:v1",
                manifest.runtime, manifest.pooling, manifest.max_tokens
            ),
        };
        profile.fingerprint()?;
        Ok(Self {
            model,
            tokenizer,
            profile,
            max_tokens: manifest.max_tokens,
            _lease: lease,
        })
    }

    pub fn profile(&self) -> &EmbeddingProfile {
        &self.profile
    }

    /// Reject oversized inputs instead of silently truncating the tail. Call
    /// `chunks` before indexing long documents. Query/document formatting is
    /// identical for this particular encoder and is pinned in its fingerprint.
    pub fn embed(&self, input: &[String], cancel: &AtomicBool) -> Result<Vec<Vec<f32>>> {
        ensure!(
            !input.is_empty() && input.len() <= 64,
            "invalid embedding batch size"
        );
        let mut vectors = Vec::new();
        for text in input {
            ensure!(!cancel.load(Ordering::Acquire), "cancelled");
            ensure!(
                !text.trim().is_empty() && text.len() <= 128 * 1024,
                "invalid embedding input"
            );
            let tokens = self
                .tokenizer
                .encode(text.as_str(), true)
                .map_err(|e| anyhow::anyhow!("tokenizer: {e}"))?;
            ensure!(
                tokens.len() <= self.max_tokens,
                "embedding_input_too_long: split into model-aware chunks"
            );
            let token_ids = Tensor::new(tokens.get_ids(), &Device::Cpu)?.unsqueeze(0)?;
            let type_ids = token_ids.zeros_like()?;
            let embeddings = self.model.forward(&token_ids, &type_ids, None)?;
            let pooled = (embeddings.sum(1)? / tokens.len() as f64)?;
            let mut vector = pooled.squeeze(0)?.to_vec1::<f32>()?;
            let norm = vector
                .iter()
                .map(|v| f64::from(*v).powi(2))
                .sum::<f64>()
                .sqrt();
            ensure!(norm > 0.0 && norm.is_finite(), "invalid embedding norm");
            for value in &mut vector {
                *value = (f64::from(*value) / norm) as f32;
            }
            vectors.push(vector);
        }
        validate_vectors(&vectors, input.len(), self.profile.dimensions)?;
        Ok(vectors)
    }

    /// Stable byte ranges with token overlap, leaving room for special tokens.
    pub fn chunks(&self, text: &str) -> Result<Vec<Chunk>> {
        ensure!(text.len() <= 128 * 1024, "input exceeds 128 KiB");
        let tokens = self
            .tokenizer
            .encode(text, false)
            .map_err(|e| anyhow::anyhow!("tokenizer: {e}"))?;
        let offsets = tokens.get_offsets();
        let capacity = self.max_tokens - 16;
        let mut start = 0;
        let mut chunks = Vec::new();
        while start < offsets.len() {
            let end = (start + capacity).min(offsets.len());
            let byte_start = if start == 0 { 0 } else { offsets[start].0 };
            let byte_end = if end == offsets.len() {
                text.len()
            } else {
                offsets[end].0
            };
            let content = text
                .get(byte_start..byte_end)
                .context("invalid tokenizer source span")?;
            chunks.push(Chunk {
                start: byte_start,
                end: byte_end,
                text: content.into(),
            });
            if end == offsets.len() {
                break;
            }
            start = end.saturating_sub(24);
        }
        Ok(chunks)
    }
}

fn prepare_tokenizer(mut tokenizer: Tokenizer) -> Result<Tokenizer> {
    // The published tokenizer enables fixed padding/truncation. We run one
    // unpadded sequence and reject overflow ourselves; do not pool padding or
    // silently discard long text before checking its token count.
    tokenizer.with_padding(None);
    tokenizer
        .with_truncation(None)
        .map_err(|e| anyhow::anyhow!("tokenizer: {e}"))?;
    Ok(tokenizer)
}
```

#### `Harness/memory/management.rs`
```rust
//! Local-user management controller, separate from model tools and Remote
//! replay. Hosts render this state; canonical policy remains in MemoryStore.

use super::*;
use anyhow::{Context, Result, ensure};
use std::{
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
};

#[derive(Debug, Clone)]
pub enum MemoryTask {
    PrepareLocal { model: String, profile: String },
    ProbeCloud { model: String, profile: String },
    IndexLocal { profile: String },
    RemoveLocal { model: String },
    Reconcile,
}

pub struct LocalMemoryManager {
    directory: PathBuf,
    workspace: PathBuf,
    access: MemoryAccess,
    pub settings: MemorySettings,
    pub profiles: Vec<EmbeddingProfile>,
    pub page: MemoryPage,
    pub filter: MemoryFilter,
    pub status: String,
    pub busy: bool,
    cancel: Arc<AtomicBool>,
    updates: Option<mpsc::Receiver<Result<String, String>>>,
}

impl LocalMemoryManager {
    /// Construct only for an authorized LOCAL user surface. Never serialize the
    /// controller or put its records into a conversation or Remote state.
    pub fn open(directory: PathBuf, workspace: PathBuf) -> Result<Self> {
        let access =
            MemoryAccess::local_management(crate::session_store::ensure_workspace_id(&workspace)?)?;
        let mut manager = Self {
            directory,
            workspace,
            access,
            settings: Default::default(),
            profiles: vec![],
            page: MemoryPage {
                records: vec![],
                next_cursor: None,
            },
            filter: MemoryFilter {
                limit: 50,
                ..Default::default()
            },
            status: String::new(),
            busy: false,
            cancel: Arc::new(AtomicBool::new(false)),
            updates: None,
        };
        manager.refresh()?;
        Ok(manager)
    }
    fn store(&self) -> Result<MemoryStore> {
        MemoryStore::open(&self.directory.join("memory"))
    }
    pub fn refresh(&mut self) -> Result<()> {
        let store = self.store()?;
        self.settings = store.settings(&self.access.workspace_id)?;
        self.profiles = store.profiles()?;
        self.page = store.list(&self.access, &self.filter)?;
        Ok(())
    }
    pub fn toggle_enabled(&mut self, kind: MemoryKind) -> Result<()> {
        // Use the displayed revision. Never silently retry a stale toggle.
        let mut next = self.settings.clone();
        let setting = match kind {
            MemoryKind::Explicit => &mut next.explicit,
            MemoryKind::WholeSession => &mut next.whole_session,
        };
        setting.enabled = !setting.enabled;
        self.store()?.update_settings(&self.access, next)?;
        self.refresh()
    }
    pub fn cycle_shared_profile(&mut self, kind: MemoryKind) -> Result<()> {
        ensure!(
            !self.profiles.is_empty(),
            "Prepare or validate an embedding profile first"
        );
        let mut next = self.settings.clone();
        let setting = match kind {
            MemoryKind::Explicit => &mut next.explicit,
            MemoryKind::WholeSession => &mut next.whole_session,
        };
        let index = setting
            .shared_profile_id
            .as_ref()
            .and_then(|id| self.profiles.iter().position(|p| &p.id == id))
            .map_or(0, |i| (i + 1) % self.profiles.len());
        setting.shared_profile_id = Some(self.profiles[index].id.clone());
        self.store()?.update_settings(&self.access, next)?;
        self.refresh()
    }
    pub fn save(&mut self, existing: Option<&MemoryRecord>, text: String) -> Result<()> {
        let mut store = self.store()?;
        if let Some(record) = existing {
            store.edit(
                &self.access,
                &record.id,
                record.revision,
                text,
                record.tags.clone(),
            )?;
        } else {
            store.save(
                &self.access,
                SaveMemory {
                    kind: MemoryKind::Explicit,
                    scope: MemoryScope::Workspace(self.access.workspace_id.clone()),
                    privacy: Privacy::Shared,
                    text,
                    tags: vec![],
                    source: None,
                },
            )?;
        }
        self.refresh()
    }
    pub fn delete(&mut self, targets: &[(String, u64)]) -> Result<()> {
        self.store()?.delete_many(&self.access, targets)?;
        self.refresh()
    }
    pub fn privacy(
        &mut self,
        record: &MemoryRecord,
        privacy: Privacy,
        confirmed: bool,
    ) -> Result<()> {
        self.store()?.set_privacy(
            &self.access,
            &record.id,
            record.revision,
            privacy,
            confirmed,
        )?;
        self.refresh()
    }
    pub fn cancel_task(&self) {
        self.cancel.store(true, Ordering::Release);
    }
    pub fn poll(&mut self) {
        let update = self.updates.as_ref().map(mpsc::Receiver::try_recv);
        match update {
            Some(Ok(result)) => {
                self.status = result.unwrap_or_else(|error| format!("Failed: {error}"));
                self.busy = false;
                self.updates = None;
                if let Err(error) = self.refresh() {
                    self.status = format!("Refresh failed: {error}");
                }
            }
            Some(Err(mpsc::TryRecvError::Disconnected)) => {
                self.status = "Task interrupted".into();
                self.busy = false;
                self.updates = None;
            }
            _ => {}
        }
    }
    /// Caller obtains explicit download/cloud/removal consent before invoking.
    /// This task never runs in the renderer or on the input thread.
    pub fn start_task(&mut self, task: MemoryTask) -> Result<()> {
        ensure!(!self.busy, "A memory task is already running");
        self.cancel = Arc::new(AtomicBool::new(false));
        let cancel = self.cancel.clone();
        let directory = self.directory.clone();
        let workspace = self.workspace.clone();
        let access = self.access.clone();
        let (tx, rx) = mpsc::channel();
        thread::Builder::new()
            .name("memory-management".into())
            .spawn(move || {
                let result = run_task(task, &directory, &workspace, &access, &cancel)
                    .map_err(|error| error.to_string());
                let _ = tx.send(result);
            })?;
        self.updates = Some(rx);
        self.busy = true;
        self.status = "Working… (Esc closes and cancels)".into();
        Ok(())
    }
}

impl Drop for LocalMemoryManager {
    fn drop(&mut self) {
        self.cancel_task();
    }
}

fn run_task(
    task: MemoryTask,
    directory: &std::path::Path,
    workspace: &std::path::Path,
    access: &MemoryAccess,
    cancel: &AtomicBool,
) -> Result<String> {
    let models = ManagedModels::new(directory.join("memory-models"));
    let mut store = MemoryStore::open(&directory.join("memory"))?;
    match task {
        MemoryTask::PrepareLocal { model, profile } => {
            models.install(&model, cancel, &mut |_, _, _| {})?;
            ensure!(!cancel.load(Ordering::Acquire), "cancelled");
            let encoder = LocalEmbedder::load(&models, &model, profile)?;
            let vectors = encoder.embed(
                &[
                    "A puppy plays with a dog.".into(),
                    "A dog and puppy are playing.".into(),
                    "Database transaction durability.".into(),
                ],
                cancel,
            )?;
            let cosine = |a: usize, b: usize| {
                vectors[a]
                    .iter()
                    .zip(&vectors[b])
                    .map(|(x, y)| f64::from(*x) * f64::from(*y))
                    .sum::<f64>()
            };
            ensure!(cosine(0, 1) > cosine(0, 2), "retrieval validation failed");
            store.register_profile(access, encoder.profile())?;
            Ok(format!(
                "Ready: {} · {} dimensions · offline CPU",
                encoder.profile().id,
                encoder.profile().dimensions
            ))
        }
        MemoryTask::ProbeCloud { model, profile } => {
            ensure!(!cancel.load(Ordering::Acquire), "cancelled");
            let bridge = crate::core::BridgeClient::start_for_workspace(workspace)?;
            let profile = probe_cloud_profile(&bridge, profile, model, cancel)?;
            store.register_profile(access, &profile)?;
            Ok(format!(
                "Validated {} (fixture only; cloud memory dispatch remains gated)",
                profile.id
            ))
        }
        MemoryTask::RemoveLocal { model } => {
            ensure!(!cancel.load(Ordering::Acquire), "cancelled");
            models.remove(&model)?;
            Ok("Model removed; canonical memories preserved".into())
        }
        MemoryTask::IndexLocal { profile } => {
            let profile = store
                .profiles()?
                .into_iter()
                .find(|p| p.id == profile && p.execution == EmbeddingExecution::ManagedLocal)
                .context("Choose a validated managed-local profile first")?;
            let model = local_model_catalog()
                .iter()
                .find(|m| m.repository == profile.model && m.revision == profile.resolved_model)
                .context("Unsupported managed model")?;
            let encoder = LocalEmbedder::load(&models, model.id, profile.id.clone())?;
            ensure!(encoder.profile() == &profile, "encoder fingerprint changed");
            let mut filter = MemoryFilter {
                limit: 100,
                ..Default::default()
            };
            let mut indexed = 0;
            let mut blocked = 0;
            loop {
                let page = store.list(access, &filter)?;
                for record in page.records {
                    ensure!(!cancel.load(Ordering::Acquire), "cancelled");
                    let result = (|| -> Result<()> {
                        let chunks = encoder.chunks(&record.text)?;
                        let mut leaves = vec![];
                        for batch in chunks.chunks(64) {
                            let inputs = batch
                                .iter()
                                .map(|chunk| chunk.text.clone())
                                .collect::<Vec<_>>();
                            leaves
                                .extend(batch.iter().cloned().zip(encoder.embed(&inputs, cancel)?));
                        }
                        store.put_vectors(access, &record.id, record.revision, &profile, leaves)
                    })();
                    if result.is_ok() {
                        indexed += 1;
                    } else {
                        blocked += 1;
                    }
                }
                filter.after = page.next_cursor;
                if filter.after.is_none() {
                    break;
                }
            }
            Ok(format!(
                "Indexed {indexed}; blocked/stale {blocked}. Text preserved. Explicit agent search uses assigned local profiles; automatic recall stays lexical."
            ))
        }
        MemoryTask::Reconcile => {
            let captured = store.reconcile_workspace(
                &crate::session_store::SessionStore::new(directory),
                workspace,
                cancel,
            )?;
            Ok(format!(
                "Captured {captured} eligible source chunks; no historical backfill"
            ))
        }
    }
}
```

#### `Harness/agents/mod.rs`
```rust
//! Process-wide runtime agent state, independent of providers and frontends.
//! Identity is per coordinator, not per model attempt or conversation message.
/// Agent-owned intents.
pub mod actions;
pub(crate) mod group;
mod handle;
pub(crate) mod member;
mod registry;
pub(crate) mod runtime;
mod state;
mod supervisor;
pub(crate) mod task;

pub use registry::{AgentRegistry, RunGuard, global};
pub use state::{AgentDecision, AgentId, AgentState, AgentStatus};

pub(crate) use handle::AgentGroupHandle;
pub(crate) use supervisor::AgentGroupSupervisor;
```

#### `Harness/agents/group/mod.rs`
```rust
//! Agent Group: the live set of delegated members, their tasks, and the
//! workspace write policy that governs them.
//!
//! Ownership: `agents::AgentGroupSupervisor` owns the `AgentGroupRuntime`;
//! tools reach it only through `agents::AgentGroupHandle`.

pub(crate) mod commands;
pub(crate) mod control_commands;
mod policy;
mod runtime;
mod scheduler;
mod snapshot;
mod state;
mod worker;
mod workspace;
```

#### `Harness/agents/member/mod.rs`
```rust
//! Group member identity: roles, capabilities, role-specific prompting, and
//! the runner that executes a member's work. Members are workers; the work
//! they perform lives in `agents::task`.

mod model;
mod prompt;
mod runtime;

pub(crate) use model::{AgentMember, AgentRole, MemberStatus};
pub(crate) use prompt::{worker_prompt, worker_reasoning_level};
pub(crate) use runtime::{
    CoordinatorLauncher, MemberLauncher, MemberProgress, MemberRunner, MemberSpec, RunOutcome,
    RunReport,
};
```

#### `Harness/agents/runtime/mod.rs`
```rust
//! Execution resources shared by primary and delegated agents: coordinator
//! construction and run-keyed cancellation ownership.

mod factory;
mod run_manager;

pub(crate) use factory::AgentRuntimeFactory;
pub(crate) use run_manager::RunManager;
```

#### `Harness/agents/task/mod.rs`
```rust
//! Delegated work units, independent of the members that execute them.

mod model;

pub(crate) use model::{AgentTask, AgentTaskId, AgentTaskStatus, SpawnRequest};
```

#### `Harness/memory/mod.rs`
```rust
//! Native memory persistence and policy. Model access is shared-only until
//! protected context provenance is enforced across every generation path.

mod capture;
mod chunking;
mod cloud;
mod embedding;
mod local;
mod management;
mod model_install;
mod retrieval;
mod store;
mod types;

pub use chunking::{Chunk, chunk_text};
pub use cloud::probe_cloud_profile;
pub use embedding::{EmbeddingBatch, EmbeddingExecution, EmbeddingProfile, validate_vectors};
pub use local::LocalEmbedder;
pub use management::{LocalMemoryManager, MemoryTask};
pub use model_install::{
    LocalModelManifest, ManagedModels, ModelArtifact, ModelInstallStatus, local_model_catalog,
};
pub use retrieval::MemoryHit;
pub use store::MemoryStore;
pub use types::*;
```

#### `Harness/agents/member/model.rs`
```rust
//! Member identity and roles, plus the tool capabilities each role is denied.
//!
//! `AgentMember` is identity only; live execution resources (the coordinator
//! and its cancellation) are owned by the member's worker thread.

use anyhow::{Result, bail};
use serde::{Deserialize, Serialize};

use crate::agents::{AgentId, task::AgentTaskId};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum MemberStatus {
    /// Has a run in progress or queued messages.
    Running,
    /// Alive with its context intact, waiting for a message.
    Idle,
    /// Retired; its context is gone and it cannot be messaged.
    Stopped,
}

impl MemberStatus {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::Idle => "idle",
            Self::Stopped => "stopped",
        }
    }
}

/// A group member. Its `id` is the process-wide registry identity.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct AgentMember {
    pub id: AgentId,
    pub description: String,
    pub role: AgentRole,
    pub model: String,
    /// Execution lineage (the primary agent that spawned this member).
    #[serde(rename = "parent")]
    pub spawned_by: Option<AgentId>,
    pub status: MemberStatus,
    #[serde(default)]
    pub activity_state: String,
    pub current_task: Option<AgentTaskId>,
    /// RFC 3339 launch time.
    pub started_at: String,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum AgentRole {
    Researcher,
    Implementer,
    Verifier,
}

impl AgentRole {
    pub(crate) fn parse(value: &str) -> Result<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "researcher" | "research" => Ok(Self::Researcher),
            "implementer" | "implementation" | "writer" => Ok(Self::Implementer),
            "verifier" | "verification" | "verify" => Ok(Self::Verifier),
            other => bail!("unknown agent role: {other}"),
        }
    }

    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Researcher => "researcher",
            Self::Implementer => "implementer",
            Self::Verifier => "verifier",
        }
    }

    /// Whether this role mutates the workspace and is subject to write policy.
    pub(crate) fn writes_workspace(self) -> bool {
        self == Self::Implementer
    }

    pub(crate) fn disabled_capabilities(self) -> Vec<String> {
        match self {
            Self::Researcher => vec!["builtin:computer-use".into()],
            Self::Implementer => Vec::new(),
            Self::Verifier => vec!["builtin:computer-use".into()],
        }
    }
}
```

#### `Harness/agents/task/model.rs`
```rust
//! Task identity, lifecycle states, and requested (not yet admitted) work.
//!
//! A task is one unit of work: a member's initial prompt or a later message
//! to it. The member that performs it is referenced only through `assignee`,
//! so task and member lifetimes stay independent.

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::{
    agents::{AgentId, member::AgentRole},
    core::Usage,
};

pub(crate) type AgentTaskId = Uuid;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum AgentTaskStatus {
    Pending,
    Running,
    Reported,
    NeedsVerification,
    Verified,
    Done,
    Failed,
    Cancelled,
}

impl AgentTaskStatus {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Running => "running",
            Self::Reported => "reported",
            Self::NeedsVerification => "needs_verification",
            Self::Verified => "verified",
            Self::Done => "done",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
        }
    }

    /// Admitted work that is queued or executing.
    pub(crate) fn is_active(self) -> bool {
        matches!(self, Self::Pending | Self::Running)
    }
}

/// A request to launch a new member, before admission.
#[derive(Debug, Clone)]
pub(crate) struct SpawnRequest {
    pub role: AgentRole,
    pub description: String,
    pub prompt: String,
    /// Background work is announced through a notification instead of
    /// being awaited by the caller.
    pub background: bool,
}

/// Admitted work owned by an Agent Group.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct AgentTask {
    pub id: AgentTaskId,
    pub assignee: AgentId,
    pub role: AgentRole,
    pub description: String,
    pub status: AgentTaskStatus,
    pub background: bool,
    pub outcome: Option<String>,
    pub summary: Option<String>,
    pub usage: Usage,
}

impl AgentTask {
    pub(crate) fn queued(
        assignee: AgentId,
        role: AgentRole,
        description: impl Into<String>,
        background: bool,
    ) -> Self {
        Self {
            id: AgentTaskId::new_v4(),
            assignee,
            role,
            description: description.into(),
            status: AgentTaskStatus::Pending,
            background,
            outcome: None,
            summary: None,
            usage: Usage::default(),
        }
    }
}
```

#### `Harness/memory/model_install.rs`
```rust
//! Pinned, checksum-verified local embedding artifacts. Downloads are explicit,
//! bounded, resumable and independent of any chat-provider daemon.

use crate::platform::{set_private_directory, set_private_file, sync_directory};
use anyhow::{Context, Result, ensure};
use fs2::FileExt;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

#[derive(Debug, Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelArtifact {
    pub name: &'static str,
    pub size: u64,
    pub sha256: &'static str,
}

#[derive(Debug, Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalModelManifest {
    pub id: &'static str,
    pub repository: &'static str,
    pub revision: &'static str,
    pub license: &'static str,
    pub dimensions: usize,
    pub max_tokens: usize,
    pub runtime: &'static str,
    pub pooling: &'static str,
    pub artifacts: &'static [ModelArtifact],
}

const MINILM: LocalModelManifest = LocalModelManifest {
    id: "minilm-l6-v2",
    repository: "sentence-transformers/all-MiniLM-L6-v2",
    revision: "1110a243fdf4706b3f48f1d95db1a4f5529b4d41",
    license: "Apache-2.0",
    dimensions: 384,
    max_tokens: 256,
    runtime: "candle-cpu-0.9.2",
    pooling: "mean-l2",
    artifacts: &[
        ModelArtifact {
            name: "config.json",
            size: 612,
            sha256: "953f9c0d463486b10a6871cc2fd59f223b2c70184f49815e7efbcab5d8908b41",
        },
        ModelArtifact {
            name: "tokenizer.json",
            size: 466247,
            sha256: "be50c3628f2bf5bb5e3a7f17b1f74611b2561a3a27eeab05e5aa30f411572037",
        },
        ModelArtifact {
            name: "model.safetensors",
            size: 90868376,
            sha256: "53aa51172d142c89d9012cce15ae4d6cc0ca6895895114379cacb4fab128d9db",
        },
    ],
};

pub fn local_model_catalog() -> &'static [LocalModelManifest] {
    &[MINILM]
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelInstallStatus {
    pub model_id: String,
    pub state: String,
    pub verified_bytes: u64,
    pub total_bytes: u64,
}

/// One user-level artifact registry. Native execution is shipped with Yeet;
/// no package install, downloaded executable or model repository code is run.
pub struct ManagedModels {
    root: PathBuf,
}

impl ManagedModels {
    pub fn new(root: PathBuf) -> Self {
        Self { root }
    }

    pub fn manifest(&self, id: &str) -> Result<&'static LocalModelManifest> {
        local_model_catalog()
            .iter()
            .find(|m| m.id == id)
            .context("unsupported local embedding model")
    }

    pub fn directory(&self, id: &str) -> Result<PathBuf> {
        let manifest = self.manifest(id)?;
        Ok(self
            .root
            .join(format!("{}-{}", manifest.id, manifest.revision)))
    }

    pub fn status(&self, id: &str) -> Result<ModelInstallStatus> {
        let manifest = self.manifest(id)?;
        let directory = self.directory(id)?;
        let total_bytes = manifest.artifacts.iter().map(|a| a.size).sum();
        let verified_bytes = manifest
            .artifacts
            .iter()
            .filter(|a| verify(&directory.join(a.name), a).unwrap_or(false))
            .map(|a| a.size)
            .sum();
        let state = if verified_bytes == total_bytes {
            "artifacts-verified"
        } else if manifest.artifacts.iter().any(|a| {
            directory.join(a.name).exists() || directory.join(format!("{}.part", a.name)).exists()
        }) {
            "incomplete"
        } else {
            "not-installed"
        };
        Ok(ModelInstallStatus {
            model_id: id.into(),
            state: state.into(),
            verified_bytes,
            total_bytes,
        })
    }

    /// Caller obtains download approval before invoking this method. Cancellation
    /// retains partial files for a later explicit retry; no automatic fallback.
    pub fn install(
        &self,
        id: &str,
        cancel: &AtomicBool,
        progress: &mut dyn FnMut(&str, u64, u64),
    ) -> Result<ModelInstallStatus> {
        let manifest = self.manifest(id)?;
        let directory = self.directory(id)?;
        fs::create_dir_all(&directory)?;
        set_private_directory(&self.root)?;
        set_private_directory(&directory)?;
        let _lock = lock(&directory)?;
        let needed: u64 = manifest
            .artifacts
            .iter()
            .filter(|a| !verify(&directory.join(a.name), a).unwrap_or(false))
            .map(|a| a.size)
            .sum();
        ensure!(
            fs2::available_space(&directory)? > needed + 32 * 1024 * 1024,
            "insufficient disk space for embedding model"
        );
        let agent = ureq::AgentBuilder::new()
            .timeout(Duration::from_secs(60))
            .build();
        for artifact in manifest.artifacts {
            ensure!(!cancel.load(Ordering::Acquire), "cancelled");
            let destination = directory.join(artifact.name);
            if verify(&destination, artifact)? {
                progress(artifact.name, artifact.size, artifact.size);
                continue;
            }
            let partial = directory.join(format!("{}.part", artifact.name));
            let offset = fs::metadata(&partial).map(|m| m.len()).unwrap_or(0);
            if offset >= artifact.size {
                fs::remove_file(&partial)?;
            }
            let offset = fs::metadata(&partial).map(|m| m.len()).unwrap_or(0);
            let url = format!(
                "https://huggingface.co/{}/resolve/{}/{}",
                manifest.repository, manifest.revision, artifact.name
            );
            let mut request = agent.get(&url);
            if offset > 0 {
                request = request.set("Range", &format!("bytes={offset}-"));
            }
            let response = request
                .call()
                .context("download local embedding artifact")?;
            let resume = response.status() == 206 && offset > 0;
            if resume {
                let prefix = format!("bytes {offset}-");
                ensure!(
                    response
                        .header("Content-Range")
                        .is_some_and(|v| v.starts_with(&prefix)),
                    "invalid download range"
                );
            }
            let mut file = OpenOptions::new()
                .create(true)
                .write(true)
                .truncate(!resume)
                .append(resume)
                .open(&partial)?;
            set_private_file(&partial)?;
            let mut received = if resume { offset } else { 0 };
            let mut reader = response.into_reader();
            let mut buffer = [0u8; 64 * 1024];
            loop {
                ensure!(!cancel.load(Ordering::Acquire), "cancelled");
                let count = reader.read(&mut buffer)?;
                if count == 0 {
                    break;
                }
                received += count as u64;
                ensure!(received <= artifact.size, "artifact exceeds declared size");
                file.write_all(&buffer[..count])?;
                progress(artifact.name, received, artifact.size);
            }
            file.sync_all()?;
            drop(file);
            if !verify(&partial, artifact)? {
                fs::remove_file(&partial)?;
                anyhow::bail!("artifact verification failed: {}", artifact.name);
            }
            crate::platform::replace_file(&partial, &destination)?;
            sync_directory(&directory)?;
        }
        self.status(id)
    }

    /// File lock excludes active native readers/installs. If in use, report a
    /// retryable error rather than deleting weights beneath a loaded encoder.
    pub fn remove(&self, id: &str) -> Result<()> {
        let directory = self.directory(id)?;
        if !directory.exists() {
            return Ok(());
        }
        let _lock = lock(&directory)?;
        for artifact in self.manifest(id)?.artifacts {
            for path in [
                directory.join(artifact.name),
                directory.join(format!("{}.part", artifact.name)),
            ] {
                if path.exists() {
                    fs::remove_file(path)?;
                }
            }
        }
        sync_directory(&directory)?;
        Ok(())
    }

    pub(super) fn read_lease(&self, id: &str) -> Result<File> {
        let directory = self.directory(id)?;
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(directory.join(".lock"))?;
        FileExt::try_lock_shared(&file).context("embedding model is being installed or removed")?;
        ensure!(
            self.status(id)?.state == "artifacts-verified",
            "local model is not installed or verification failed"
        );
        Ok(file)
    }
}

fn lock(directory: &Path) -> Result<File> {
    let path = directory.join(".lock");
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(&path)?;
    set_private_file(&path)?;
    file.try_lock_exclusive()
        .context("local embedding model is in use")?;
    Ok(file)
}

fn verify(path: &Path, artifact: &ModelArtifact) -> Result<bool> {
    if !path.exists() {
        return Ok(false);
    }
    let metadata = fs::symlink_metadata(path)?;
    ensure!(
        metadata.is_file() && !metadata.file_type().is_symlink(),
        "invalid model artifact path"
    );
    if metadata.len() != artifact.size {
        return Ok(false);
    }
    let mut file = File::open(path)?;
    let mut hash = Sha256::new();
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let count = file.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        hash.update(&buffer[..count]);
    }
    Ok(format!("{:x}", hash.finalize()) == artifact.sha256)
}
```

#### `Harness/agents/group/policy.rs`
```rust
//! User-configurable Agent Group behavior policy.

use crate::model::AgentGroupSettings;

use super::WritePolicy;

#[derive(Debug, Clone)]
pub(crate) struct AgentGroupPolicy {
    pub write_policy: WritePolicy,
    pub auto_deploy: bool,
}

impl Default for AgentGroupPolicy {
    fn default() -> Self {
        Self::from(&AgentGroupSettings::default())
    }
}

impl From<&AgentGroupSettings> for AgentGroupPolicy {
    fn from(settings: &AgentGroupSettings) -> Self {
        Self {
            write_policy: if settings.write_policy == "primary_only" {
                WritePolicy::PrimaryOnly
            } else {
                WritePolicy::SingleWriter
            },
            auto_deploy: settings.auto_deploy,
        }
    }
}

impl AgentGroupPolicy {
    /// Main-Agent group guidance, or `None` when delegation is off.
    pub(crate) fn group_guidance(&self) -> Option<String> {
        self.auto_deploy.then(|| {
            "Delegate independent or parallelizable work to Group Agents when doing so improves the result.".into()
        })
    }
}
```

#### `Harness/agents/member/prompt.rs`
```rust
//! Prompt and reasoning defaults for delegated worker members.

use super::AgentRole;

pub(crate) fn worker_prompt(role: AgentRole, objective: &str) -> String {
    format!(
        "Role: {} worker. Complete this bounded delegated task and return concise findings with concrete evidence for the primary agent.\n\nTask:\n{}",
        role.as_str(),
        objective.trim()
    )
}

pub(crate) fn worker_reasoning_level(model: &str) -> &'static str {
    let lower = model.to_ascii_lowercase();
    if lower.contains("luna") {
        "low"
    } else {
        "medium"
    }
}
```

#### `Harness/agents/registry.rs`
```rust
use super::{AgentDecision, AgentId, AgentState, AgentStatus};
use anyhow::{Result, anyhow, bail};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, OnceLock, RwLock},
};

/// Cloneable shared service. No callbacks, provider calls or UI work happen under its lock.
#[derive(Clone, Default)]
pub struct AgentRegistry {
    states: Arc<RwLock<HashMap<AgentId, AgentState>>>,
}

/// The production registry; isolated registries can be injected in tests or embedded hosts.
pub fn global() -> &'static AgentRegistry {
    static REGISTRY: OnceLock<AgentRegistry> = OnceLock::new();
    REGISTRY.get_or_init(AgentRegistry::default)
}

impl AgentRegistry {
    pub fn register(
        &self,
        name: impl Into<String>,
        model: impl Into<String>,
        workspace: impl Into<PathBuf>,
        spawned_by: Option<AgentId>,
    ) -> Result<AgentId> {
        let mut states = self
            .states
            .write()
            .map_err(|_| anyhow!("agent registry lock poisoned"))?;
        if let Some(originator) = spawned_by
            && !states.contains_key(&originator)
        {
            bail!("unknown spawning agent: {originator}");
        }
        let id = AgentId::new_v4();
        states.insert(
            id,
            AgentState {
                id,
                name: name.into(),
                model: model.into(),
                workspace: workspace.into(),
                decisions: Vec::new(),
                coworkers: Vec::new(),
                spawned_by,
                status: AgentStatus::Idle,
            },
        );
        Ok(id)
    }

    pub fn get(&self, id: AgentId) -> Result<AgentState> {
        self.states
            .read()
            .map_err(|_| anyhow!("agent registry lock poisoned"))?
            .get(&id)
            .cloned()
            .ok_or_else(|| anyhow!("unknown agent: {id}"))
    }

    pub fn snapshots(&self) -> Result<Vec<AgentState>> {
        let mut snapshots: Vec<_> = self
            .states
            .read()
            .map_err(|_| anyhow!("agent registry lock poisoned"))?
            .values()
            .cloned()
            .collect();
        snapshots.sort_by_key(|state| state.id);
        Ok(snapshots)
    }

    pub fn record_decision(&self, id: AgentId, decision: AgentDecision) -> Result<()> {
        let mut states = self
            .states
            .write()
            .map_err(|_| anyhow!("agent registry lock poisoned"))?;
        states
            .get_mut(&id)
            .ok_or_else(|| anyhow!("unknown agent: {id}"))?
            .decisions
            .push(decision);
        Ok(())
    }

    /// Coworker relationships are symmetric and cannot refer to missing agents.
    pub fn connect(&self, first: AgentId, second: AgentId) -> Result<()> {
        let mut states = self
            .states
            .write()
            .map_err(|_| anyhow!("agent registry lock poisoned"))?;
        if first == second {
            bail!("an agent cannot be its own coworker");
        }
        if !states.contains_key(&first) || !states.contains_key(&second) {
            bail!("unknown coworker agent");
        }
        for (id, coworker) in [(first, second), (second, first)] {
            let state = states.get_mut(&id).expect("validated agent");
            if !state.coworkers.contains(&coworker) {
                state.coworkers.push(coworker);
            }
        }
        Ok(())
    }

    pub fn begin_run(
        &self,
        id: AgentId,
        model: impl Into<String>,
        workspace: impl Into<PathBuf>,
    ) -> Result<RunGuard> {
        let mut states = self
            .states
            .write()
            .map_err(|_| anyhow!("agent registry lock poisoned"))?;
        let state = states
            .get_mut(&id)
            .ok_or_else(|| anyhow!("unknown agent: {id}"))?;
        if state.status == AgentStatus::Running {
            bail!("agent is already running: {id}");
        }
        state.model = model.into();
        state.workspace = workspace.into();
        state.status = AgentStatus::Running;
        Ok(RunGuard {
            registry: self.clone(),
            id,
        })
    }

    /// Unregister idle agents and remove stale relationship references.
    pub fn unregister(&self, id: AgentId) -> Result<()> {
        let mut states = self
            .states
            .write()
            .map_err(|_| anyhow!("agent registry lock poisoned"))?;
        if states
            .get(&id)
            .is_some_and(|state| state.status == AgentStatus::Running)
        {
            bail!("cannot unregister a running agent");
        }
        states.remove(&id);
        for state in states.values_mut() {
            state.coworkers.retain(|coworker| *coworker != id);
            if state.spawned_by == Some(id) {
                state.spawned_by = None;
            }
        }
        Ok(())
    }
}

/// Restores idle on success, error, cancellation or unwind.
pub struct RunGuard {
    registry: AgentRegistry,
    id: AgentId,
}

impl Drop for RunGuard {
    fn drop(&mut self) {
        if let Ok(mut states) = self.registry.states.write()
            && let Some(state) = states.get_mut(&self.id)
        {
            state.status = AgentStatus::Idle;
        }
    }
}
```

#### `Harness/memory/retrieval.rs`
```rust
//! Encoder-specific vector storage and bounded hybrid retrieval. No network
//! access: callers must authorize inputs before asking an embedding backend.

use super::{
    store::{authorize_kind, find_record},
    *,
};
use anyhow::{Result, ensure};
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde::Serialize;
use std::collections::BTreeMap;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MemoryHit {
    pub record: MemoryRecord,
    pub rank_score: f64,
}

impl MemoryStore {
    /// Profiles are immutable encoder definitions. Install/register a new ID
    /// for a different fingerprint instead of overwriting a live vector space.
    pub fn register_profile(
        &mut self,
        access: &MemoryAccess,
        profile: &EmbeddingProfile,
    ) -> Result<()> {
        ensure!(access.management, "management authorization required");
        profile.fingerprint()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let old: Option<String> = tx
            .query_row(
                "SELECT body FROM profiles WHERE id=?1",
                [&profile.id],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(old) = old {
            let previous: EmbeddingProfile = serde_json::from_str(&old)?;
            ensure!(
                previous == *profile,
                "profile_immutable: use a new profile ID"
            );
        } else {
            tx.execute(
                "INSERT INTO profiles VALUES (?1,?2)",
                params![profile.id, serde_json::to_string(profile)?],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn profiles(&self) -> Result<Vec<EmbeddingProfile>> {
        let mut stmt = self
            .connection
            .prepare("SELECT body FROM profiles ORDER BY id")?;
        let bodies = stmt.query_map([], |r| r.get::<_, String>(0))?;
        bodies
            .map(|body| Ok(serde_json::from_str(&body?)?))
            .collect()
    }

    /// Commit only for the exact still-active revision. Edits, moves and
    /// deletions cannot be undone by a late embedding response.
    pub fn put_vector(
        &mut self,
        access: &MemoryAccess,
        id: &str,
        revision: u64,
        profile: &EmbeddingProfile,
        vector: Vec<f32>,
    ) -> Result<()> {
        let record = self.get(access, id)?;
        let chunk = Chunk {
            start: 0,
            end: record.text.len(),
            text: record.text,
        };
        self.put_vectors(access, id, revision, profile, vec![(chunk, vector)])
    }

    /// Store complete model-aware leaf coverage, not a truncated document or
    /// an average that loses the source spans needed for evidence expansion.
    pub fn put_vectors(
        &mut self,
        access: &MemoryAccess,
        id: &str,
        revision: u64,
        profile: &EmbeddingProfile,
        chunks: Vec<(Chunk, Vec<f32>)>,
    ) -> Result<()> {
        ensure!(access.management, "management authorization required");
        ensure!(
            !chunks.is_empty() && chunks.len() <= 1024,
            "invalid embedding leaf count"
        );
        let fingerprint = profile.fingerprint()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let registered: String = tx.query_row(
            "SELECT body FROM profiles WHERE id=?1",
            [&profile.id],
            |r| r.get(0),
        )?;
        ensure!(
            serde_json::from_str::<EmbeddingProfile>(&registered)? == *profile,
            "profile_mismatch"
        );
        let mut record =
            find_record(&tx, id)?.ok_or_else(|| anyhow::anyhow!("memory_not_found"))?;
        ensure!(
            access.allows(&record.scope, record.privacy),
            "memory_not_found"
        );
        ensure!(record.revision == revision, "revision_conflict");
        ensure!(
            record.privacy != Privacy::LocalOnly
                || profile.execution == EmbeddingExecution::ManagedLocal,
            "local_only_blocked"
        );
        let schema = record.privacy.schema();
        tx.execute(
            &format!("DELETE FROM {schema}.vectors WHERE id=?1 AND fingerprint=?2"),
            params![id, fingerprint],
        )?;
        let mut covered = 0;
        for (chunk, vector) in chunks {
            ensure!(
                chunk.start <= covered
                    && chunk.end > covered
                    && record.text.get(chunk.start..chunk.end) == Some(chunk.text.as_str()),
                "invalid embedding source coverage"
            );
            validate_vectors(std::slice::from_ref(&vector), 1, profile.dimensions)?;
            tx.execute(
                &format!("INSERT INTO {schema}.vectors VALUES (?1,?2,?3,?4,?5,?6)"),
                params![
                    id,
                    i64::try_from(revision)?,
                    fingerprint,
                    chunk.start as i64,
                    chunk.end as i64,
                    serde_json::to_string(&vector)?
                ],
            )?;
            covered = chunk.end;
        }
        ensure!(
            covered == record.text.len(),
            "incomplete embedding source coverage"
        );
        tx.execute(
            &format!("UPDATE {schema}.jobs SET status='ready' WHERE id=?1 AND revision=?2"),
            params![id, i64::try_from(revision)?],
        )?;
        record.indexing_status = "ready".into();
        tx.execute(
            &format!("UPDATE {schema}.records SET body=?1 WHERE id=?2 AND revision=?3"),
            params![
                serde_json::to_string(&record)?,
                id,
                i64::try_from(revision)?
            ],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Fuse ranked results, never compare similarity across encoders. The
    /// query vector must have been produced by this exact profile.
    pub fn recall(
        &self,
        access: &MemoryAccess,
        query: &str,
        semantic: Option<(&EmbeddingProfile, &[f32])>,
        limit: usize,
    ) -> Result<Vec<MemoryHit>> {
        let limit = limit.clamp(1, 20);
        ensure!(query.len() <= 1024, "query_too_large");
        // Conversation queries contain natural-language filler. Disjunctive,
        // quoted terms plus BM25 preserve exact-identifier matching without
        // requiring every word of the user's question to occur in a memory.
        let terms: Vec<_> = query
            .split(|c: char| !c.is_alphanumeric() && c != '_')
            .filter(|word| word.chars().count() > 1)
            .filter(|word| {
                !matches!(
                    word.to_ascii_lowercase().as_str(),
                    "the"
                        | "and"
                        | "for"
                        | "are"
                        | "was"
                        | "with"
                        | "that"
                        | "this"
                        | "what"
                        | "how"
                        | "our"
                        | "you"
                        | "can"
                        | "does"
                        | "have"
                        | "from"
                        | "please"
                )
            })
            .take(32)
            .map(|word| format!("\"{word}\""))
            .collect();
        let mut hits: BTreeMap<String, MemoryHit> = BTreeMap::new();
        if !terms.is_empty() {
            let settings = self.settings(&access.workspace_id)?;
            for privacy in [Privacy::Shared, Privacy::LocalOnly] {
                if privacy == Privacy::LocalOnly && !access.management {
                    continue;
                }
                let schema = privacy.schema();
                let mut statement = self.connection.prepare(&format!(
                    "SELECT r.body FROM {schema}.search JOIN {schema}.records r ON r.id=search.id
                     WHERE search MATCH ?1 AND r.body IS NOT NULL AND (r.workspace=?2 OR r.workspace='')
                     AND (?3=1 OR (r.kind='explicit' AND ?4=1) OR (r.kind='whole-session' AND ?5=1))
                     ORDER BY bm25(search),r.id LIMIT 100"))?;
                let rows = statement.query_map(
                    params![
                        terms.join(" OR "),
                        access.workspace_id,
                        access.management,
                        settings.explicit.enabled,
                        settings.whole_session.enabled
                    ],
                    |row| row.get::<_, String>(0),
                )?;
                for (rank, body) in rows.enumerate() {
                    let record: MemoryRecord = serde_json::from_str(&body?)?;
                    hits.insert(
                        record.id.clone(),
                        MemoryHit {
                            record,
                            rank_score: 1.0 / (60.0 + rank as f64),
                        },
                    );
                }
            }
        }
        if let Some((profile, vector)) = semantic {
            let settings = self.settings(&access.workspace_id)?;
            validate_vectors(&[vector.to_vec()], 1, profile.dimensions)?;
            let fingerprint = profile.fingerprint()?;
            let mut candidates = Vec::new();
            for privacy in [Privacy::Shared, Privacy::LocalOnly] {
                if privacy == Privacy::LocalOnly
                    && (!access.management || profile.execution != EmbeddingExecution::ManagedLocal)
                {
                    continue;
                }
                let schema = privacy.schema();
                let mut stmt = self.connection.prepare(&format!(
                    "SELECT r.body,v.vector FROM {schema}.vectors v JOIN {schema}.records r ON r.id=v.id AND r.revision=v.revision
                     WHERE r.body IS NOT NULL AND (r.workspace=?1 OR r.workspace='') AND v.fingerprint=?2 LIMIT 10001"))?;
                let rows = stmt.query_map(params![access.workspace_id, fingerprint], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
                })?;
                let mut scanned = 0;
                for row in rows {
                    scanned += 1;
                    ensure!(
                        scanned <= 10000,
                        "semantic_search_capacity: narrow the corpus or rebuild a scalable index"
                    );
                    let (body, values) = row?;
                    let record: MemoryRecord = serde_json::from_str(&body)?;
                    if authorize_kind(&self.connection, access, record.kind).is_err() {
                        continue;
                    }
                    if !access.management
                        && settings.kind(record.kind).shared_profile_id.as_deref()
                            != Some(profile.id.as_str())
                    {
                        continue;
                    }
                    let values: Vec<f32> = serde_json::from_str(&values)?;
                    validate_vectors(std::slice::from_ref(&values), 1, profile.dimensions)?;
                    candidates.push((cosine(vector, &values), record));
                }
            }
            candidates.sort_by(|a, b| b.0.total_cmp(&a.0).then(a.1.id.cmp(&b.1.id)));
            let mut seen = std::collections::HashSet::new();
            candidates.retain(|(_, record)| seen.insert(record.id.clone()));
            for (rank, (_, record)) in candidates.into_iter().take(100).enumerate() {
                hits.entry(record.id.clone())
                    .or_insert(MemoryHit {
                        record,
                        rank_score: 0.0,
                    })
                    .rank_score += 1.0 / (60.0 + rank as f64);
            }
        }
        let mut hits: Vec<_> = hits.into_values().collect();
        hits.sort_by(|a, b| {
            b.rank_score
                .total_cmp(&a.rank_score)
                .then(a.record.id.cmp(&b.record.id))
        });
        hits.truncate(limit);
        // Fence moves/deletions between candidate generation and return.
        Ok(hits
            .into_iter()
            .filter(|hit| {
                self.get(access, &hit.record.id)
                    .is_ok_and(|r| r.revision == hit.record.revision)
            })
            .collect())
    }
}

fn cosine(a: &[f32], b: &[f32]) -> f64 {
    let dot: f64 = a
        .iter()
        .zip(b)
        .map(|(x, y)| f64::from(*x) * f64::from(*y))
        .sum();
    let norm = |v: &[f32]| v.iter().map(|x| f64::from(*x).powi(2)).sum::<f64>().sqrt();
    dot / (norm(a) * norm(b))
}
```

#### `Harness/agents/runtime/run_manager.rs`
```rust
//! Run-keyed cancellation ownership.
//!
//! A `HarnessService` executes at most one top-level run at a time (see
//! `Harness/service/run.rs`); this registry does not admit runs and does not make
//! concurrent top-level execution possible. It is keyed by run ID because a
//! run that has already settled may still be registered while it finishes
//! post-run persistence and titling, and because interrupt must reach every
//! registered run without a single global cancellation slot.

use std::{
    collections::HashMap,
    sync::{
        Arc, Mutex, MutexGuard,
        atomic::{AtomicBool, Ordering},
    },
};

#[derive(Clone, Default)]
pub(crate) struct RunManager {
    inner: Arc<Mutex<RunManagerState>>,
}

#[derive(Default)]
struct RunManagerState {
    active: HashMap<String, Arc<AtomicBool>>,
}

impl RunManager {
    /// Includes settled workers still committing persistence or generating titles.
    pub(crate) fn has_pending_workers(&self) -> bool {
        !self.lock().active.is_empty()
    }
    pub(crate) fn register(&self, run_id: impl Into<String>, cancel: Arc<AtomicBool>) {
        self.lock().active.insert(run_id.into(), cancel);
    }

    pub(crate) fn remove_matching(&self, run_id: &str, completed: &Arc<AtomicBool>) {
        let mut state = self.lock();
        if state
            .active
            .get(run_id)
            .is_some_and(|current| Arc::ptr_eq(current, completed))
        {
            state.active.remove(run_id);
        }
    }

    pub(crate) fn cancel_all(&self) -> usize {
        let state = self.lock();
        for cancel in state.active.values() {
            cancel.store(true, Ordering::Release);
        }
        state.active.len()
    }

    /// Detaches all runtime ownership without changing cancellation flags.
    ///
    /// Session replacement historically invalidates the live transcript first
    /// and lets the old worker observe that its run ID no longer owns the
    /// session. Preserve that behavior while making the ownership registry
    /// capable of holding multiple runs.
    pub(crate) fn detach_all(&self) {
        self.lock().active.clear();
    }

    fn lock(&self) -> MutexGuard<'_, RunManagerState> {
        self.inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}
```

#### `Harness/agents/group/runtime.rs`
```rust
//! The live Agent Group: launches members on dedicated threads, routes
//! messages to them, and settles, waits for, and cancels their tasks.
//!
//! Only `AgentGroupSupervisor` constructs or replaces a runtime; the tool
//! layer reaches it through `AgentGroupHandle`. Members outlive the calls and
//! turns that created them until they are stopped, retired, or the group is
//! replaced.

use std::{
    sync::{
        Arc, Condvar, Mutex, MutexGuard,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

use anyhow::{Result, anyhow, bail};

use crate::{
    agents::{
        AgentId,
        member::{AgentMember, MemberLauncher, MemberSpec, MemberStatus},
        task::{AgentTask, AgentTaskId, AgentTaskStatus, SpawnRequest},
    },
    model::{AgentActivityKind, AgentGroupItem, AgentTaskItem, Usage},
};

use super::{
    AgentGroupPolicy, scheduler,
    state::{AgentGroupCheckpoint, GroupRuntimeState, MemberSlot},
    worker::MemberThread,
};

const WAIT_CANCEL_CHECK: Duration = Duration::from_millis(250);

/// Receives the current task list and group projection after every change.
pub(crate) type ChangeListener =
    Arc<dyn Fn(Vec<AgentTaskItem>, AgentGroupItem, AgentGroupCheckpoint) + Send + Sync>;

/// State shared between the runtime, its handles, and member threads.
pub(super) struct GroupShared {
    state: Mutex<GroupRuntimeState>,
    signal: Condvar,
    policy: Mutex<AgentGroupPolicy>,
    listener: Mutex<Option<ChangeListener>>,
    coordinator_cancel: Arc<AtomicBool>,
}

impl GroupShared {
    pub(super) fn lock(&self) -> MutexGuard<'_, GroupRuntimeState> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub(super) fn policy(&self) -> AgentGroupPolicy {
        self.policy
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone()
    }

    pub(super) fn wait<'a>(
        &self,
        guard: MutexGuard<'a, GroupRuntimeState>,
        timeout: Duration,
    ) -> MutexGuard<'a, GroupRuntimeState> {
        self.signal
            .wait_timeout(guard, timeout)
            .map(|(guard, _)| guard)
            .unwrap_or_else(|poisoned| poisoned.into_inner().0)
    }

    /// Wakes waiters and tells the frontend listener. Never call while
    /// holding the state lock: the listener reads group state.
    pub(super) fn changed(&self) {
        self.signal.notify_all();
        let listener = self
            .listener
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone();
        let snapshot = {
            let mut state = self.lock();
            state.checkpoint_revision = state.checkpoint_revision.saturating_add(1);
            listener.as_ref().map(|_| {
                (
                    state.group.task_items(),
                    state.group.group_item(),
                    state.checkpoint(),
                )
            })
        };
        if let (Some(listener), Some((items, group, checkpoint))) = (listener, snapshot) {
            listener(items, group, checkpoint);
        }
    }
}

#[derive(Clone)]
pub(crate) struct AgentGroupRuntime {
    launcher: Arc<dyn MemberLauncher>,
    shared: Arc<GroupShared>,
    /// Serializes workspace-policy admission with launch so requests see current group state.
    spawn_lock: Arc<Mutex<()>>,
}

impl AgentGroupRuntime {
    pub(crate) fn new(launcher: Arc<dyn MemberLauncher>, policy: AgentGroupPolicy) -> Self {
        Self {
            launcher,
            shared: Arc::new(GroupShared {
                state: Mutex::new(GroupRuntimeState::new(0, None)),
                signal: Condvar::new(),
                policy: Mutex::new(policy),
                listener: Mutex::new(None),
                coordinator_cancel: Arc::new(AtomicBool::new(false)),
            }),
            spawn_lock: Arc::new(Mutex::new(())),
        }
    }

    pub(crate) fn set_change_listener(&self, listener: ChangeListener) {
        *self
            .shared
            .listener
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(listener);
    }

    pub(crate) fn set_policy(&self, policy: AgentGroupPolicy) {
        *self
            .shared
            .policy
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = policy;
        self.shared.changed();
    }

    pub(crate) fn group_guidance(&self) -> Option<String> {
        self.shared.policy().group_guidance()
    }

    pub(crate) fn restore_checkpoint(&self, mut checkpoint: AgentGroupCheckpoint) -> Result<()> {
        if checkpoint.schema_version != 1 {
            bail!(
                "unsupported Group Agent checkpoint schema version {}",
                checkpoint.schema_version
            );
        }
        {
            let mut state = self.shared.lock();
            let generation = state.group.generation.wrapping_add(1);
            checkpoint.group.generation = generation;
            for member in &mut checkpoint.group.members {
                member.status = MemberStatus::Stopped;
                member.activity_state = "interrupted".into();
                member.current_task = None;
            }
            for task in &mut checkpoint.group.tasks {
                if task.status.is_active() {
                    task.status = AgentTaskStatus::Cancelled;
                    task.outcome = Some("interrupted".into());
                    if task.summary.is_none() {
                        task.summary = Some(
                            "Interrupted when the session was restored; resume from the group checkpoint.".into(),
                        );
                    }
                }
            }
            if checkpoint.group.status == "running" {
                checkpoint.group.status = "paused".into();
            }
            checkpoint.group.record_event(
                None,
                None,
                "group_restored",
                "Restored from a durable session checkpoint",
            );
            *state = GroupRuntimeState {
                group: checkpoint.group,
                checkpoint_revision: checkpoint.revision,
                slots: Default::default(),
            };
        }
        self.shared
            .coordinator_cancel
            .store(false, Ordering::Release);
        self.shared.changed();
        Ok(())
    }

    pub(crate) fn resume_context(&self) -> String {
        let state = self.shared.lock();
        let mut context = format!(
            "GROUP OBJECTIVE:\n{}",
            state.group.objective.as_deref().unwrap_or_default()
        );
        if let Some(checkpoint) = &state.group.checkpoint_summary {
            context.push_str("\n\nPREVIOUS COORDINATOR CHECKPOINT:\n");
            context.push_str(checkpoint);
        }
        let findings = state.group.shared_findings.iter().collect::<Vec<_>>();
        if !findings.is_empty() {
            context.push_str("\n\nPERSISTED SHARED FINDINGS:\n");
            for finding in findings {
                context.push_str("- ");
                context.push_str(&finding.summary);
                context.push('\n');
            }
        }
        let interrupted = state
            .group
            .tasks
            .iter()
            .filter(|task| task.status == AgentTaskStatus::Cancelled);
        let interrupted = interrupted.collect::<Vec<_>>();
        if !interrupted.is_empty() {
            context.push_str("\n\nINTERRUPTED MEMBER TASKS:\n");
            for task in interrupted {
                context.push_str("- ");
                context.push_str(&task.description);
                if let Some(summary) = &task.summary {
                    context.push_str(": ");
                    context.push_str(summary);
                }
                context.push('\n');
            }
        }
        context.push_str("\nContinue the shared objective, using saved findings and checkpoints. Reassign incomplete work as needed and integrate one coherent group result.");
        context
    }

    #[cfg(test)]
    pub(crate) fn checkpoint(&self) -> AgentGroupCheckpoint {
        self.shared.lock().checkpoint()
    }

    pub(crate) fn has_active_tasks(&self) -> bool {
        self.shared
            .lock()
            .group
            .tasks
            .iter()
            .any(|task| task.status.is_active())
    }

    pub(crate) fn bind_primary_agent(&self, id: AgentId) {
        self.shared.lock().group.primary_agent = Some(id);
    }

    pub(crate) fn create_group(&self, objective: String) -> Result<String> {
        if self.shared.lock().group.status == "running" {
            bail!("cannot replace a running Agent Group; cancel or stop it first");
        }
        self.replace_group();
        self.shared
            .coordinator_cancel
            .store(false, Ordering::Release);
        let group_id = {
            let mut state = self.shared.lock();
            state.group.set_objective(objective);
            state.group.id.to_string()
        };
        self.shared.changed();
        Ok(group_id)
    }

    pub(crate) fn begin_group(&self, group_id: &str) -> Result<()> {
        {
            let mut state = self.shared.lock();
            if state.group.id.to_string() != group_id {
                bail!("unknown Agent Group: {group_id}");
            }
            if !matches!(
                state.group.status.as_str(),
                "created" | "paused" | "completed" | "failed"
            ) {
                bail!(
                    "Agent Group cannot start from status {}",
                    state.group.status
                );
            }
            state.group.status = "running".into();
            state
                .group
                .record_event(None, None, "group_started", "Coordinator started");
        }
        self.shared.changed();
        Ok(())
    }

    pub(crate) fn record_coordinator_event(&self, kind: &str, detail: &str) {
        {
            let mut state = self.shared.lock();
            state.group.record_event(None, None, kind, detail);
        }
        self.shared.changed();
    }

    pub(crate) fn record_coordinator_usage(&self, event_key: &str, usage: &Usage) {
        {
            let mut state = self.shared.lock();
            if !state
                .group
                .record_usage_once(format!("coordinator:{event_key}"))
            {
                return;
            }
            state.group.usage.accumulate(usage);
            state.group.record_event(
                None,
                None,
                "usage",
                &format!(
                    "{event_key}: {} output tokens",
                    usage.output_tokens.unwrap_or(0)
                ),
            );
        }
        self.shared.changed();
    }

    pub(crate) fn begin_synthesis(&self) {
        {
            let mut state = self.shared.lock();
            state.group.synthesis_started = true;
            state
                .group
                .record_event(None, None, "synthesis_started", "Synthesis phase started");
        }
        self.shared.changed();
    }

    pub(crate) fn coordinator_cancel(&self) -> Arc<AtomicBool> {
        self.shared.coordinator_cancel.clone()
    }

    pub(crate) fn complete_group(&self, result: String) {
        {
            let mut state = self.shared.lock();
            state.group.final_result = Some(result.clone());
            state.group.checkpoint_summary = None;
            state.group.status = "completed".into();
            state
                .group
                .record_event(None, None, "group_completed", &result);
        }
        self.shared.changed();
    }

    pub(crate) fn fail_group(&self, error: &str) {
        {
            let mut state = self.shared.lock();
            state.group.status = "failed".into();
            state.group.final_result = Some(error.to_owned());
            state.group.record_event(None, None, "group_failed", error);
        }
        self.shared.changed();
    }

    pub(crate) fn pause_group(&self, checkpoint: &str) {
        {
            let mut state = self.shared.lock();
            state.group.status = "paused".into();
            state.group.final_result = None;
            state.group.checkpoint_summary = Some(checkpoint.to_owned());
            state
                .group
                .record_event(None, None, "group_paused", checkpoint);
        }
        self.shared.changed();
    }

    pub(crate) fn cancel_group(&self) {
        self.shared
            .coordinator_cancel
            .store(true, Ordering::Release);
        self.stop_all();
        {
            let mut state = self.shared.lock();
            state.group.status = "cancelled".into();
            state
                .group
                .record_event(None, None, "group_cancelled", "Group was cancelled");
        }
        self.shared.changed();
    }

    pub(crate) fn stop_group(&self) {
        self.shared
            .coordinator_cancel
            .store(true, Ordering::Release);
        self.stop_all();
        {
            let mut state = self.shared.lock();
            state.group.status = "stopped".into();
            state
                .group
                .record_event(None, None, "group_stopped", "Group stopped by its owner");
        }
        self.shared.changed();
    }

    /// Launches a subordinate member for the active group and queues its first task.
    pub(crate) fn spawn(
        &self,
        request: SpawnRequest,
        model: &str,
        active_session_id: Option<String>,
    ) -> Result<(AgentId, AgentTaskId)> {
        self.launch(
            request,
            model,
            active_session_id,
            AgentActivityKind::Message,
        )
    }

    fn launch(
        &self,
        request: SpawnRequest,
        model: &str,
        active_session_id: Option<String>,
        kind: AgentActivityKind,
    ) -> Result<(AgentId, AgentTaskId)> {
        let _admission = self
            .spawn_lock
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let selected_model = model.to_owned();
        let (generation, spawned_by, scoped_prompt) = {
            let state = self.shared.lock();
            scheduler::check_spawn(&self.shared.policy(), &state.group, request.role)?;
            (
                state.group.generation,
                state.group.primary_agent,
                state.group.task_context(&request.prompt),
            )
        };
        let (member_id, runner) = self.launcher.launch(&MemberSpec {
            role: request.role,
            description: request.description.clone(),
            model: selected_model.clone(),
            spawned_by,
            active_session_id,
        })?;

        let task = AgentTask::queued(
            member_id,
            request.role,
            request.description.clone(),
            request.background,
        );
        let task_id = task.id;
        {
            let mut state = self.shared.lock();
            if state.group.generation != generation {
                bail!("the agent group was replaced while launching this agent");
            }
            state.group.members.push(AgentMember {
                id: member_id,
                description: request.description.clone(),
                role: request.role,
                model: selected_model,
                spawned_by,
                status: MemberStatus::Running,
                activity_state: "queued".into(),
                current_task: None,
                started_at: chrono::Utc::now().to_rfc3339(),
            });
            state
                .group
                .record(None, Some(member_id), kind, None, &request.prompt);
            state.group.record_event(
                Some(member_id),
                Some(task_id),
                "task_assigned",
                &request.description,
            );
            state.group.tasks.push(task);
            let mut slot = MemberSlot::default();
            slot.inbox.push_back((task_id, scoped_prompt));
            state.slots.insert(member_id, slot);
        }
        let member_thread = MemberThread {
            shared: self.shared.clone(),
            generation,
            member: member_id,
            runner,
        };
        let spawned = thread::Builder::new()
            .name(format!("agent-{member_id}"))
            .spawn(move || crate::core::run_detached(|| member_thread.run()));
        if let Err(error) = spawned {
            self.retire(member_id, "agent thread could not start");
            return Err(error.into());
        }
        self.shared.changed();
        Ok((member_id, task_id))
    }

    /// Queues a message the user typed to a member directly.
    pub(crate) fn steer(&self, to: AgentId, message: String) -> Result<AgentTaskId> {
        self.queue_message(to, message, AgentActivityKind::Steer)
    }

    fn queue_message(
        &self,
        to: AgentId,
        message: String,
        kind: AgentActivityKind,
    ) -> Result<AgentTaskId> {
        let task_id = {
            let mut state = self.shared.lock();
            let member = state
                .group
                .member(to)
                .ok_or_else(|| anyhow!("unknown agent: {to}"))?
                .clone();
            scheduler::check_message(&self.shared.policy(), &state.group, &member)?;
            if !state.slots.contains_key(&to) {
                bail!("agent {to} is no longer running");
            }
            let task = AgentTask::queued(
                to,
                member.role,
                format!("Follow-up: {}", member.description),
                true,
            );
            let task_id = task.id;
            let scoped_prompt = state.group.task_context(&message);
            state.group.record(None, Some(to), kind, None, &message);
            let slot = state
                .slots
                .get_mut(&to)
                .ok_or_else(|| anyhow!("agent {to} is no longer running"))?;
            slot.inbox.push_back((task_id, scoped_prompt));
            state.group.tasks.push(task);
            if let Some(member) = state.group.member_mut(to) {
                member.status = MemberStatus::Running;
                member.activity_state = "queued".into();
            }
            task_id
        };
        self.shared.changed();
        Ok(task_id)
    }

    /// Blocks until `task_id` settles. Setting `cancel` cancels the task.
    pub(crate) fn wait(&self, task_id: AgentTaskId, cancel: &AtomicBool) -> Result<AgentTask> {
        let mut state = self.shared.lock();
        loop {
            let task = state.group.task(task_id).ok_or_else(|| {
                anyhow!("agent task {task_id} no longer exists; the agent group was replaced")
            })?;
            if !task.status.is_active() {
                return Ok(task.clone());
            }
            if cancel.load(Ordering::Acquire) {
                drop(state);
                self.cancel_task(task_id);
                bail!("cancelled");
            }
            state = self.shared.wait(state, WAIT_CANCEL_CHECK);
        }
    }

    /// Cancels the member's work and retires it; its context is dropped.
    pub(crate) fn stop(&self, id: AgentId) -> Result<()> {
        match self.shared.lock().group.member(id) {
            None => bail!("unknown agent: {id}"),
            Some(member) if member.status == MemberStatus::Stopped => {
                bail!("agent {id} is already stopped")
            }
            Some(_) => {}
        }
        self.retire(id, "stopped");
        Ok(())
    }

    /// Drops a member and its history from the group, stopping it first.
    pub(crate) fn remove(&self, id: AgentId) -> Result<()> {
        let live = match self.shared.lock().group.member(id) {
            None => bail!("unknown agent: {id}"),
            Some(member) => member.status != MemberStatus::Stopped,
        };
        if live {
            self.retire(id, "removed");
        }
        {
            let mut state = self.shared.lock();
            let id_text = id.to_string();
            state.slots.remove(&id);
            let group = &mut state.group;
            group.members.retain(|member| member.id != id);
            group
                .tasks
                .retain(|task| task.assignee != id || task.status.is_active());
            group.activity.retain(|entry| {
                entry.from.as_deref() != Some(id_text.as_str())
                    && entry.to.as_deref() != Some(id_text.as_str())
            });
        }
        self.shared.changed();
        Ok(())
    }

    /// Removes every stopped member.
    pub(crate) fn remove_stopped(&self) {
        let stopped = self
            .shared
            .lock()
            .group
            .members
            .iter()
            .filter(|member| member.status == MemberStatus::Stopped)
            .map(|member| member.id)
            .collect::<Vec<_>>();
        for id in stopped {
            let _ = self.remove(id);
        }
    }

    /// Stops every live member.
    pub(crate) fn stop_all(&self) {
        let live = self
            .shared
            .lock()
            .group
            .members
            .iter()
            .filter(|member| member.status != MemberStatus::Stopped)
            .map(|member| member.id)
            .collect::<Vec<_>>();
        for id in live {
            self.retire(id, "stopped");
        }
    }

    /// Stops every member and starts an empty group generation, keeping the
    /// bound primary agent.
    pub(crate) fn replace_group(&self) {
        self.shared
            .coordinator_cancel
            .store(true, Ordering::Release);
        {
            let mut state = self.shared.lock();
            for slot in state.slots.values() {
                if let Some((_, cancel)) = &slot.running {
                    cancel.store(true, Ordering::Release);
                }
            }
            let generation = state.group.generation.wrapping_add(1);
            let primary_agent = state.group.primary_agent;
            *state = GroupRuntimeState::new(generation, primary_agent);
        }
        self.shared.changed();
    }

    pub(crate) fn task_items(&self) -> Vec<AgentTaskItem> {
        self.shared.lock().group.task_items()
    }

    pub(crate) fn group_item(&self) -> AgentGroupItem {
        self.shared.lock().group.group_item()
    }

    /// Settles one task as cancelled without announcing it.
    fn cancel_task(&self, task_id: AgentTaskId) {
        {
            let mut state = self.shared.lock();
            let Some(assignee) = state.group.task(task_id).map(|task| task.assignee) else {
                return;
            };
            if let Some(slot) = state.slots.get_mut(&assignee) {
                slot.inbox.retain(|(queued, _)| *queued != task_id);
                if let Some((running, cancel)) = &slot.running
                    && *running == task_id
                {
                    cancel.store(true, Ordering::Release);
                }
            }
            settle_cancelled(&mut state, task_id, "cancelled");
        }
        self.shared.changed();
    }

    fn retire(&self, id: AgentId, reason: &str) {
        {
            let mut state = self.shared.lock();
            let mut settled = Vec::new();
            if let Some(slot) = state.slots.get_mut(&id) {
                slot.stop = true;
                settled.extend(slot.inbox.drain(..).map(|(task_id, _)| task_id));
                if let Some((task_id, cancel)) = &slot.running {
                    cancel.store(true, Ordering::Release);
                    settled.push(*task_id);
                }
            }
            for task_id in settled {
                settle_cancelled(&mut state, task_id, reason);
            }
            if let Some(member) = state.group.member_mut(id) {
                member.status = MemberStatus::Stopped;
                member.current_task = None;
                state
                    .group
                    .record(Some(id), None, AgentActivityKind::Stopped, None, reason);
            }
        }
        self.shared.changed();
    }
}

fn settle_cancelled(state: &mut GroupRuntimeState, task_id: AgentTaskId, reason: &str) {
    if let Some(task) = state.group.task_mut(task_id)
        && task.status.is_active()
    {
        task.status = AgentTaskStatus::Cancelled;
        task.outcome = Some("cancelled".into());
        task.summary = Some(reason.into());
    }
}
```

#### `Harness/agents/member/runtime.rs`
```rust
//! Live execution resources for one member: its coordinator and run loop.
//!
//! `MemberLauncher` creates a member and its `MemberRunner`; the group runtime
//! owns the runner on a dedicated thread and feeds it one input per run, so
//! the member's model history stays in memory across tasks. The traits let group
//! lifecycle tests substitute scripted runners for real coordinators.

use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

use anyhow::Result;

use crate::{
    agent::{AgentCoordinator, AgentEvent, AgentRunOutcome, AgentRunRequest},
    agents::{AgentId, runtime::AgentRuntimeFactory},
    core::{MessageRole, Usage},
};

use super::{AgentRole, worker_prompt, worker_reasoning_level};

/// Everything needed to start a member.
pub(crate) struct MemberSpec {
    pub role: AgentRole,
    pub description: String,
    pub model: String,
    pub spawned_by: Option<AgentId>,
    pub active_session_id: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RunOutcome {
    Completed,
    CompletedUnverified,
    Paused,
}

impl RunOutcome {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Completed => "completed",
            Self::CompletedUnverified => "completed_unverified",
            Self::Paused => "paused",
        }
    }
}

/// What a runner reports while it works.
pub(crate) enum MemberProgress<'a> {
    Usage {
        usage: &'a Usage,
        event_key: &'a str,
    },
    /// Bounded, attribution-ready summary of a harness event.
    Event { kind: &'a str, detail: String },
    /// A tool started; `detail` is its short argument summary.
    Tool { name: &'a str, detail: String },
}

pub(crate) struct RunReport {
    pub outcome: RunOutcome,
    pub summary: String,
}

pub(crate) trait MemberRunner: Send {
    /// Runs one input to completion. `on_progress` observes usage and tool
    /// starts as they happen.
    fn run(
        &mut self,
        input: &str,
        cancel: Arc<AtomicBool>,
        on_progress: &mut dyn FnMut(MemberProgress<'_>),
    ) -> Result<RunReport>;
}

pub(crate) trait MemberLauncher: Send + Sync {
    /// Registers the member identity and prepares its runner. Called on the
    /// requesting thread so the caller receives the member id immediately.
    fn launch(&self, spec: &MemberSpec) -> Result<(AgentId, Box<dyn MemberRunner>)>;
}

/// Production launcher: each member owns a scoped coordinator and volatile
/// history, while the group remains the lifecycle and persistence owner.
pub(crate) struct CoordinatorLauncher {
    factory: AgentRuntimeFactory,
}

impl CoordinatorLauncher {
    pub(crate) fn new(factory: AgentRuntimeFactory) -> Self {
        Self { factory }
    }
}

impl MemberLauncher for CoordinatorLauncher {
    fn launch(&self, spec: &MemberSpec) -> Result<(AgentId, Box<dyn MemberRunner>)> {
        let mut coordinator = self
            .factory
            .build_group_scoped(spec.active_session_id.clone())?;
        let id =
            coordinator.register_runtime_agent(spec.role.as_str(), &spec.model, spec.spawned_by)?;
        if let Some(originator) = spec.spawned_by {
            crate::agents::global().connect(originator, id)?;
        }
        coordinator.set_permission_label(format!(
            "{} agent · {}",
            spec.role.as_str(),
            spec.description
        ));
        coordinator.restrict_execution(
            !spec.role.writes_workspace(),
            spec.role == AgentRole::Researcher,
        );
        Ok((
            id,
            Box::new(CoordinatorRunner {
                coordinator,
                role: spec.role,
                model: spec.model.clone(),
                started: false,
                usage_sequence: 0,
            }),
        ))
    }
}

struct CoordinatorRunner {
    coordinator: AgentCoordinator,
    role: AgentRole,
    model: String,
    started: bool,
    usage_sequence: u64,
}

impl MemberRunner for CoordinatorRunner {
    fn run(
        &mut self,
        input: &str,
        cancel: Arc<AtomicBool>,
        on_progress: &mut dyn FnMut(MemberProgress<'_>),
    ) -> Result<RunReport> {
        let prompt = if self.started {
            input.to_owned()
        } else {
            worker_prompt(self.role, input)
        };
        self.started = true;
        let mut usage_sequence = self.usage_sequence;
        let outcome = self.coordinator.run(
            AgentRunRequest {
                input: &prompt,
                images: Vec::new(),
                model: &self.model,
                reasoning_level: worker_reasoning_level(&self.model),
                attached_capabilities: None,
                disabled_capabilities: self.role.disabled_capabilities(),
                goal_mode: Arc::new(AtomicBool::new(true)),
                infinite_goal: Arc::new(AtomicBool::new(false)),
                cancel: cancel.clone(),
                continuation: false,
            },
            {
                move |event| match event {
                    AgentEvent::ModelAttemptFinished(_, Some(usage)) => {
                        usage_sequence = usage_sequence.saturating_add(1);
                        let event_key = format!("usage:{usage_sequence}");
                        on_progress(MemberProgress::Usage {
                            usage: &usage,
                            event_key: &event_key,
                        });
                    }
                    AgentEvent::AuxiliaryUsage {
                        usage,
                        already_counted_calls: 0,
                    } => {
                        usage_sequence = usage_sequence.saturating_add(1);
                        let event_key = format!("aux:{usage_sequence}");
                        on_progress(MemberProgress::Usage {
                            usage: &usage,
                            event_key: &event_key,
                        });
                    }
                    AgentEvent::ToolExecutionStarted(call) => {
                        let detail = crate::harness::tool_detail(&call).unwrap_or_default();
                        on_progress(MemberProgress::Event {
                            kind: "tool_started",
                            detail: format!("{} {detail}", call.name),
                        });
                        on_progress(MemberProgress::Tool {
                            name: &call.name,
                            detail,
                        });
                    }
                    AgentEvent::ReasoningStart => on_progress(MemberProgress::Event {
                        kind: "reasoning_started",
                        detail: String::new(),
                    }),
                    AgentEvent::ProviderActivity { title, detail } => {
                        let detail =
                            detail.map_or(title.clone(), |detail| format!("{title}: {detail}"));
                        on_progress(MemberProgress::Event {
                            kind: "provider_activity",
                            detail,
                        });
                    }
                    AgentEvent::ToolExecutionFinished {
                        call,
                        succeeded,
                        result,
                        ..
                    } => {
                        on_progress(MemberProgress::Event {
                            kind: if succeeded {
                                "tool_finished"
                            } else {
                                "tool_failed"
                            },
                            detail: format!("{}: {result}", call.name),
                        });
                    }
                    AgentEvent::ToolExecutionSuppressed { call, reason } => {
                        on_progress(MemberProgress::Event {
                            kind: "tool_suppressed",
                            detail: format!("{}: {reason}", call.name),
                        });
                    }
                    _ => {}
                }
            },
        )?;
        self.usage_sequence = usage_sequence;
        if cancel.load(Ordering::Acquire) {
            anyhow::bail!("cancelled");
        }
        let outcome = match outcome {
            AgentRunOutcome::Completed => RunOutcome::Completed,
            AgentRunOutcome::CompletedUnverified { .. } => RunOutcome::CompletedUnverified,
            AgentRunOutcome::GoalPaused { .. } | AgentRunOutcome::AutonomousIdle { .. } => {
                RunOutcome::Paused
            }
        };
        Ok(RunReport {
            outcome,
            summary: last_assistant_text(&self.coordinator),
        })
    }
}

fn last_assistant_text(coordinator: &AgentCoordinator) -> String {
    coordinator
        .model_history()
        .iter()
        .rev()
        .find(|message| {
            message.role == MessageRole::Assistant
                && message
                    .content
                    .as_deref()
                    .is_some_and(|text| !text.trim().is_empty())
        })
        .and_then(|message| message.content.clone())
        .unwrap_or_default()
}
```

#### `Harness/agents/group/scheduler.rs`
```rust
//! Enforces workspace write-safety policy for Agent Group members.

use anyhow::{Result, bail};

use crate::agents::member::{AgentMember, AgentRole, MemberStatus};

use super::{AgentGroupPolicy, WritePolicy, state::AgentGroupState};

pub(super) fn check_spawn(
    policy: &AgentGroupPolicy,
    group: &AgentGroupState,
    role: AgentRole,
) -> Result<()> {
    if role.writes_workspace() {
        match policy.write_policy {
            WritePolicy::PrimaryOnly => {
                bail!("implementer agents are disabled; only the primary agent may write")
            }
            WritePolicy::SingleWriter if group.has_busy_writer() => bail!(
                "another implementer agent is working; only one may write to the workspace at a time"
            ),
            WritePolicy::SingleWriter => {}
            WritePolicy::IsolatedWorktree => {
                bail!("isolated worktrees are not available yet")
            }
        }
    }
    Ok(())
}

pub(super) fn check_message(
    policy: &AgentGroupPolicy,
    group: &AgentGroupState,
    member: &AgentMember,
) -> Result<()> {
    match member.status {
        MemberStatus::Stopped => bail!("agent {} was stopped and cannot be messaged", member.id),
        MemberStatus::Running => Ok(()),
        MemberStatus::Idle => check_spawn(policy, group, member.role),
    }
}
```

#### `Harness/agents/group/snapshot.rs`
```rust
//! Projections of group state for frontends, persistence, and tool results.

use serde_json::{Value, json};

use crate::{
    agents::{member::AgentMember, task::AgentTask},
    core::Usage,
    model::{AgentGroupItem, AgentMemberItem, AgentTaskItem},
};

use super::state::AgentGroupState;

impl AgentGroupState {
    /// The flat task list the bridge currently exposes to frontends.
    pub(crate) fn task_items(&self) -> Vec<AgentTaskItem> {
        self.tasks.iter().map(task_item).collect()
    }

    /// Members, recent activity, and usage for the frontend Agent view.
    pub(crate) fn group_item(&self) -> AgentGroupItem {
        AgentGroupItem {
            group_id: self.id.to_string(),
            objective: self.objective.clone(),
            status: self.status.clone(),
            final_result: self.final_result.clone(),
            checkpoint_summary: self.checkpoint_summary.clone(),
            members: self
                .members
                .iter()
                .map(|member| self.member_item(member))
                .collect(),
            activity: self.activity.iter().cloned().collect(),
            started_at: self.members.first().map(|member| member.started_at.clone()),
            events: self.events.iter().cloned().collect(),
            shared_findings: self.shared_findings.iter().cloned().collect(),
        }
    }

    fn member_item(&self, member: &AgentMember) -> AgentMemberItem {
        let mut usage = Usage::default();
        let mut latest = None;
        for task in self.tasks.iter().filter(|task| task.assignee == member.id) {
            usage.accumulate(&task.usage);
            latest = Some(task);
        }
        AgentMemberItem {
            id: member.id.to_string(),
            description: member.description.clone(),
            role: member.role.as_str().into(),
            model: member.model.clone(),
            status: member.status.as_str().into(),
            activity_state: member.activity_state.clone(),
            task_status: latest
                .map(|task| task.status.as_str().to_owned())
                .unwrap_or_default(),
            summary: latest.and_then(|task| task.summary.clone()),
            started_at: member.started_at.clone(),
        }
    }
}

fn task_item(task: &AgentTask) -> AgentTaskItem {
    AgentTaskItem {
        id: task.id.to_string(),
        role: task.role.as_str().into(),
        objective: task.description.clone(),
        status: task.status.as_str().into(),
        summary: task.summary.clone(),
    }
}

/// The tool-result form of a task.
pub(crate) fn task_result(task: &AgentTask) -> Value {
    json!({
        "agentId": task.assignee,
        "taskId": task.id,
        "role": task.role.as_str(),
        "status": task.status.as_str(),
        "outcome": task.outcome,
        "summary": task.summary,
        "usage": task.usage,
    })
}
```

#### `Harness/agents/state.rs`
```rust
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

pub type AgentId = uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentStatus {
    Idle,
    Running,
}

/// Explicit decisions, not private model reasoning or streaming deltas.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentDecision {
    pub summary: String,
}

/// An owned snapshot: callers cannot mutate registry invariants through it.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentState {
    pub id: AgentId,
    pub name: String,
    pub model: String,
    pub workspace: PathBuf,
    pub decisions: Vec<AgentDecision>,
    pub coworkers: Vec<AgentId>,
    /// Execution lineage: the agent whose run spawned this one. Lineage
    /// grants no authority over it.
    #[serde(rename = "parent_agent")]
    pub spawned_by: Option<AgentId>,
    pub status: AgentStatus,
}
```

#### `Harness/agents/group/state.rs`
```rust
//! Agent Group state: serializable membership, tasks, and usage, kept apart
//! from the live runtime resources (inboxes, cancellation flags) that drive
//! member threads.
//!
//! Tasks and members are stored in creation order so frontends render a
//! stable list.

use std::{
    collections::{HashMap, HashSet, VecDeque},
    sync::{Arc, atomic::AtomicBool},
};

use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::{
    agents::{
        AgentId,
        member::{AgentMember, MemberStatus},
        task::{AgentTask, AgentTaskId},
    },
    core::Usage,
    model::{AgentActivityItem, AgentActivityKind, AgentGroupEventItem, AgentGroupFindingItem},
};

pub(crate) type AgentGroupId = Uuid;

/// Frontends only need recent history; older entries are dropped.
const ACTIVITY_LIMIT: usize = 200;
const SHARED_FINDING_LIMIT: usize = 64;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct AgentGroupState {
    pub id: AgentGroupId,
    /// Bumped when the group is replaced; late updates from member threads
    /// of an older generation are ignored.
    pub generation: u64,
    pub primary_agent: Option<AgentId>,
    /// Shared objective owned by the group coordinator.
    pub objective: Option<String>,
    /// Lifecycle of the group coordinator and its integrated result.
    pub status: String,
    pub final_result: Option<String>,
    pub checkpoint_summary: Option<String>,
    pub synthesis_started: bool,
    pub members: Vec<AgentMember>,
    pub tasks: Vec<AgentTask>,
    /// Usage since the group was created.
    pub usage: Usage,
    /// Event keys already reflected in usage totals; retained for checkpoint replay safety.
    #[serde(default)]
    pub(crate) usage_events: HashSet<String>,
    /// Recent member activity, oldest first.
    pub activity: VecDeque<AgentActivityItem>,
    pub event_sequence: u64,
    pub events: VecDeque<AgentGroupEventItem>,
    pub shared_findings: VecDeque<AgentGroupFindingItem>,
}

impl AgentGroupState {
    pub(crate) fn new(generation: u64, primary_agent: Option<AgentId>) -> Self {
        Self {
            id: AgentGroupId::new_v4(),
            generation,
            primary_agent,
            objective: None,
            status: "idle".into(),
            final_result: None,
            checkpoint_summary: None,
            synthesis_started: false,
            members: Vec::new(),
            tasks: Vec::new(),
            usage: Usage::default(),
            usage_events: HashSet::new(),
            activity: VecDeque::new(),
            event_sequence: 0,
            events: VecDeque::new(),
            shared_findings: VecDeque::new(),
        }
    }

    pub(crate) fn set_objective(&mut self, objective: String) {
        self.objective = Some(objective);
        self.status = "created".into();
        self.synthesis_started = false;
        self.final_result = None;
        self.checkpoint_summary = None;
        self.record_event(None, None, "group_created", "Group objective accepted");
    }

    pub(crate) fn record_event(
        &mut self,
        member_id: Option<AgentId>,
        task_id: Option<AgentTaskId>,
        kind: &str,
        detail: &str,
    ) {
        self.event_sequence = self.event_sequence.saturating_add(1);
        if self.events.len() == ACTIVITY_LIMIT {
            self.events.pop_front();
        }
        self.events.push_back(AgentGroupEventItem {
            group_id: self.id.to_string(),
            sequence: self.event_sequence,
            member_id: member_id.map(|id| id.to_string()),
            task_id: task_id.map(|id| id.to_string()),
            at: chrono::Utc::now().to_rfc3339(),
            kind: kind.to_owned(),
            detail: first_line(detail),
        });
    }

    pub(crate) fn promote_finding(
        &mut self,
        member_id: AgentId,
        task_id: AgentTaskId,
        summary: &str,
    ) {
        if self.shared_findings.len() == SHARED_FINDING_LIMIT {
            self.shared_findings.pop_front();
        }
        self.shared_findings.push_back(AgentGroupFindingItem {
            member_id: member_id.to_string(),
            task_id: task_id.to_string(),
            at: chrono::Utc::now().to_rfc3339(),
            summary: truncate_chars(summary, 4_000),
        });
        self.record_event(Some(member_id), Some(task_id), "finding_promoted", summary);
    }

    /// Build a focused context envelope for a new task: the shared objective,
    /// the task itself, and only findings that overlap its subject.
    pub(crate) fn task_context(&self, task: &str) -> String {
        let mut output = format!(
            "GROUP OBJECTIVE:\n{}\n\nTASK-SPECIFIC ASSIGNMENT:\n{}",
            self.objective
                .as_deref()
                .unwrap_or("Coordinate the assigned work."),
            task
        );
        let tokens = keywords(task);
        let relevant = self
            .shared_findings
            .iter()
            .filter_map(|finding| {
                let score = keywords(&finding.summary).intersection(&tokens).count();
                (score > 0).then_some((score, finding))
            })
            .collect::<Vec<_>>();
        let mut relevant = relevant;
        relevant.sort_by_key(|(score, _)| std::cmp::Reverse(*score));
        if !relevant.is_empty() {
            output.push_str("\n\nRELEVANT SHARED FINDINGS:\n");
            for (_, finding) in relevant.into_iter().take(3) {
                output.push_str("- ");
                output.push_str(&finding.summary);
                output.push('\n');
            }
        }
        output
    }

    /// Appends one activity entry. `from`/`to` of `None` is the primary agent.
    pub(crate) fn record(
        &mut self,
        from: Option<AgentId>,
        to: Option<AgentId>,
        kind: AgentActivityKind,
        tool: Option<String>,
        text: &str,
    ) {
        if self.activity.len() == ACTIVITY_LIMIT {
            self.activity.pop_front();
        }
        self.activity.push_back(AgentActivityItem {
            at: chrono::Utc::now().to_rfc3339(),
            from: from.map(|id| id.to_string()),
            to: to.map(|id| id.to_string()),
            kind,
            tool,
            text: first_line(text),
        });
    }

    pub(crate) fn member(&self, id: AgentId) -> Option<&AgentMember> {
        self.members.iter().find(|member| member.id == id)
    }

    pub(crate) fn member_mut(&mut self, id: AgentId) -> Option<&mut AgentMember> {
        self.members.iter_mut().find(|member| member.id == id)
    }

    pub(crate) fn task(&self, id: AgentTaskId) -> Option<&AgentTask> {
        self.tasks.iter().find(|task| task.id == id)
    }

    pub(crate) fn task_mut(&mut self, id: AgentTaskId) -> Option<&mut AgentTask> {
        self.tasks.iter_mut().find(|task| task.id == id)
    }

    pub(crate) fn record_usage_once(&mut self, event_key: String) -> bool {
        self.usage_events.insert(event_key)
    }

    /// Whether an active writer currently holds exclusive workspace access.
    pub(crate) fn has_busy_writer(&self) -> bool {
        self.members
            .iter()
            .any(|member| member.status == MemberStatus::Running && member.role.writes_workspace())
    }
}

/// Runtime-only resources for one member thread.
#[derive(Default)]
pub(super) struct MemberSlot {
    pub inbox: VecDeque<(AgentTaskId, String)>,
    pub running: Option<(AgentTaskId, Arc<AtomicBool>)>,
    pub stop: bool,
}

/// Live group state plus the runtime-only resources of its member threads.
pub(super) struct GroupRuntimeState {
    pub group: AgentGroupState,
    /// Monotonic checkpoint ordering, incremented for each published change.
    pub checkpoint_revision: u64,
    pub slots: HashMap<AgentId, MemberSlot>,
}

/// Durable group state without threads, inboxes, locks, or cancellation flags.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct AgentGroupCheckpoint {
    pub schema_version: u32,
    #[serde(default)]
    pub revision: u64,
    pub group: AgentGroupState,
}

impl GroupRuntimeState {
    pub(super) fn new(generation: u64, primary_agent: Option<AgentId>) -> Self {
        Self {
            group: AgentGroupState::new(generation, primary_agent),
            checkpoint_revision: 0,
            slots: HashMap::new(),
        }
    }

    pub(super) fn checkpoint(&self) -> AgentGroupCheckpoint {
        AgentGroupCheckpoint {
            schema_version: 1,
            revision: self.checkpoint_revision,
            group: self.group.clone(),
        }
    }
}

/// The first non-empty line, bounded so one entry cannot flood the wire.
fn first_line(text: &str) -> String {
    let line = text
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or_default();
    match line.char_indices().nth(240) {
        Some((cut, _)) => format!("{}…", &line[..cut]),
        None => line.to_owned(),
    }
}

fn truncate_chars(text: &str, max: usize) -> String {
    match text.char_indices().nth(max) {
        Some((cut, _)) => format!("{}…", &text[..cut]),
        None => text.to_owned(),
    }
}

fn keywords(text: &str) -> std::collections::HashSet<String> {
    text.split(|ch: char| !ch.is_ascii_alphanumeric())
        .filter(|word| word.chars().count() >= 4)
        .map(str::to_ascii_lowercase)
        .collect()
}
```

#### `Harness/memory/store.rs`
```rust
//! Canonical records and atomic lifecycle operations in private SQLite stores.
//! Attached rollback-journal databases let privacy moves commit atomically.

use std::{fs, path::Path, time::Duration};

use anyhow::{Context, Result, bail, ensure};
use chrono::Utc;
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use super::*;
use crate::platform::{set_private_directory, set_private_file};

pub struct MemoryStore {
    pub(super) connection: Connection,
}

impl MemoryStore {
    /// Open only in an application-owned directory. This never starts a model,
    /// provider process, download or network request.
    pub fn open(directory: &Path) -> Result<Self> {
        fs::create_dir_all(directory).context("create memory directory")?;
        set_private_directory(directory)?;
        let shared = directory.join("shared.sqlite3");
        let protected = directory.join("local-only.sqlite3");
        // Pre-create with private modes before SQLite can write content.
        for path in [&shared, &protected] {
            let file = fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(path)?;
            set_private_file(path)?;
            drop(file);
        }
        let mut connection = Connection::open(&shared)?;
        connection.busy_timeout(Duration::from_secs(5))?;
        connection.execute(
            "ATTACH DATABASE ?1 AS protected",
            [protected.to_string_lossy().as_ref()],
        )?;
        for schema in ["main", "protected"] {
            // Do not enable WAL: atomic attached-DB commits require journals.
            connection.execute_batch(&format!(
                "PRAGMA {schema}.journal_mode=DELETE; PRAGMA {schema}.synchronous=FULL;
                 PRAGMA {schema}.secure_delete=ON;"
            ))?;
            let version: i64 =
                connection.query_row(&format!("PRAGMA {schema}.user_version"), [], |r| r.get(0))?;
            ensure!(
                version <= 3,
                "memory database requires a newer Yeet version"
            );
        }
        let tx = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        for schema in ["main", "protected"] {
            let version: i64 =
                tx.query_row(&format!("PRAGMA {schema}.user_version"), [], |r| r.get(0))?;
            if version == 1 {
                // Vectors are rebuildable. Preserve canonical records and all
                // source suppressions while upgrading to per-leaf embeddings.
                tx.execute_batch(&format!("DROP TABLE {schema}.vectors;
                    UPDATE {schema}.records SET body=json_set(body,'$.indexingStatus','pending') WHERE body IS NOT NULL;
                    UPDATE {schema}.jobs SET status='pending';"))?;
            }
            tx.execute_batch(&format!(
                "CREATE TABLE IF NOT EXISTS {schema}.records (
                    id TEXT PRIMARY KEY, revision INTEGER NOT NULL, workspace TEXT NOT NULL,
                    kind TEXT NOT NULL, body TEXT, source_key TEXT UNIQUE);
                 CREATE INDEX IF NOT EXISTS {schema}.records_scope ON records(workspace,kind,id);
                 CREATE VIRTUAL TABLE IF NOT EXISTS {schema}.search USING fts5(id UNINDEXED,text);
                 CREATE TABLE IF NOT EXISTS {schema}.suppressions (
                    workspace TEXT NOT NULL, session TEXT NOT NULL, window TEXT NOT NULL,
                    start INTEGER NOT NULL, end INTEGER NOT NULL,
                    PRIMARY KEY(workspace,session,window,start,end));
                 CREATE TABLE IF NOT EXISTS {schema}.vectors (
                    id TEXT NOT NULL, revision INTEGER NOT NULL, fingerprint TEXT NOT NULL,
                    start INTEGER NOT NULL, end INTEGER NOT NULL,
                    vector TEXT NOT NULL, PRIMARY KEY(id,fingerprint,start,end));
                 CREATE TABLE IF NOT EXISTS {schema}.jobs (
                    id TEXT PRIMARY KEY, revision INTEGER NOT NULL, status TEXT NOT NULL);
                 PRAGMA {schema}.user_version=3;"
            ))?;
        }
        tx.execute_batch(
            "CREATE TABLE IF NOT EXISTS settings(workspace TEXT PRIMARY KEY, body TEXT NOT NULL);
             CREATE TABLE IF NOT EXISTS profiles(id TEXT PRIMARY KEY, body TEXT NOT NULL);
             CREATE TABLE IF NOT EXISTS capture_epochs(workspace TEXT PRIMARY KEY, since TEXT NOT NULL);
             CREATE TABLE IF NOT EXISTS captured_sessions(workspace TEXT NOT NULL, session TEXT NOT NULL,
                 updated_at TEXT NOT NULL, PRIMARY KEY(workspace,session));",
        )?;
        tx.commit()?;
        Ok(Self { connection })
    }

    pub fn settings(&self, workspace_id: &str) -> Result<MemorySettings> {
        read_settings(&self.connection, workspace_id)
    }

    pub fn update_settings(
        &mut self,
        access: &MemoryAccess,
        mut next: MemorySettings,
    ) -> Result<MemorySettings> {
        ensure!(access.management, "management authorization required");
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let current = read_settings(&tx, &access.workspace_id)?;
        ensure!(current.revision == next.revision, "revision_conflict");
        for kind in [&next.explicit, &next.whole_session] {
            for (id, protected) in [
                (kind.shared_profile_id.as_ref(), false),
                (kind.local_profile_id.as_ref(), true),
            ] {
                if let Some(id) = id {
                    let body: Option<String> = tx
                        .query_row("SELECT body FROM profiles WHERE id=?1", [id], |r| r.get(0))
                        .optional()?;
                    let profile: EmbeddingProfile =
                        serde_json::from_str(&body.context("embedding_profile_not_ready")?)?;
                    ensure!(
                        !protected || profile.execution == EmbeddingExecution::ManagedLocal,
                        "protected_profile_must_be_local"
                    );
                }
            }
        }
        if next.whole_session.enabled && !current.whole_session.enabled {
            tx.execute("INSERT INTO capture_epochs VALUES (?1,?2) ON CONFLICT(workspace) DO UPDATE SET since=excluded.since",
                params![access.workspace_id, Utc::now().to_rfc3339()])?;
        }
        next.revision += 1;
        tx.execute("INSERT INTO settings VALUES (?1,?2) ON CONFLICT(workspace) DO UPDATE SET body=excluded.body",
            params![access.workspace_id, serde_json::to_string(&next)?])?;
        tx.commit()?;
        Ok(next)
    }

    pub fn save(&mut self, access: &MemoryAccess, input: SaveMemory) -> Result<MemoryRecord> {
        input.validate()?;
        ensure!(access.allows(&input.scope, input.privacy), "scope_denied");
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        authorize_kind(&tx, access, input.kind)?;
        if !access.management {
            ensure!(
                input.scope == MemoryScope::Workspace(access.workspace_id.clone()),
                "scope_denied"
            );
            ensure!(
                !read_settings(&tx, &access.workspace_id)?
                    .kind(input.kind)
                    .local_only,
                "protected_capture_unavailable: local-only capture requires guarded local execution"
            );
        }
        let source_key = input
            .source
            .as_ref()
            .map(|s| {
                serde_json::to_vec(&(input.scope.key(), input.kind.key(), s))
                    .map(|v| format!("{:x}", Sha256::digest(v)))
            })
            .transpose()?;
        if let Some(key) = &source_key {
            for privacy in [Privacy::Shared, Privacy::LocalOnly] {
                let existing: Option<String> = tx
                    .query_row(
                        &format!(
                            "SELECT body FROM {}.records WHERE source_key=?1",
                            privacy.schema()
                        ),
                        [key],
                        |r| r.get(0),
                    )
                    .optional()?
                    .flatten();
                if let Some(body) = existing {
                    let record: MemoryRecord = serde_json::from_str(&body)?;
                    ensure!(access.allows(&record.scope, record.privacy), "scope_denied");
                    tx.commit()?;
                    return Ok(record);
                }
            }
        }
        if let Some(source) = &input.source {
            ensure!(!suppressed(&tx, &input.scope, source)?, "source_suppressed");
        }
        let now = Utc::now().to_rfc3339();
        let record = MemoryRecord {
            id: Uuid::new_v4().to_string(),
            revision: 1,
            kind: input.kind,
            scope: input.scope,
            privacy: input.privacy,
            text: input.text,
            tags: input.tags,
            source: input.source,
            edited: false,
            created_at: now.clone(),
            updated_at: now,
            indexing_status: "pending".into(),
        };
        insert_record(&tx, &record, source_key.as_deref())?;
        tx.commit()?;
        Ok(record)
    }

    pub fn get(&self, access: &MemoryAccess, id: &str) -> Result<MemoryRecord> {
        let record = find_record(&self.connection, id)?.context("memory_not_found")?;
        // Same response for missing and unauthorized IDs.
        ensure!(
            access.allows(&record.scope, record.privacy),
            "memory_not_found"
        );
        authorize_kind(&self.connection, access, record.kind)?;
        Ok(record)
    }

    pub fn list(&self, access: &MemoryAccess, filter: &MemoryFilter) -> Result<MemoryPage> {
        ensure!(
            filter.query.as_ref().is_none_or(|q| q.len() <= 1024),
            "query_too_large"
        );
        let limit = if filter.limit == 0 {
            50
        } else {
            filter.limit.clamp(1, 100)
        };
        let mut records = Vec::new();
        let settings = read_settings(&self.connection, &access.workspace_id)?;
        let query = filter.query.as_deref().map(fts_query).transpose()?;
        for privacy in [Privacy::Shared, Privacy::LocalOnly] {
            if filter.privacy.is_some_and(|p| p != privacy)
                || (privacy == Privacy::LocalOnly && !access.management)
            {
                continue;
            }
            let schema = privacy.schema();
            let sql = format!(
                "SELECT r.body FROM {schema}.records r WHERE r.body IS NOT NULL
                 AND (r.workspace=?1 OR r.workspace='') AND r.id>?2
                 AND (?3 IS NULL OR r.kind=?3)
                 AND (?4=1 OR (r.kind='explicit' AND ?5=1) OR (r.kind='whole-session' AND ?6=1))
                 AND (?7 IS NULL OR r.id IN (SELECT id FROM {schema}.search WHERE search MATCH ?7))
                 ORDER BY r.id LIMIT ?8"
            );
            let mut stmt = self.connection.prepare(&sql)?;
            let bodies = stmt.query_map(
                params![
                    access.workspace_id,
                    filter.after.as_deref().unwrap_or(""),
                    filter.kind.map(|k| k.key()),
                    access.management,
                    settings.explicit.enabled,
                    settings.whole_session.enabled,
                    query,
                    (limit + 1) as i64
                ],
                |r| r.get::<_, String>(0),
            )?;
            for body in bodies {
                records.push(serde_json::from_str::<MemoryRecord>(&body?)?);
            }
        }
        records.sort_by(|a, b| a.id.cmp(&b.id));
        let more = records.len() > limit;
        records.truncate(limit);
        let next_cursor = more.then(|| records.last().unwrap().id.clone());
        Ok(MemoryPage {
            records,
            next_cursor,
        })
    }

    /// Corrections replace canonical text, not the transcript. The source key
    /// remains stable so reingestion returns the override instead of old text.
    pub fn edit(
        &mut self,
        access: &MemoryAccess,
        id: &str,
        revision: u64,
        text: String,
        tags: Vec<String>,
    ) -> Result<MemoryRecord> {
        ensure!(access.management, "management authorization required");
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut record = managed_record(&tx, access, id, revision)?;
        SaveMemory {
            kind: record.kind,
            scope: record.scope.clone(),
            privacy: record.privacy,
            text: text.clone(),
            tags: tags.clone(),
            source: record.source.clone(),
        }
        .validate()?;
        record.text = text;
        record.tags = tags;
        record.edited = true;
        record.revision += 1;
        record.updated_at = Utc::now().to_rfc3339();
        record.indexing_status = "pending".into();
        suppress_source(&tx, &record, Some(&record.id))?;
        replace_record(&tx, &record)?;
        tx.commit()?;
        Ok(record)
    }

    pub fn delete(&mut self, access: &MemoryAccess, id: &str, revision: u64) -> Result<()> {
        self.delete_many(access, &[(id.to_owned(), revision)])
    }

    /// Preflight every captured revision before deleting anything. A stale
    /// selection cannot partially erase a bulk action and then report failure.
    pub fn delete_many(&mut self, access: &MemoryAccess, targets: &[(String, u64)]) -> Result<()> {
        ensure!(access.management, "management authorization required");
        ensure!(
            !targets.is_empty() && targets.len() <= 1000,
            "invalid_bulk_selection"
        );
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let records = targets
            .iter()
            .map(|(id, revision)| managed_record(&tx, access, id, *revision))
            .collect::<Result<Vec<_>>>()?;
        for record in records {
            suppress_source(&tx, &record, None)?;
            clear_derived(&tx, record.privacy, &record.id)?;
            tx.execute(&format!("UPDATE {}.records SET body=NULL,revision=revision+1 WHERE id=?1 AND body IS NOT NULL",record.privacy.schema()),[&record.id])?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Narrow agent deletion: no elevated management authority, scope widening,
    /// session suppression or protected access, even when given a guessed ID.
    pub fn forget_explicit(
        &mut self,
        access: &MemoryAccess,
        id: &str,
        revision: u64,
    ) -> Result<()> {
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let record = find_record(&tx, id)?.context("memory_not_found")?;
        ensure!(
            record.kind == MemoryKind::Explicit
                && record.privacy == Privacy::Shared
                && record.scope == MemoryScope::Workspace(access.workspace_id.clone()),
            "memory_not_found"
        );
        authorize_kind(&tx, access, record.kind)?;
        ensure!(record.revision == revision, "revision_conflict");
        suppress_source(&tx, &record, None)?;
        clear_derived(&tx, record.privacy, id)?;
        tx.execute(
            "UPDATE main.records SET body=NULL,revision=revision+1 WHERE id=?1",
            [id],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Privacy downgrade requires an explicit local user action for an exact
    /// revision. This API is not exposed to agents or untrusted Remote clients.
    pub fn set_privacy(
        &mut self,
        access: &MemoryAccess,
        id: &str,
        revision: u64,
        privacy: Privacy,
        confirm_declassification: bool,
    ) -> Result<MemoryRecord> {
        ensure!(access.management, "management authorization required");
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut record = managed_record(&tx, access, id, revision)?;
        if record.privacy == privacy {
            return Ok(record);
        }
        ensure!(
            privacy != Privacy::Shared || confirm_declassification,
            "consent_required"
        );
        if privacy == Privacy::LocalOnly && record.source.is_some() {
            // Protect the entire source episode across rechunking/revisions,
            // not just this leaf. Otherwise a later transcript edit could
            // silently republish overlapping protected text as shared memory.
            let mut envelope = record.clone();
            if let Some(source) = &mut envelope.source {
                source.start = 0;
                source.end = i64::MAX as u64;
            }
            suppress_source(&tx, &envelope, Some(&record.id))?;
        }
        // Atomic attached rollback-journal commit: no crash can publish both
        // a stale shared copy and the protected revision.
        let key: Option<String> = tx.query_row(
            &format!(
                "SELECT source_key FROM {}.records WHERE id=?1",
                record.privacy.schema()
            ),
            [id],
            |r| r.get(0),
        )?;
        clear_derived(&tx, record.privacy, id)?;
        tx.execute(
            &format!(
                "DELETE FROM {}.records WHERE id=?1",
                record.privacy.schema()
            ),
            [id],
        )?;
        record.privacy = privacy;
        record.revision += 1;
        record.updated_at = Utc::now().to_rfc3339();
        record.indexing_status = "pending".into();
        insert_record(&tx, &record, key.as_deref())?;
        tx.commit()?;
        Ok(record)
    }
}

pub(super) fn read_settings(connection: &Connection, workspace: &str) -> Result<MemorySettings> {
    let body: Option<String> = connection
        .query_row(
            "SELECT body FROM settings WHERE workspace=?1",
            [workspace],
            |r| r.get(0),
        )
        .optional()?;
    Ok(body
        .map(|s| serde_json::from_str(&s))
        .transpose()?
        .unwrap_or_default())
}

pub(super) fn authorize_kind(
    connection: &Connection,
    access: &MemoryAccess,
    kind: MemoryKind,
) -> Result<()> {
    ensure!(
        access.management
            || read_settings(connection, &access.workspace_id)?
                .kind(kind)
                .enabled,
        "memory_disabled"
    );
    Ok(())
}

pub(super) fn find_record(connection: &Connection, id: &str) -> Result<Option<MemoryRecord>> {
    for privacy in [Privacy::Shared, Privacy::LocalOnly] {
        let body: Option<String> = connection
            .query_row(
                &format!("SELECT body FROM {}.records WHERE id=?1", privacy.schema()),
                [id],
                |r| r.get(0),
            )
            .optional()?
            .flatten();
        if let Some(body) = body {
            return Ok(Some(serde_json::from_str(&body)?));
        }
    }
    Ok(None)
}

fn managed_record(
    connection: &Connection,
    access: &MemoryAccess,
    id: &str,
    revision: u64,
) -> Result<MemoryRecord> {
    let record = find_record(connection, id)?.context("memory_not_found")?;
    ensure!(
        access.allows(&record.scope, record.privacy),
        "memory_not_found"
    );
    ensure!(record.revision == revision, "revision_conflict");
    Ok(record)
}

/// Suppress rechunked/revised copies and immediately invalidate already indexed
/// overlapping chunks. Keep only the exact edited override, if one was supplied.
fn suppress_source(
    tx: &Transaction<'_>,
    record: &MemoryRecord,
    keep_id: Option<&str>,
) -> Result<()> {
    let Some(source) = &record.source else {
        return Ok(());
    };
    for privacy in [Privacy::Shared, Privacy::LocalOnly] {
        let schema = privacy.schema();
        tx.execute(
            &format!("INSERT OR IGNORE INTO {schema}.suppressions VALUES (?1,?2,?3,?4,?5)"),
            params![
                record.scope.key(),
                source.session_id,
                source.window_id,
                i64::try_from(source.start)?,
                i64::try_from(source.end)?
            ],
        )?;
        let mut stmt = tx.prepare(&format!(
            "SELECT id FROM {schema}.records WHERE workspace=?1 AND body IS NOT NULL
             AND json_extract(body,'$.source.sessionId')=?2 AND json_extract(body,'$.source.windowId')=?3
             AND json_extract(body,'$.source.start')<?5 AND json_extract(body,'$.source.end')>?4"))?;
        let ids: Vec<String> = stmt
            .query_map(
                params![
                    record.scope.key(),
                    source.session_id,
                    source.window_id,
                    i64::try_from(source.start)?,
                    i64::try_from(source.end)?
                ],
                |r| r.get(0),
            )?
            .collect::<rusqlite::Result<_>>()?;
        for id in ids {
            if keep_id == Some(id.as_str()) {
                continue;
            }
            clear_derived(tx, privacy, &id)?;
            tx.execute(
                &format!("UPDATE {schema}.records SET body=NULL,revision=revision+1 WHERE id=?1"),
                [id],
            )?;
        }
    }
    Ok(())
}

pub(super) fn suppressed(
    connection: &Connection,
    scope: &MemoryScope,
    source: &MemorySource,
) -> Result<bool> {
    for privacy in [Privacy::Shared, Privacy::LocalOnly] {
        let found: bool = connection.query_row(&format!(
            "SELECT EXISTS(SELECT 1 FROM {}.suppressions WHERE workspace=?1 AND session=?2 AND window=?3 AND start<?5 AND end>?4)", privacy.schema()),
            params![scope.key(), source.session_id, source.window_id, i64::try_from(source.start)?, i64::try_from(source.end)?], |r| r.get(0))?;
        if found {
            return Ok(true);
        }
    }
    Ok(false)
}

pub(super) fn insert_record(
    tx: &Transaction<'_>,
    record: &MemoryRecord,
    source_key: Option<&str>,
) -> Result<()> {
    let schema = record.privacy.schema();
    tx.execute(
        &format!("INSERT INTO {schema}.records VALUES (?1,?2,?3,?4,?5,?6)"),
        params![
            record.id,
            i64::try_from(record.revision)?,
            record.scope.key(),
            record.kind.key(),
            serde_json::to_string(record)?,
            source_key
        ],
    )?;
    insert_derived(tx, record)
}

fn replace_record(tx: &Transaction<'_>, record: &MemoryRecord) -> Result<()> {
    clear_derived(tx, record.privacy, &record.id)?;
    tx.execute(
        &format!(
            "UPDATE {}.records SET body=?1,revision=?2 WHERE id=?3",
            record.privacy.schema()
        ),
        params![
            serde_json::to_string(record)?,
            i64::try_from(record.revision)?,
            record.id
        ],
    )?;
    insert_derived(tx, record)
}

fn insert_derived(tx: &Transaction<'_>, record: &MemoryRecord) -> Result<()> {
    let schema = record.privacy.schema();
    tx.execute(
        &format!("INSERT INTO {schema}.search VALUES (?1,?2)"),
        params![record.id, record.text],
    )?;
    tx.execute(
        &format!("INSERT INTO {schema}.jobs VALUES (?1,?2,'pending')"),
        params![record.id, i64::try_from(record.revision)?],
    )?;
    Ok(())
}

pub(super) fn clear_derived(tx: &Transaction<'_>, privacy: Privacy, id: &str) -> Result<()> {
    for table in ["search", "vectors", "jobs"] {
        tx.execute(
            &format!("DELETE FROM {}.{table} WHERE id=?1", privacy.schema()),
            [id],
        )?;
    }
    Ok(())
}

fn fts_query(query: &str) -> Result<String> {
    let terms: Vec<String> = query
        .split_whitespace()
        .take(32)
        .map(|s| format!("\"{}\"", s.replace('"', "\"\"")))
        .collect();
    if terms.is_empty() {
        bail!("empty_search_query");
    }
    Ok(terms.join(" AND "))
}
```

#### `Harness/agents/supervisor.rs`
```rust
//! Backend-facing owner of Agent Group runtimes.
//!
//! The backend replaces the group when the
//! session or agent mode changes, hands tools an `AgentGroupHandle`, and
//! reads frontend projections. It never sees
//! scheduler state or member coordinators.

use std::sync::Arc;

use anyhow::{Result, anyhow};

use crate::model::{AgentGroupItem, AgentTaskItem};

use super::{
    group::{AgentGroupCheckpoint, AgentGroupPolicy, AgentGroupRuntime, ChangeListener},
    handle::AgentGroupHandle,
    member::CoordinatorLauncher,
    runtime::AgentRuntimeFactory,
};

#[derive(Clone)]
pub(crate) struct AgentGroupSupervisor {
    active: AgentGroupRuntime,
    handle: AgentGroupHandle,
}

impl AgentGroupSupervisor {
    pub(crate) fn new(factory: AgentRuntimeFactory, policy: AgentGroupPolicy) -> Self {
        let active =
            AgentGroupRuntime::new(Arc::new(CoordinatorLauncher::new(factory.clone())), policy);
        Self {
            handle: AgentGroupHandle::new(active.clone(), factory),
            active,
        }
    }

    /// Called on every group change, from member threads included.
    pub(crate) fn set_change_listener(&self, listener: ChangeListener) {
        self.active.set_change_listener(listener);
    }

    /// Applies group behavior settings to the active group.
    pub(crate) fn set_policy(&self, policy: AgentGroupPolicy) {
        self.active.set_policy(policy);
    }

    /// Stops every member and starts an empty group, so a new session or
    /// agent mode never inherits stale agents.
    pub(crate) fn replace_active_group(&self) {
        self.active.replace_group();
        self.handle.reset_group_context();
    }

    pub(crate) fn restore_checkpoint(&self, checkpoint: AgentGroupCheckpoint) -> Result<()> {
        self.handle.reset_group_context();
        self.active.restore_checkpoint(checkpoint)
    }

    pub(crate) fn cancel_group(&self) {
        self.active.cancel_group();
    }

    pub(crate) fn handle(&self) -> AgentGroupHandle {
        self.handle.clone()
    }

    pub(crate) fn task_items(&self) -> Vec<AgentTaskItem> {
        self.active.task_items()
    }

    pub(crate) fn group_item(&self) -> AgentGroupItem {
        self.active.group_item()
    }

    /// Queues a message the user typed to one member.
    pub(crate) fn message(&self, agent_id: &str, message: String) -> Result<()> {
        self.active.steer(parse_id(agent_id)?, message).map(|_| ())
    }

    /// Removes one member (stopping it first), or every stopped member when
    /// `agent_id` is `None`.
    pub(crate) fn remove(&self, agent_id: Option<&str>) -> Result<()> {
        match agent_id {
            Some(id) => self.active.remove(parse_id(id)?),
            None => {
                self.active.remove_stopped();
                Ok(())
            }
        }
    }

    /// Stops one member, or every member when `agent_id` is `None`.
    pub(crate) fn stop(&self, agent_id: Option<&str>) -> Result<()> {
        match agent_id {
            Some(id) => self.active.stop(parse_id(id)?),
            None => {
                self.active.stop_all();
                Ok(())
            }
        }
    }
}

fn parse_id(value: &str) -> Result<super::AgentId> {
    value
        .parse()
        .map_err(|_| anyhow!("invalid agent id: {value}"))
}
```

#### `Harness/memory/types.rs`
```rust
//! Serializable memory contracts, validation and deliberately narrow authority.

use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum MemoryKind {
    Explicit,
    WholeSession,
}

impl MemoryKind {
    pub(super) fn key(self) -> &'static str {
        match self {
            Self::Explicit => "explicit",
            Self::WholeSession => "whole-session",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Privacy {
    Shared,
    LocalOnly,
}

impl Privacy {
    pub(super) fn schema(self) -> &'static str {
        match self {
            Self::Shared => "main",
            Self::LocalOnly => "protected",
        }
    }
}

/// Scope is assigned/intersected by the host, never trusted from a model.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "workspaceId", rename_all = "kebab-case")]
pub enum MemoryScope {
    Workspace(String),
    UserGlobal,
}

impl MemoryScope {
    pub(super) fn key(&self) -> &str {
        match self {
            Self::Workspace(id) => id,
            Self::UserGlobal => "",
        }
    }
}

/// Only a locally authorized user-management host may construct management
/// authority. Do not derive this from a remote request or chat-provider label.
#[derive(Debug, Clone)]
pub struct MemoryAccess {
    pub(super) workspace_id: String,
    pub(super) management: bool,
}

impl MemoryAccess {
    pub fn local_management(workspace_id: String) -> Result<Self> {
        ensure!(!workspace_id.is_empty(), "workspace identity is required");
        Ok(Self {
            workspace_id,
            management: true,
        })
    }
    /// Protected model recall is unavailable until all retained-context and
    /// background egress guards are implemented; unknown providers fail closed.
    pub fn shared_consumer(workspace_id: String) -> Result<Self> {
        let mut access = Self::local_management(workspace_id)?;
        access.management = false;
        Ok(access)
    }
    pub(super) fn allows(&self, scope: &MemoryScope, privacy: Privacy) -> bool {
        (privacy == Privacy::Shared || self.management)
            && (scope == &MemoryScope::UserGlobal
                || scope == &MemoryScope::Workspace(self.workspace_id.clone()))
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct KindSettings {
    pub enabled: bool,
    pub local_only: bool,
    pub shared_profile_id: Option<String>,
    pub local_profile_id: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MemorySettings {
    pub revision: u64,
    pub explicit: KindSettings,
    pub whole_session: KindSettings,
}

impl MemorySettings {
    pub fn kind(&self, kind: MemoryKind) -> &KindSettings {
        match kind {
            MemoryKind::Explicit => &self.explicit,
            MemoryKind::WholeSession => &self.whole_session,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MemorySource {
    pub session_id: String,
    pub window_id: String,
    pub source_revision: String,
    pub start: u64,
    pub end: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemoryRecord {
    pub id: String,
    pub revision: u64,
    pub kind: MemoryKind,
    pub scope: MemoryScope,
    pub privacy: Privacy,
    pub text: String,
    pub tags: Vec<String>,
    pub source: Option<MemorySource>,
    pub edited: bool,
    pub created_at: String,
    pub updated_at: String,
    pub indexing_status: String,
}

#[derive(Debug, Clone)]
pub struct SaveMemory {
    pub kind: MemoryKind,
    pub scope: MemoryScope,
    pub privacy: Privacy,
    pub text: String,
    pub tags: Vec<String>,
    pub source: Option<MemorySource>,
}

impl SaveMemory {
    pub(super) fn validate(&self) -> Result<()> {
        ensure!(
            !self.text.trim().is_empty() && self.text.len() <= 128 * 1024,
            "memory text must contain 1..131072 bytes"
        );
        ensure!(
            self.tags.len() <= 32 && self.tags.iter().all(|s| s.len() <= 128),
            "invalid memory tags"
        );
        if let MemoryScope::Workspace(id) = &self.scope {
            ensure!(
                !id.is_empty() && id.len() <= 256,
                "invalid workspace identity"
            );
        }
        ensure!(
            self.kind != MemoryKind::WholeSession || self.source.is_some(),
            "session memory requires provenance"
        );
        if let Some(source) = &self.source {
            ensure!(
                !source.session_id.is_empty()
                    && !source.source_revision.is_empty()
                    && source.start <= source.end,
                "invalid source provenance"
            );
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Default)]
pub struct MemoryFilter {
    pub kind: Option<MemoryKind>,
    pub privacy: Option<Privacy>,
    pub query: Option<String>,
    pub after: Option<String>,
    pub limit: usize,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MemoryPage {
    pub records: Vec<MemoryRecord>,
    pub next_cursor: Option<String>,
}
```

#### `Harness/agents/group/worker.rs`
```rust
//! The member thread: owns one runner, executes inbox messages one at a
//! time, and promotes results into shared group state.
//!
//! The thread idles between messages so the member keeps its context, and
//! exits when the member is stopped or its group generation is replaced.

use std::{
    panic::{AssertUnwindSafe, catch_unwind},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use anyhow::anyhow;

use crate::{
    agents::{
        AgentId,
        member::{AgentRole, MemberProgress, MemberRunner, MemberStatus, RunOutcome, RunReport},
        task::{AgentTaskId, AgentTaskStatus},
    },
    core::Usage,
    model::AgentActivityKind,
};

use super::{runtime::GroupShared, state::GroupRuntimeState};

const IDLE_RECHECK: Duration = Duration::from_secs(1);

pub(super) struct MemberThread {
    pub shared: Arc<GroupShared>,
    pub generation: u64,
    pub member: AgentId,
    pub runner: Box<dyn MemberRunner>,
}

impl MemberThread {
    pub(super) fn run(mut self) {
        while let Some((task_id, input, cancel)) = self.next_message() {
            self.shared.changed();
            let shared = self.shared.clone();
            let generation = self.generation;
            let member = self.member;
            let (result, panicked) = match catch_unwind(AssertUnwindSafe(|| {
                self.runner
                    .run(&input, cancel.clone(), &mut |progress| match progress {
                        MemberProgress::Usage { usage, event_key } => {
                            record_usage(&shared, generation, member, task_id, event_key, usage)
                        }
                        MemberProgress::Event { kind, detail } => {
                            record_member_event(&shared, generation, member, task_id, kind, &detail)
                        }
                        MemberProgress::Tool { name, detail } => {
                            record_tool(&shared, generation, member, name, &detail)
                        }
                    })
            })) {
                Ok(result) => (result, false),
                // A runner that unwound may hold broken state: retire it.
                Err(_) => (Err(anyhow!("agent worker panicked")), true),
            };
            if !self.finish(task_id, &cancel, result, panicked) {
                return;
            }
            self.shared.changed();
            if panicked {
                return;
            }
        }
    }

    /// Blocks until a message is queued. Returns `None` when this thread
    /// should exit.
    fn next_message(&self) -> Option<(AgentTaskId, String, Arc<AtomicBool>)> {
        let mut state = self.shared.lock();
        loop {
            if !self.owns(&state) {
                return None;
            }
            let message = {
                let slot = state.slots.get_mut(&self.member)?;
                if slot.stop {
                    return None;
                }
                slot.inbox.pop_front()
            };
            if let Some((task_id, input)) = message {
                let cancel = Arc::new(AtomicBool::new(false));
                if let Some(slot) = state.slots.get_mut(&self.member) {
                    slot.running = Some((task_id, cancel.clone()));
                }
                if let Some(task) = state.group.task_mut(task_id) {
                    task.status = AgentTaskStatus::Running;
                }
                if let Some(member) = state.group.member_mut(self.member) {
                    member.status = MemberStatus::Running;
                    member.activity_state = "reasoning".into();
                    member.current_task = Some(task_id);
                }
                state.group.record_event(
                    Some(self.member),
                    Some(task_id),
                    "task_started",
                    "Member began its assigned task",
                );
                return Some((task_id, input, cancel));
            }
            state = self.shared.wait(state, IDLE_RECHECK);
        }
    }

    /// Records a run result. Returns false when the thread must exit.
    fn finish(
        &self,
        task_id: AgentTaskId,
        cancel: &AtomicBool,
        result: anyhow::Result<RunReport>,
        panicked: bool,
    ) -> bool {
        let mut state = self.shared.lock();
        if !self.owns(&state) {
            return false;
        }
        let queued = state.slots.get_mut(&self.member).map(|slot| {
            slot.running = None;
            !slot.inbox.is_empty() && !slot.stop
        });
        let Some(member) = state.group.member_mut(self.member) else {
            return false;
        };
        let role = member.role;
        member.current_task = None;
        if member.status != MemberStatus::Stopped {
            member.status = if panicked {
                MemberStatus::Stopped
            } else if queued == Some(true) {
                MemberStatus::Running
            } else {
                MemberStatus::Idle
            };
        }
        let Some(task) = state.group.task_mut(task_id) else {
            return true;
        };
        // Stop and cancelled waits settle the task themselves; their late
        // results are dropped and never announced.
        if task.status != AgentTaskStatus::Running {
            return true;
        }
        match result {
            Ok(report) => {
                task.status = completed_status(role, report.outcome);
                task.outcome = Some(report.outcome.as_str().into());
                task.summary = Some(report.summary);
            }
            Err(error) => {
                let cancelled = cancel.load(Ordering::Acquire);
                task.status = if cancelled {
                    AgentTaskStatus::Cancelled
                } else {
                    AgentTaskStatus::Failed
                };
                task.outcome = Some(task.status.as_str().into());
                task.summary = Some(if cancelled {
                    "cancelled".into()
                } else {
                    error.to_string()
                });
            }
        }
        let task = task.clone();
        if let Some(member) = state.group.member_mut(self.member) {
            member.activity_state = match task.status {
                AgentTaskStatus::Failed => "failed",
                AgentTaskStatus::Cancelled => "cancelled",
                _ if task.outcome.as_deref() == Some("paused") => "waiting_for_input",
                _ if queued == Some(true) => "queued",
                _ => "completed",
            }
            .into();
        }
        let kind = if matches!(
            task.status,
            AgentTaskStatus::Failed | AgentTaskStatus::Cancelled
        ) {
            AgentActivityKind::Failed
        } else {
            AgentActivityKind::Finished
        };
        state.group.record(
            Some(self.member),
            None,
            kind,
            None,
            task.summary.as_deref().unwrap_or(task.status.as_str()),
        );
        if matches!(
            task.status,
            AgentTaskStatus::Reported | AgentTaskStatus::Verified | AgentTaskStatus::Done
        ) && let Some(summary) = task.summary.as_deref()
        {
            state.group.promote_finding(self.member, task_id, summary);
        }
        state.group.record_event(
            Some(self.member),
            Some(task_id),
            match task.status {
                AgentTaskStatus::Failed => "task_failed",
                AgentTaskStatus::Cancelled => "task_cancelled",
                _ => "task_completed",
            },
            task.summary.as_deref().unwrap_or(task.status.as_str()),
        );
        true
    }

    fn owns(&self, state: &GroupRuntimeState) -> bool {
        state.group.generation == self.generation
    }
}

fn completed_status(role: AgentRole, outcome: RunOutcome) -> AgentTaskStatus {
    match (outcome, role) {
        (RunOutcome::Completed, AgentRole::Verifier) => AgentTaskStatus::Verified,
        (RunOutcome::Completed, AgentRole::Implementer) => AgentTaskStatus::NeedsVerification,
        (RunOutcome::Completed, AgentRole::Researcher) => AgentTaskStatus::Reported,
        (RunOutcome::CompletedUnverified, _) => AgentTaskStatus::NeedsVerification,
        (RunOutcome::Paused, _) => AgentTaskStatus::Reported,
    }
}

fn record_tool(shared: &GroupShared, generation: u64, member: AgentId, name: &str, detail: &str) {
    {
        let mut state = shared.lock();
        if state.group.generation != generation {
            return;
        }
        let text = if detail.is_empty() { name } else { detail };
        state.group.record(
            Some(member),
            None,
            AgentActivityKind::Tool,
            Some(name.to_owned()),
            text,
        );
        let task = state
            .group
            .member(member)
            .and_then(|entry| entry.current_task);
        state
            .group
            .record_event(Some(member), task, "tool_started", text);
    }
    shared.changed();
}

/// Accrues the provider's canonical usage report exactly once.
fn record_usage(
    shared: &GroupShared,
    generation: u64,
    member: AgentId,
    task_id: AgentTaskId,
    event_key: &str,
    usage: &Usage,
) {
    let mut state = shared.lock();
    if state.group.generation != generation {
        return;
    }
    let event_key = format!("{member}:{task_id}:{event_key}");
    if !state.group.record_usage_once(event_key.clone()) {
        return;
    }
    state.group.usage.accumulate(usage);
    if let Some(task) = state.group.task_mut(task_id) {
        task.usage.accumulate(usage);
    }
    state.group.record_event(
        Some(member),
        Some(task_id),
        "usage",
        &format!(
            "{event_key}: {} output tokens",
            usage.output_tokens.unwrap_or(0)
        ),
    );
    drop(state);
    shared.changed();
}

fn record_member_event(
    shared: &GroupShared,
    generation: u64,
    member: AgentId,
    task_id: AgentTaskId,
    kind: &str,
    detail: &str,
) {
    let mut state = shared.lock();
    if state.group.generation != generation {
        return;
    }
    if let Some(member_state) = state.group.member_mut(member) {
        member_state.activity_state = match kind {
            "reasoning_started" | "tool_finished" | "tool_failed" | "tool_suppressed" => {
                "reasoning"
            }
            "tool_started" => "tool_call",
            "provider_activity" => "provider_activity",
            _ => kind,
        }
        .into();
    }
    state
        .group
        .record_event(Some(member), Some(task_id), kind, detail);
    drop(state);
    shared.changed();
}
```

#### `Harness/agents/group/workspace.rs`
```rust
//! Workspace write policy for group members.
//!
//! Enforcement is currently admission-time only; a runtime write lease at the
//! mutating-tool boundary is a later stage.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum WritePolicy {
    PrimaryOnly,
    SingleWriter,
    IsolatedWorktree,
}
```

## D. UNVERIFIED
- U-05-01 Memory tool JSON schemas (`memory_*` tools) are in Ch03 §15 (`definitions.rs`) / `tools/memory.rs`; not re-derived here.
- U-05-02 Exact MiniLM artifact URLs/hashes: in `model_install.rs` (§C); not independently validated.
- U-05-03 `AgentGroupSettings` JSON fields (Ch01 model) and the group status enum strings are not restated here.
- U-05-04 Scheduler fairness and worker-thread teardown ordering: read from `group/scheduler.rs`/`worker.rs` source only; no runtime verification.
