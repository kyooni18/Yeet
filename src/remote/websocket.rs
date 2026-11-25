use std::{
    collections::{HashMap, HashSet, VecDeque},
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, mpsc},
    thread,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail};
use axum::extract::ws::{Message, WebSocket};
use serde_json::{Map, Value, json};
use tokio::sync::{broadcast, oneshot};

use crate::{
    background::{BackgroundConnection, Wake},
    core::ImageAttachment,
    model::{BridgeEnvelope, BridgeState, ConversationEntry, ConversationKind, FrontendCommand},
};

use super::ui_host::{
    application_messages, composer_message, configure_composer_host, conversation_message,
    settings_message,
};

use super::protocol::{
    ClientMessage, REMOTE_PROTOCOL_VERSION, ServerMessage, decode_client_message,
    negotiate_version, validate_exact_version,
};

const EVENT_HISTORY_LIMIT: usize = 1024;
/// Replay exists for a brief reconnect, not as an archive. Sequenced messages
/// can carry a whole transcript, so the count limit alone would let one long
/// session pin hundreds of megabytes per connected client. Evicting past the
/// count limit only costs a resuming client a fresh snapshot, which
/// `resume_plan` already serves.
const EVENT_HISTORY_BYTES: usize = 8 * 1024 * 1024;
const CLIENT_RUNTIME_TTL: Duration = Duration::from_secs(15 * 60);
const CLIENT_HELLO_TIMEOUT: Duration = Duration::from_secs(10);
const WEBSOCKET_SEND_TIMEOUT: Duration = Duration::from_secs(8);
const BACKEND_COMMAND_DELIVERY_TIMEOUT: Duration = Duration::from_secs(12);
const SESSION_AFFINITY_TIMEOUT: Duration = Duration::from_secs(10);
// Commands and backend events wake the runtime loop directly; this only bounds
// idle polling when no work is pending.
const RUNTIME_LOOP_IDLE_WAIT: Duration = Duration::from_millis(100);
const ATTACHMENT_TTL: Duration = Duration::from_secs(15 * 60);
const MAX_PENDING_ATTACHMENTS: usize = 64;
const MAX_PENDING_ATTACHMENT_BYTES: usize = 64 * 1024 * 1024;
const MAX_ATTACHMENTS_PER_SUBMIT: usize = 8;
pub(crate) const MAX_REMOTE_ATTACHMENT_BYTES: usize = 20 * 1024 * 1024;
const MAX_SUBMIT_ATTACHMENT_BYTES: usize = MAX_REMOTE_ATTACHMENT_BYTES;
const REMOTE_FILE_CONTEXT_OPEN: &str = "\n\n<yeet_remote_files>";
const REMOTE_FILE_CONTEXT_CLOSE: &str = "</yeet_remote_files>";

type ClientRuntimeKey = (PathBuf, String);

struct PendingRemoteAttachment {
    media_type: String,
    bytes: Vec<u8>,
    name: Option<String>,
    byte_len: usize,
    created_at: Instant,
}

pub(crate) struct RemoteHub {
    clients: Mutex<HashMap<ClientRuntimeKey, Arc<RemoteClientRuntime>>>,
    attachments: Arc<Mutex<HashMap<String, PendingRemoteAttachment>>>,
}

impl RemoteHub {
    pub(crate) fn new() -> Self {
        Self {
            clients: Mutex::new(HashMap::new()),
            attachments: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    pub(crate) fn store_attachment(
        &self,
        media_type: String,
        bytes: Vec<u8>,
        name: Option<String>,
    ) -> Result<String> {
        let byte_len = bytes.len();
        if byte_len > MAX_REMOTE_ATTACHMENT_BYTES {
            return Err(anyhow!("attachment exceeds the 20 MiB limit"));
        }

        let now = Instant::now();
        let mut attachments = self
            .attachments
            .lock()
            .map_err(|_| anyhow!("remote attachment store lock poisoned"))?;
        prune_attachments(&mut attachments, now);

        loop {
            let total = attachments
                .values()
                .map(|value| value.byte_len)
                .sum::<usize>();
            if attachments.len() < MAX_PENDING_ATTACHMENTS
                && total.saturating_add(byte_len) <= MAX_PENDING_ATTACHMENT_BYTES
            {
                break;
            }

            let Some(oldest) = attachments
                .iter()
                .min_by_key(|(_, value)| value.created_at)
                .map(|(id, _)| id.clone())
            else {
                return Err(anyhow!("remote attachment cache capacity exceeded"));
            };
            attachments.remove(&oldest);
        }

        let id = uuid::Uuid::new_v4().to_string();
        attachments.insert(
            id.clone(),
            PendingRemoteAttachment {
                media_type,
                bytes,
                name,
                byte_len,
                created_at: now,
            },
        );
        Ok(id)
    }

    pub(crate) fn remove_attachment(&self, id: &str) -> Result<bool> {
        let mut attachments = self
            .attachments
            .lock()
            .map_err(|_| anyhow!("remote attachment store lock poisoned"))?;
        prune_attachments(&mut attachments, Instant::now());
        Ok(attachments.remove(id).is_some())
    }

    pub(crate) fn resolve_workspace(&self, requested: Option<&str>) -> Result<PathBuf> {
        let requested = requested.map(str::trim).filter(|value| !value.is_empty());
        let home = dirs::home_dir().ok_or_else(|| {
            anyhow!("home directory is unavailable; use an absolute workspace path")
        })?;
        let mut path = match requested {
            None | Some("~") => home.clone(),
            Some(value) if value.starts_with("~/") || value.starts_with("~\\") => {
                home.join(&value[2..])
            }
            Some(value) => PathBuf::from(value),
        };
        if !path.is_absolute() {
            path = home.join(path);
        }
        let path = path
            .canonicalize()
            .with_context(|| format!("resolve Remote workspace {}", path.display()))?;
        if !path.is_dir() {
            return Err(anyhow!(
                "Remote workspace is not a directory: {}",
                path.display()
            ));
        }
        Ok(path)
    }

    fn runtime(&self, workspace: &Path, client_id: &str) -> Result<Arc<RemoteClientRuntime>> {
        let key = (workspace.to_path_buf(), client_id.to_owned());
        {
            let now = Instant::now();
            let mut clients = self.lock_clients();
            clients.retain(|_, runtime| {
                Arc::strong_count(runtime) > 1
                    || runtime.is_streaming()
                    || now.duration_since(runtime.last_touched()) < CLIENT_RUNTIME_TTL
            });
            if let Some(runtime) = clients.get(&key) {
                runtime.touch();
                return Ok(Arc::clone(runtime));
            }
        }
        // Backend construction can touch workspace/session metadata. Keep it
        // outside the client registry lock so one new client never stalls others.
        let runtime = Arc::new(RemoteClientRuntime::spawn(
            workspace,
            Arc::clone(&self.attachments),
        )?);
        let mut clients = self.lock_clients();
        if let Some(existing) = clients.get(&key) {
            // A concurrent reconnect of the same client won the race.
            existing.touch();
            return Ok(Arc::clone(existing));
        }
        clients.insert(key, Arc::clone(&runtime));
        Ok(runtime)
    }

    fn lock_clients(
        &self,
    ) -> std::sync::MutexGuard<'_, HashMap<ClientRuntimeKey, Arc<RemoteClientRuntime>>> {
        self.clients
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }
}

fn take_attachments(
    store: &Mutex<HashMap<String, PendingRemoteAttachment>>,
    ids: &[String],
) -> Result<Vec<(String, PendingRemoteAttachment)>> {
    if ids.len() > MAX_ATTACHMENTS_PER_SUBMIT {
        return Err(anyhow!(
            "at most {MAX_ATTACHMENTS_PER_SUBMIT} attachments may be attached to one message"
        ));
    }

    let mut seen = HashSet::new();
    if ids.iter().any(|id| !seen.insert(id.as_str())) {
        return Err(anyhow!("duplicate Remote attachment ID"));
    }

    let mut attachments = store
        .lock()
        .map_err(|_| anyhow!("remote attachment store lock poisoned"))?;
    prune_attachments(&mut attachments, Instant::now());

    let mut total = 0usize;
    for id in ids {
        let Some(value) = attachments.get(id) else {
            return Err(anyhow!("Remote attachment is missing or expired: {id}"));
        };
        total = total.saturating_add(value.byte_len);
    }
    if total > MAX_SUBMIT_ATTACHMENT_BYTES {
        return Err(anyhow!("combined attachments exceed 20 MiB"));
    }

    let mut resolved = Vec::with_capacity(ids.len());
    for id in ids {
        if let Some(value) = attachments.remove(id) {
            resolved.push((id.clone(), value));
        }
    }
    Ok(resolved)
}

fn prune_attachments(attachments: &mut HashMap<String, PendingRemoteAttachment>, now: Instant) {
    attachments.retain(|_, value| now.duration_since(value.created_at) < ATTACHMENT_TTL);
}

pub(super) struct RuntimeShared {
    pub(super) theme_cache: crate::theme::ThemeProjectionCache,
    pub(super) state: BridgeState,
    sequence: u64,
    history: VecDeque<ServerMessage>,
    history_bytes: usize,
    last_touched: Instant,
}

pub(super) enum RuntimeControl {
    Command {
        command: FrontendCommand,
        completion: oneshot::Sender<Result<(), String>>,
    },
    ShellAction {
        action: crate::shared_ui::shell::ShellAction,
        request_id: Option<String>,
        completion: oneshot::Sender<Result<(), String>>,
    },
    AgentAction {
        action: crate::shared_ui::agents::AgentAction,
        request_id: Option<String>,
        completion: oneshot::Sender<Result<(), String>>,
    },
    ConversationAction {
        action: crate::shared_ui::conversation::ConversationAction,
        request_id: Option<String>,
        completion: oneshot::Sender<Result<(), String>>,
    },
    ComposerAction {
        action: crate::shared_ui::composer::ComposerAction,
        request_id: Option<String>,
        completion: oneshot::Sender<Result<(), String>>,
    },
    ToolbarAction {
        action: crate::shared_ui::toolbar::ToolbarAction,
        request_id: Option<String>,
        completion: oneshot::Sender<Result<(), String>>,
    },
    SettingsAction {
        action: crate::shared_ui::settings::SettingsAction,
        request_id: Option<String>,
        completion: oneshot::Sender<Result<(), String>>,
    },
    HomeAction {
        action: crate::shared_ui::home::HomeAction,
        request_id: Option<String>,
        completion: oneshot::Sender<Result<(), String>>,
    },
    DiffAction {
        action: crate::shared_ui::diff::DiffAction,
        request_id: Option<String>,
        completion: oneshot::Sender<Result<(), String>>,
    },
    Shutdown,
}

struct ResumePlan {
    sequence: u64,
    revision: u64,
    session_id: Option<String>,
    resumed: bool,
    replay: Vec<ServerMessage>,
    snapshot: Option<BridgeState>,
}

struct RemoteClientRuntime {
    shared: Arc<Mutex<RuntimeShared>>,
    commands: mpsc::Sender<RuntimeControl>,
    wake: Wake,
    events: broadcast::Sender<ServerMessage>,
    thread: Mutex<Option<thread::JoinHandle<()>>>,
    ui: Arc<Mutex<crate::shared_ui::application_session::ApplicationSession>>,
}

impl RemoteClientRuntime {
    fn spawn(
        workspace: &Path,
        attachments: Arc<Mutex<HashMap<String, PendingRemoteAttachment>>>,
    ) -> Result<Self> {
        // Use the same workspace daemon as the TUI. An independent service
        // would restore a live session from disk and mark its running turn
        // orphaned, potentially overwriting the actual owner's transcript.
        let wake = Wake::new();
        let mut service =
            BackgroundConnection::connect_with_wake(workspace, None, Some(wake.clone()))?;
        let mut initial_state = await_initial_state(&mut service, &wake)?;
        let mut theme_cache = crate::theme::ThemeProjectionCache::default();
        theme_cache.hydrate(&mut initial_state.runtime_settings);
        let mut application =
            crate::shared_ui::application_session::ApplicationSession::new(&initial_state);
        configure_composer_host(
            &mut application,
            &initial_state,
            Some(workspace.to_string_lossy().into_owned()),
        );
        let mut git = crate::harness::resources::GitRefresh::default();
        git.refresh_git(workspace, false);
        application.update_home_content(crate::shared_ui::home::WorkspaceContent::collect(
            &initial_state,
            &crate::shared_ui::home::RecentViews::default(),
            &git.snapshot,
        ));
        let ui = Arc::new(Mutex::new(application));
        let thread_ui = Arc::clone(&ui);
        let shared = Arc::new(Mutex::new(RuntimeShared {
            theme_cache,
            state: initial_state,
            sequence: 0,
            history: VecDeque::new(),
            history_bytes: 0,
            last_touched: Instant::now(),
        }));
        let (events, _) = broadcast::channel(EVENT_HISTORY_LIMIT);
        let (commands, command_rx) = mpsc::channel();
        let thread_shared = Arc::clone(&shared);
        let thread_events = events.clone();
        let thread_wake = wake.clone();
        let thread_workspace = workspace.to_path_buf();
        let thread = thread::Builder::new()
            .name("yeet-remote-semantic-client".into())
            .spawn(move || {
                runtime_loop(
                    service,
                    command_rx,
                    thread_shared,
                    thread_events,
                    thread_wake,
                    thread_ui,
                    thread_workspace,
                    git,
                    attachments,
                );
            })
            .context("start semantic Remote client runtime")?;
        Ok(Self {
            shared,
            commands,
            wake,
            events,
            thread: Mutex::new(Some(thread)),
            ui,
        })
    }

    fn ui_messages(&self) -> Result<[ServerMessage; 7]> {
        let ui = self
            .ui
            .lock()
            .map_err(|_| anyhow!("remote UI state lock poisoned"))?;
        Ok(application_messages(ui.projection(), None, None))
    }

    async fn apply_ui(
        &self,
        action: crate::shared_ui::shell::ShellAction,
        request_id: Option<String>,
    ) -> Result<()> {
        self.touch();
        let (completion, result) = oneshot::channel();
        self.commands
            .send(RuntimeControl::ShellAction {
                action,
                request_id,
                completion,
            })
            .map_err(|_| anyhow!("semantic Remote runtime is no longer available"))?;
        self.wake.notify();
        match tokio::time::timeout(BACKEND_COMMAND_DELIVERY_TIMEOUT, result).await {
            Ok(Ok(Ok(()))) => Ok(()),
            Ok(Ok(Err(error))) => Err(anyhow!(error)),
            Ok(Err(_)) => Err(anyhow!(
                "semantic Remote runtime stopped before confirming UI action delivery"
            )),
            Err(_) => Err(anyhow!("timed out delivering Remote UI action")),
        }
    }

    async fn apply_agents(
        &self,
        action: crate::shared_ui::agents::AgentAction,
        request_id: Option<String>,
    ) -> Result<()> {
        self.touch();
        let (completion, result) = oneshot::channel();
        self.commands
            .send(RuntimeControl::AgentAction {
                action,
                request_id,
                completion,
            })
            .map_err(|_| anyhow!("semantic Remote runtime is no longer available"))?;
        self.wake.notify();
        match tokio::time::timeout(BACKEND_COMMAND_DELIVERY_TIMEOUT, result).await {
            Ok(Ok(Ok(()))) => Ok(()),
            Ok(Ok(Err(error))) => Err(anyhow!(error)),
            Ok(Err(_)) => Err(anyhow!(
                "semantic Remote runtime stopped before confirming UI action delivery"
            )),
            Err(_) => Err(anyhow!("timed out delivering Remote UI action")),
        }
    }

    async fn apply_conversation(
        &self,
        action: crate::shared_ui::conversation::ConversationAction,
        request_id: Option<String>,
    ) -> Result<()> {
        self.touch();
        let (completion, result) = oneshot::channel();
        self.commands
            .send(RuntimeControl::ConversationAction {
                action,
                request_id,
                completion,
            })
            .map_err(|_| anyhow!("semantic Remote runtime is no longer available"))?;
        self.wake.notify();
        match tokio::time::timeout(BACKEND_COMMAND_DELIVERY_TIMEOUT, result).await {
            Ok(Ok(Ok(()))) => Ok(()),
            Ok(Ok(Err(error))) => Err(anyhow!(error)),
            Ok(Err(_)) => Err(anyhow!(
                "semantic Remote runtime stopped before confirming UI action delivery"
            )),
            Err(_) => Err(anyhow!("timed out delivering Remote UI action")),
        }
    }
    async fn apply_composer(
        &self,
        action: crate::shared_ui::composer::ComposerAction,
        request_id: Option<String>,
    ) -> Result<()> {
        self.touch();
        let (completion, result) = oneshot::channel();
        self.commands
            .send(RuntimeControl::ComposerAction {
                action,
                request_id,
                completion,
            })
            .map_err(|_| anyhow!("semantic Remote runtime is no longer available"))?;
        self.wake.notify();
        match tokio::time::timeout(BACKEND_COMMAND_DELIVERY_TIMEOUT, result).await {
            Ok(Ok(Ok(()))) => Ok(()),
            Ok(Ok(Err(error))) => Err(anyhow!(error)),
            Ok(Err(_)) => Err(anyhow!(
                "semantic Remote runtime stopped before confirming UI action delivery"
            )),
            Err(_) => Err(anyhow!("timed out delivering Remote UI action")),
        }
    }
    async fn apply_settings(
        &self,
        action: crate::shared_ui::settings::SettingsAction,
        request_id: Option<String>,
    ) -> Result<()> {
        self.touch();
        let (completion, result) = oneshot::channel();
        self.commands
            .send(RuntimeControl::SettingsAction {
                action,
                request_id,
                completion,
            })
            .map_err(|_| anyhow!("semantic Remote runtime is no longer available"))?;
        self.wake.notify();
        match tokio::time::timeout(BACKEND_COMMAND_DELIVERY_TIMEOUT, result).await {
            Ok(Ok(Ok(()))) => Ok(()),
            Ok(Ok(Err(error))) => Err(anyhow!(error)),
            Ok(Err(_)) => Err(anyhow!(
                "semantic Remote runtime stopped before confirming UI action delivery"
            )),
            Err(_) => Err(anyhow!("timed out delivering Remote UI action")),
        }
    }

    async fn apply_home(
        &self,
        action: crate::shared_ui::home::HomeAction,
        request_id: Option<String>,
    ) -> Result<()> {
        self.touch();
        let (completion, result) = oneshot::channel();
        self.commands
            .send(RuntimeControl::HomeAction {
                action,
                request_id,
                completion,
            })
            .map_err(|_| anyhow!("semantic Remote runtime is no longer available"))?;
        self.wake.notify();
        match tokio::time::timeout(BACKEND_COMMAND_DELIVERY_TIMEOUT, result).await {
            Ok(Ok(Ok(()))) => Ok(()),
            Ok(Ok(Err(error))) => Err(anyhow!(error)),
            Ok(Err(_)) => Err(anyhow!(
                "semantic Remote runtime stopped before confirming UI action delivery"
            )),
            Err(_) => Err(anyhow!("timed out delivering Remote UI action")),
        }
    }

    async fn apply_diff(
        &self,
        action: crate::shared_ui::diff::DiffAction,
        request_id: Option<String>,
    ) -> Result<()> {
        self.touch();
        let (completion, result) = oneshot::channel();
        self.commands
            .send(RuntimeControl::DiffAction {
                action,
                request_id,
                completion,
            })
            .map_err(|_| anyhow!("semantic Remote runtime is no longer available"))?;
        self.wake.notify();
        match tokio::time::timeout(BACKEND_COMMAND_DELIVERY_TIMEOUT, result).await {
            Ok(Ok(Ok(()))) => Ok(()),
            Ok(Ok(Err(error))) => Err(anyhow!(error)),
            Ok(Err(_)) => Err(anyhow!(
                "semantic Remote runtime stopped before confirming UI action delivery"
            )),
            Err(_) => Err(anyhow!("timed out delivering Remote UI action")),
        }
    }

    fn touch(&self) {
        if let Ok(mut shared) = self.shared.lock() {
            shared.last_touched = Instant::now();
        }
    }

    fn last_touched(&self) -> Instant {
        self.shared
            .lock()
            .map(|shared| shared.last_touched)
            .unwrap_or_else(|_| Instant::now())
    }

    fn is_streaming(&self) -> bool {
        self.shared
            .lock()
            .map(|shared| shared.state.is_streaming)
            .unwrap_or(false)
    }

    fn subscribe(&self) -> broadcast::Receiver<ServerMessage> {
        self.events.subscribe()
    }

    async fn send_command(&self, command: FrontendCommand) -> Result<()> {
        self.touch();
        let (completion, result) = oneshot::channel();
        self.commands
            .send(RuntimeControl::Command {
                command,
                completion,
            })
            .map_err(|_| anyhow!("semantic Remote runtime is no longer available"))?;
        self.wake.notify();

        match tokio::time::timeout(BACKEND_COMMAND_DELIVERY_TIMEOUT, result).await {
            Ok(Ok(Ok(()))) => Ok(()),
            Ok(Ok(Err(error))) => Err(anyhow!(error)),
            Ok(Err(_)) => Err(anyhow!(
                "semantic Remote runtime stopped before confirming command delivery"
            )),
            Err(_) => Err(anyhow!(
                "timed out delivering Remote command to the shared workspace runtime"
            )),
        }
    }

    async fn ensure_session(&self, session_id: Option<&str>) -> Result<()> {
        let Some(session_id) = session_id else {
            return Ok(());
        };
        if self.current_session_id().as_deref() == Some(session_id) {
            return Ok(());
        }
        self.send_command(FrontendCommand::LoadSession {
            session_id: session_id.to_owned(),
        })
        .await?;
        let deadline = tokio::time::Instant::now() + SESSION_AFFINITY_TIMEOUT;
        loop {
            if self.current_session_id().as_deref() == Some(session_id) {
                return Ok(());
            }
            if tokio::time::Instant::now() >= deadline {
                return Err(anyhow!(
                    "timed out restoring Remote session affinity for {session_id}"
                ));
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    fn current_session_id(&self) -> Option<String> {
        self.shared
            .lock()
            .ok()
            .and_then(|shared| shared.state.current_session_id.clone())
    }

    fn resume_plan(&self, last_sequence: Option<u64>, last_revision: Option<u64>) -> ResumePlan {
        self.touch();
        let shared = self
            .shared
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let requested_sequence = last_sequence.unwrap_or(shared.sequence.saturating_add(1));
        let exact_revision = if requested_sequence == shared.sequence {
            Some(shared.state.conversation_revision)
        } else {
            shared
                .history
                .iter()
                .find(|message| message.sequence() == Some(requested_sequence))
                .and_then(ServerMessage::revision)
        };
        let revision_is_compatible = match (last_revision, exact_revision) {
            (Some(reported), Some(expected)) => reported == expected,
            (Some(reported), None) => reported <= shared.state.conversation_revision,
            (None, _) => false,
        };
        let history_start = shared.history.front().and_then(ServerMessage::sequence);
        let history_covers = requested_sequence == shared.sequence
            || (requested_sequence < shared.sequence
                && history_start
                    .is_some_and(|first| first <= requested_sequence.saturating_add(1)));
        let resumed = last_sequence.is_some()
            && revision_is_compatible
            && requested_sequence <= shared.sequence
            && history_covers;
        let replay = if resumed {
            shared
                .history
                .iter()
                .filter(|message| {
                    message
                        .sequence()
                        .is_some_and(|sequence| sequence > requested_sequence)
                })
                .cloned()
                .collect()
        } else {
            Vec::new()
        };
        ResumePlan {
            sequence: shared.sequence,
            revision: shared.state.conversation_revision,
            session_id: shared.state.current_session_id.clone(),
            resumed,
            replay,
            snapshot: (!resumed).then(|| shared.state.clone()),
        }
    }
}

impl Drop for RemoteClientRuntime {
    fn drop(&mut self) {
        let _ = self.commands.send(RuntimeControl::Shutdown);
        self.wake.notify();
        // Eviction runs while the hub's client registry is locked. The worker
        // may still be finishing backend work, so joining here can stall every
        // client. Shutdown is cooperative; the worker owns and drops its backend.
        if let Ok(mut handle) = self.thread.lock() {
            drop(handle.take());
        }
    }
}

// Initialize projections from the daemon's snapshot rather than a separate
// embedded runtime. The reader wakes us for state/error events during startup.
fn await_initial_state(service: &mut BackgroundConnection, wake: &Wake) -> Result<BridgeState> {
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        while let Some(event) = service.try_recv() {
            if event.kind == "error" {
                bail!(
                    "{}",
                    event
                        .message
                        .unwrap_or_else(|| "background startup failed".into())
                );
            }
            if let Some(state) = event.state {
                return Ok(state);
            }
        }
        if Instant::now() >= deadline {
            bail!("timed out waiting for the shared workspace runtime");
        }
        wake.wait_timeout(RUNTIME_LOOP_IDLE_WAIT);
    }
}

#[allow(clippy::too_many_arguments)]
fn runtime_loop(
    mut service: BackgroundConnection,
    commands: mpsc::Receiver<RuntimeControl>,
    shared: Arc<Mutex<RuntimeShared>>,
    events: broadcast::Sender<ServerMessage>,
    wake: Wake,
    ui: Arc<Mutex<crate::shared_ui::application_session::ApplicationSession>>,
    workspace: std::path::PathBuf,
    mut git: crate::harness::resources::GitRefresh,
    attachments: Arc<Mutex<HashMap<String, PendingRemoteAttachment>>>,
) {
    let mut shutdown = false;
    let mut recent = crate::shared_ui::home::RecentViews::default();
    while !shutdown {
        while let Ok(control) = commands.try_recv() {
            match control {
                RuntimeControl::Command {
                    command,
                    completion,
                } => {
                    if completion.is_closed() {
                        continue;
                    }
                    let new_session = matches!(command, FrontendCommand::NewSession);
                    let theme_command = command.clone();
                    let result =
                        deliver_remote_command(&attachments, &workspace, command, |command| {
                            service.send(command)
                        })
                        .map_err(|error| format!("{error:#}"));
                    if result.is_ok()
                        && let Ok(mut state) = shared.lock()
                    {
                        state.theme_cache.invalidate_for_command(&theme_command);
                    }
                    if result.is_ok()
                        && new_session
                        && let (Ok(state), Ok(mut ui)) = (shared.lock(), ui.lock())
                    {
                        ui.observe_composer_new_session(&state.state);
                        let _ = events.send(composer_message(ui.composer_projection(), None, None));
                    }
                    let _ = completion.send(result);
                }
                RuntimeControl::ShellAction {
                    action,
                    request_id,
                    completion,
                } => {
                    if completion.is_closed() {
                        continue;
                    }
                    let result = (|| -> Result<(), String> {
                        let state = shared
                            .lock()
                            .map_err(|_| "remote runtime state lock poisoned")?;
                        let mut ui = ui.lock().map_err(|_| "remote UI state lock poisoned")?;
                        let projection = ui.apply_shell(action, &state.state);
                        for message in application_messages(projection, request_id, None) {
                            let _ = events.send(message);
                        }
                        Ok(())
                    })();
                    let _ = completion.send(result);
                }
                RuntimeControl::AgentAction {
                    action,
                    request_id,
                    completion,
                } => {
                    if completion.is_closed() {
                        continue;
                    }
                    let result = (|| -> Result<(), String> {
                        let mut state = shared
                            .lock()
                            .map_err(|_| "remote runtime state lock poisoned")?;
                        let mut ui = ui.lock().map_err(|_| "remote UI state lock poisoned")?;
                        let prepared = ui.prepare_agent(action, &state.state);
                        if let Some(command) = prepared.effect.command.clone() {
                            let theme_command = command.clone();
                            service
                                .send(&command)
                                .map_err(|error| format!("{error:#}"))?;
                            state.theme_cache.invalidate_for_command(&theme_command);
                        }
                        let (projection, effect) = ui.commit_agent(prepared, &state.state);
                        for message in
                            application_messages(projection, request_id, Some((&effect).into()))
                        {
                            let _ = events.send(message);
                        }
                        Ok(())
                    })();
                    let _ = completion.send(result);
                }
                RuntimeControl::ConversationAction {
                    action,
                    request_id,
                    completion,
                } => {
                    if completion.is_closed() {
                        continue;
                    }
                    let result = (|| -> Result<(), String> {
                        let mut state = shared
                            .lock()
                            .map_err(|_| "remote runtime state lock poisoned")?;
                        let mut ui = ui.lock().map_err(|_| "remote UI state lock poisoned")?;
                        let prepared = ui.prepare_conversation(action, &state.state);
                        if let Some(command) = prepared.effect.command.clone() {
                            let theme_command = command.clone();
                            service
                                .send(&command)
                                .map_err(|error| format!("{error:#}"))?;
                            state.theme_cache.invalidate_for_command(&theme_command);
                        }
                        let (projection, effect) = ui.commit_conversation(prepared, &state.state);
                        let _ = events.send(conversation_message(
                            projection.conversation,
                            request_id,
                            Some((&effect).into()),
                        ));
                        Ok(())
                    })();
                    let _ = completion.send(result);
                }
                RuntimeControl::ComposerAction {
                    action,
                    request_id,
                    completion,
                } => {
                    if completion.is_closed() {
                        continue;
                    }
                    let result = (|| -> Result<(), String> {
                        let state = shared
                            .lock()
                            .map_err(|_| "remote runtime state lock poisoned")?;
                        let application = ui.lock().map_err(|_| "remote UI state lock poisoned")?;
                        let prepared = application.prepare_composer(action, &state.state);
                        drop(application);
                        drop(state);
                        let new_session =
                            matches!(prepared.effect.command, Some(FrontendCommand::NewSession));
                        if let Some(command) = prepared.effect.command.clone() {
                            let theme_command = command.clone();
                            deliver_remote_command(&attachments, &workspace, command, |command| {
                                service.send(command)
                            })
                            .map_err(|error| format!("{error:#}"))?;
                            shared
                                .lock()
                                .map_err(|_| "remote runtime state lock poisoned")?
                                .theme_cache
                                .invalidate_for_command(&theme_command);
                        }
                        let state = shared
                            .lock()
                            .map_err(|_| "remote runtime state lock poisoned")?;
                        let mut ui = ui.lock().map_err(|_| "remote UI state lock poisoned")?;
                        let (mut projection, effect) = ui.commit_composer(prepared, &state.state);
                        if new_session {
                            ui.observe_composer_new_session(&state.state);
                            projection = ui.projection();
                        }
                        let _ = events.send(composer_message(
                            projection.composer,
                            request_id,
                            Some(effect.ui),
                        ));
                        Ok(())
                    })();
                    let _ = completion.send(result);
                }
                RuntimeControl::ToolbarAction {
                    action,
                    request_id,
                    completion,
                } => {
                    if completion.is_closed() {
                        continue;
                    }
                    let result = super::ui_host::run_toolbar_action(
                        &shared,
                        &ui,
                        &mut service,
                        &events,
                        action,
                        request_id,
                    );
                    let _ = completion.send(result);
                }
                RuntimeControl::SettingsAction {
                    action,
                    request_id,
                    completion,
                } => {
                    if completion.is_closed() {
                        continue;
                    }
                    let result = (|| -> Result<(), String> {
                        let mut state = shared
                            .lock()
                            .map_err(|_| "remote runtime state lock poisoned")?;
                        let mut ui = ui.lock().map_err(|_| "remote UI state lock poisoned")?;
                        let prepared = ui.prepare_settings(action, &state.state);
                        if let Some(command) = prepared.effect.command.clone() {
                            let theme_command = command.clone();
                            service
                                .send(&command)
                                .map_err(|error| format!("{error:#}"))?;
                            state.theme_cache.invalidate_for_command(&theme_command);
                        }
                        let (projection, effect) = ui.commit_settings(prepared, &state.state);
                        let _ = events.send(settings_message(
                            projection.settings,
                            request_id,
                            Some(effect.ui),
                        ));
                        Ok(())
                    })();
                    let _ = completion.send(result);
                }
                RuntimeControl::HomeAction {
                    action,
                    request_id,
                    completion,
                } => {
                    if completion.is_closed() {
                        continue;
                    }
                    let result = (|| -> Result<(), String> {
                        let mut state = shared
                            .lock()
                            .map_err(|_| "remote runtime state lock poisoned")?;
                        let mut ui = ui.lock().map_err(|_| "remote UI state lock poisoned")?;
                        let prepared = ui.prepare_home(action, &state.state);
                        if let Some(command) = prepared.effect.command.clone() {
                            let theme_command = command.clone();
                            service
                                .send(&command)
                                .map_err(|error| format!("{error:#}"))?;
                            state.theme_cache.invalidate_for_command(&theme_command);
                        }
                        if let Some(open) = prepared.effect.open.clone() {
                            events
                                .send(ServerMessage::UiHomeEffect {
                                    version: REMOTE_PROTOCOL_VERSION,
                                    request_id: request_id.clone(),
                                    open: open.clone(),
                                })
                                .map_err(|_| "Remote Home action has no active client")?;
                            if let Some(title) = ui.home_resource_title(&open) {
                                recent.visit(open, title);
                            }
                        }
                        let (mut projection, _) = ui.commit_home(prepared, &state.state);
                        if let Some(updated) = ui.update_home_content(
                            crate::shared_ui::home::WorkspaceContent::collect(
                                &state.state,
                                &recent,
                                &git.snapshot,
                            ),
                        ) {
                            projection = updated;
                        }
                        for message in application_messages(projection, request_id, None) {
                            let _ = events.send(message);
                        }
                        Ok(())
                    })();
                    let _ = completion.send(result);
                }
                RuntimeControl::DiffAction {
                    action,
                    request_id,
                    completion,
                } => {
                    if completion.is_closed() {
                        continue;
                    }
                    let result = (|| -> Result<(), String> {
                        let mut ui = ui.lock().map_err(|_| "remote UI state lock poisoned")?;
                        let prepared = ui
                            .prepare_diff_action(action)
                            .ok_or("stale or unknown Diff action")?;
                        let (projection, _) = ui.commit_diff_action(prepared);
                        for message in application_messages(projection, request_id, None) {
                            let _ = events.send(message);
                        }
                        Ok(())
                    })();
                    let _ = completion.send(result);
                }
                RuntimeControl::Shutdown => {
                    shutdown = true;
                    break;
                }
            }
        }
        while let Some(event) = service.try_recv() {
            process_envelope(&shared, &events, event);
            // Harness snapshots may omit unchanged history. Project the accumulated
            // transport state after applying the envelope, preserving its transcript.
            let projection = shared.lock().ok().and_then(|state| {
                ui.lock().ok().and_then(|mut ui| {
                    let refreshed = ui.refresh(&state.state).is_some();
                    let configured = configure_composer_host(&mut ui, &state.state, None);
                    (refreshed || configured).then(|| ui.projection())
                })
            });
            if let Some(projection) = projection {
                for message in application_messages(projection, None, None) {
                    let _ = events.send(message);
                }
            }
        }
        git.refresh_git(&workspace, false);
        if let (Ok(state), Ok(mut ui)) = (shared.lock(), ui.lock()) {
            let content = crate::shared_ui::home::WorkspaceContent::collect(
                &state.state,
                &recent,
                &git.snapshot,
            );
            if let Some(projection) = ui.update_home_content(content) {
                for message in application_messages(projection, None, None) {
                    let _ = events.send(message);
                }
            }
        }
        if !shutdown {
            wake.wait_timeout(RUNTIME_LOOP_IDLE_WAIT);
        }
    }
}

fn process_envelope(
    shared: &Arc<Mutex<RuntimeShared>>,
    events: &broadcast::Sender<ServerMessage>,
    envelope: BridgeEnvelope,
) {
    match envelope.kind.as_str() {
        "state" => {
            if let Some(state) = envelope.state {
                process_state_update(shared, events, state);
            }
        }
        "error" => {
            let _ = events.send(ServerMessage::error(
                "backend_error",
                envelope
                    .message
                    .unwrap_or_else(|| "unknown backend error".into()),
                false,
                None,
            ));
        }
        "shell_job" => {
            if let Some(payload) = envelope
                .message
                .and_then(|message| serde_json::from_str(&message).ok())
            {
                let _ = events.send(ServerMessage::ShellJob {
                    version: REMOTE_PROTOCOL_VERSION,
                    payload,
                });
            }
        }
        _ => {}
    }
}

fn process_state_update(
    shared: &Arc<Mutex<RuntimeShared>>,
    events: &broadcast::Sender<ServerMessage>,
    mut update: BridgeState,
) {
    let mut shared = shared
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    // Move the old state out instead of cloning it. Compact streaming updates
    // intentionally omit conversation history; moving that history into the new
    // state avoids copying the full transcript on every token/reasoning delta.
    shared.theme_cache.hydrate(&mut update.runtime_settings);
    let mut previous = std::mem::take(&mut shared.state);
    let had_conversation = update.conversation.is_some();
    let session_changed = previous.current_session_id != update.current_session_id;
    if update.conversation.is_none() && !session_changed {
        update.conversation = previous.conversation.take();
    }
    let next = update;
    let revision = next.conversation_revision;
    let mut outgoing = Vec::new();

    if session_changed {
        let sequence = next_sequence(&mut shared);
        outgoing.push(ServerMessage::Snapshot {
            version: REMOTE_PROTOCOL_VERSION,
            sequence,
            revision,
            state: next.clone(),
        });
    } else {
        if had_conversation {
            append_conversation_updates(&mut shared, &previous, &next, &mut outgoing);
        }
        append_stream_updates(&mut shared, &previous, &next, &mut outgoing);
        let patch = state_patch(&previous, &next);
        if !patch.is_empty() {
            let sequence = next_sequence(&mut shared);
            outgoing.push(ServerMessage::StateUpdate {
                version: REMOTE_PROTOCOL_VERSION,
                sequence,
                revision,
                patch,
            });
        }
    }

    shared.state = next;
    shared.last_touched = Instant::now();
    retain_history(&mut shared, &outgoing);
    drop(shared);
    for message in outgoing {
        let _ = events.send(message);
    }
}

/// Retain sequenced messages for reconnect replay under a count *and* byte
/// budget. The newest message always stays so the replay cursor remains valid.
fn retain_history(shared: &mut RuntimeShared, outgoing: &[ServerMessage]) {
    for message in outgoing {
        if message.sequence().is_none() {
            continue;
        }
        shared.history.push_back(message.clone());
        shared.history_bytes += retained_bytes(message);
        while shared.history.len() > 1
            && (shared.history.len() > EVENT_HISTORY_LIMIT
                || shared.history_bytes > EVENT_HISTORY_BYTES)
        {
            let Some(dropped) = shared.history.pop_front() else {
                break;
            };
            shared.history_bytes = shared
                .history_bytes
                .saturating_sub(retained_bytes(&dropped));
        }
    }
}

/// Weight a message by the bytes it serializes to, without allocating a copy.
fn retained_bytes(message: &ServerMessage) -> usize {
    struct Counter(usize);
    impl std::io::Write for Counter {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0 += bytes.len();
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let mut counter = Counter(0);
    serde_json::to_writer(&mut counter, message)
        .map(|()| counter.0)
        .unwrap_or(256)
}

fn append_conversation_updates(
    shared: &mut RuntimeShared,
    previous: &BridgeState,
    next: &BridgeState,
    outgoing: &mut Vec<ServerMessage>,
) {
    let old = previous.conversation.as_deref().unwrap_or_default();
    let new = next.conversation.as_deref().unwrap_or_default();
    let old_ids = old
        .iter()
        .map(|entry| entry.id.as_str())
        .collect::<Vec<_>>();
    let new_ids = new
        .iter()
        .map(|entry| entry.id.as_str())
        .collect::<Vec<_>>();
    let append_compatible = old_ids.len() <= new_ids.len()
        && old_ids
            .iter()
            .zip(new_ids.iter())
            .all(|(old, new)| old == new);
    if !append_compatible {
        let sequence = next_sequence(shared);
        outgoing.push(ServerMessage::ConversationReset {
            version: REMOTE_PROTOCOL_VERSION,
            sequence,
            revision: next.conversation_revision,
            conversation: new.to_vec(),
        });
        return;
    }

    for (index, entry) in new.iter().enumerate() {
        let changed = old
            .get(index)
            .map(|previous| entry_changed(previous, entry))
            .unwrap_or(true);
        if !changed {
            continue;
        }
        let sequence = next_sequence(shared);
        match &entry.kind {
            ConversationKind::ToolCall { tool_call } => outgoing.push(ServerMessage::ToolUpdate {
                version: REMOTE_PROTOCOL_VERSION,
                sequence,
                revision: next.conversation_revision,
                entry: entry.clone(),
                tool_call: Some(tool_call.clone()),
            }),
            ConversationKind::Activity { activity } => {
                outgoing.push(ServerMessage::ActivityUpdate {
                    version: REMOTE_PROTOCOL_VERSION,
                    sequence,
                    revision: next.conversation_revision,
                    entry: entry.clone(),
                    activity: activity.clone(),
                })
            }
            _ => outgoing.push(ServerMessage::ConversationEntry {
                version: REMOTE_PROTOCOL_VERSION,
                sequence,
                revision: next.conversation_revision,
                entry: entry.clone(),
            }),
        }
    }
}

fn append_stream_updates(
    shared: &mut RuntimeShared,
    previous: &BridgeState,
    next: &BridgeState,
    outgoing: &mut Vec<ServerMessage>,
) {
    if let Some((delta, reset)) = text_delta(
        previous.active_assistant_entry_id.as_deref(),
        &previous.active_assistant_text,
        next.active_assistant_entry_id.as_deref(),
        &next.active_assistant_text,
    ) {
        let sequence = next_sequence(shared);
        outgoing.push(ServerMessage::AssistantDelta {
            version: REMOTE_PROTOCOL_VERSION,
            sequence,
            revision: next.conversation_revision,
            entry_id: next.active_assistant_entry_id.clone(),
            delta,
            content: if reset {
                next.active_assistant_text.clone()
            } else {
                String::new()
            },
            reset,
        });
    }

    if let Some((delta, reset)) = text_delta(
        previous.active_reasoning_entry_id.as_deref(),
        &previous.active_reasoning_text,
        next.active_reasoning_entry_id.as_deref(),
        &next.active_reasoning_text,
    ) {
        let sequence = next_sequence(shared);
        outgoing.push(ServerMessage::ReasoningDelta {
            version: REMOTE_PROTOCOL_VERSION,
            sequence,
            revision: next.conversation_revision,
            entry_id: next.active_reasoning_entry_id.clone(),
            delta,
            content: if reset {
                next.active_reasoning_text.clone()
            } else {
                String::new()
            },
            summary: false,
            reset,
        });
    }

    if let Some((delta, reset)) = text_delta(
        previous.active_reasoning_entry_id.as_deref(),
        &previous.active_reasoning_summary,
        next.active_reasoning_entry_id.as_deref(),
        &next.active_reasoning_summary,
    ) {
        let sequence = next_sequence(shared);
        outgoing.push(ServerMessage::ReasoningDelta {
            version: REMOTE_PROTOCOL_VERSION,
            sequence,
            revision: next.conversation_revision,
            entry_id: next.active_reasoning_entry_id.clone(),
            delta,
            content: if reset {
                next.active_reasoning_summary.clone()
            } else {
                String::new()
            },
            summary: true,
            reset,
        });
    }
}

fn text_delta(
    previous_id: Option<&str>,
    previous: &str,
    next_id: Option<&str>,
    next: &str,
) -> Option<(String, bool)> {
    if previous_id == next_id && previous == next {
        return None;
    }
    // When the backend seals a live segment it clears the active buffer and
    // publishes the completed conversation entry in the same/full state. The
    // conversation event is authoritative; emitting an empty reset here would
    // make a browser briefly erase the just-completed assistant/reasoning row.
    if next_id.is_none() && next.is_empty() {
        return None;
    }
    if previous_id == next_id && next.starts_with(previous) {
        return Some((next[previous.len()..].to_owned(), false));
    }
    Some((String::new(), true))
}

fn entry_changed(previous: &ConversationEntry, next: &ConversationEntry) -> bool {
    // Byte comparison avoids building two `Value` trees per transcript entry
    // on every committed update of a long session.
    serde_json::to_vec(previous).ok() != serde_json::to_vec(next).ok()
}

fn state_patch(previous: &BridgeState, next: &BridgeState) -> Map<String, Value> {
    let previous = compact_state_value(previous);
    let next = compact_state_value(next);
    let mut patch = Map::new();
    for (key, value) in &next {
        if previous.get(key) != Some(value) {
            patch.insert(key.clone(), value.clone());
        }
    }
    for key in previous.keys() {
        if !next.contains_key(key) {
            patch.insert(key.clone(), Value::Null);
        }
    }
    patch
}

fn compact_state_value(state: &BridgeState) -> Map<String, Value> {
    let mut value = serde_json::to_value(state.without_conversation())
        .ok()
        .and_then(|value| value.as_object().cloned())
        .unwrap_or_default();
    value.remove("conversation");
    value.remove("conversation_revision");
    value.remove("active_assistant_text");
    value.remove("active_reasoning_text");
    value.remove("active_reasoning_summary");
    value
}

fn next_sequence(shared: &mut RuntimeShared) -> u64 {
    shared.sequence = shared.sequence.wrapping_add(1).max(1);
    shared.sequence
}

fn valid_client_id(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.'))
}

fn command_allowed(command: &FrontendCommand) -> bool {
    !matches!(command, FrontendCommand::Shutdown)
}

/// Resolve before acknowledging composer acceptance. Failed validation or delivery
/// returns the reserved uploads to the cache so the same draft can be retried.
fn deliver_remote_command(
    attachments: &Mutex<HashMap<String, PendingRemoteAttachment>>,
    workspace: &Path,
    mut command: FrontendCommand,
    deliver: impl FnOnce(&FrontendCommand) -> Result<()>,
) -> Result<()> {
    let ids = match &command {
        FrontendCommand::Submit { attachment_ids, .. } => attachment_ids.as_slice(),
        _ => &[],
    };
    let reserved = take_attachments(attachments, ids)?;
    let result = resolve_remote_attachments(&reserved, workspace, &mut command)
        .and_then(|()| deliver(&command));
    if result.is_err() {
        let mut pending = attachments
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        pending.extend(reserved);
    }
    result
}

fn resolve_remote_attachments(
    resolved: &[(String, PendingRemoteAttachment)],
    workspace: &Path,
    command: &mut FrontendCommand,
) -> Result<()> {
    let FrontendCommand::Submit {
        text,
        images,
        attachment_ids,
        ..
    } = command
    else {
        return Ok(());
    };

    if !images.is_empty() {
        return Err(anyhow!(
            "inline Remote images are not accepted; upload them through /api/attachments"
        ));
    }
    if attachment_ids.is_empty() {
        return Ok(());
    }

    let mut files = Vec::new();

    for (id, attachment) in resolved {
        if matches!(
            attachment.media_type.as_str(),
            "image/png" | "image/jpeg" | "image/webp" | "image/gif"
        ) {
            images.push(ImageAttachment::from_bytes(
                attachment.media_type.clone(),
                &attachment.bytes,
                attachment.name.clone(),
            )?);
            continue;
        }

        files.push(materialize_remote_file(workspace, id, attachment)?);
    }

    if !files.is_empty() {
        let payload = serde_json::to_string(&json!({ "files": files }))?;
        text.push_str(REMOTE_FILE_CONTEXT_OPEN);
        text.push_str(&payload);
        text.push_str(REMOTE_FILE_CONTEXT_CLOSE);
    }

    attachment_ids.clear();
    Ok(())
}

fn materialize_remote_file(
    workspace: &Path,
    id: &str,
    attachment: &PendingRemoteAttachment,
) -> Result<Value> {
    let root = workspace.join(".yeet").join("remote-attachments");
    fs::create_dir_all(&root).context("create Remote attachment directory")?;
    let root = root
        .canonicalize()
        .context("canonicalize Remote attachment directory")?;

    let workspace = workspace
        .canonicalize()
        .unwrap_or_else(|_| workspace.to_path_buf());
    if !root.starts_with(&workspace) {
        bail!("Remote attachment directory escapes the active workspace");
    }

    let directory = root.join(id);
    fs::create_dir_all(&directory).context("create Remote attachment item directory")?;
    let directory = directory
        .canonicalize()
        .context("canonicalize Remote attachment item directory")?;
    if !directory.starts_with(&root) {
        bail!("Remote attachment item directory escapes its storage root");
    }

    let name = sanitize_remote_attachment_name(attachment.name.as_deref());
    let path = directory.join(&name);
    fs::write(&path, &attachment.bytes).context("write Remote file attachment")?;

    let relative = path
        .strip_prefix(&workspace)
        .context("Remote file attachment is outside the active workspace")?
        .to_string_lossy()
        .into_owned();

    Ok(json!({
        "name": name,
        "media_type": attachment.media_type,
        "size": attachment.byte_len,
        "path": relative,
    }))
}

fn sanitize_remote_attachment_name(name: Option<&str>) -> String {
    let fallback = "attachment.bin";
    let basename = name
        .and_then(|value| Path::new(value).file_name())
        .and_then(|value| value.to_str())
        .unwrap_or(fallback);

    let sanitized = basename
        .chars()
        .map(|character| {
            if character.is_control() || matches!(character, '/' | '\\') {
                '_'
            } else {
                character
            }
        })
        .collect::<String>();

    let trimmed = sanitized.trim().trim_matches('.').trim();
    if trimmed.is_empty() {
        fallback.to_owned()
    } else {
        trimmed.chars().take(160).collect()
    }
}

mod socket;
pub(crate) use socket::{GatewaySocket, serve_socket};

#[cfg(test)]
mod tests {
    use super::RemoteHub;

    #[test]
    fn composer_uploads_resolve_before_acceptance_and_survive_failed_delivery() {
        use super::*;
        use crate::shared_ui::composer::{ComposerAction, ComposerAttachment, EditorSnapshot};
        let root = tempfile::tempdir().unwrap();
        let hub = RemoteHub::new();
        let id = hub
            .store_attachment(
                "text/plain".into(),
                b"attachment contents".to_vec(),
                Some("note.txt".into()),
            )
            .unwrap();
        let state = BridgeState::default();
        let mut ui = crate::shared_ui::application_session::ApplicationSession::new(&state);
        configure_composer_host(&mut ui, &state, Some(root.path().display().to_string()));
        let editor = EditorSnapshot {
            context: ui.composer_environment().context.clone(),
            text: "Read this file".into(),
            revision: 1,
            attachments: vec![ComposerAttachment {
                id: "local".into(),
                name: "note.txt".into(),
                attachment_id: Some(id.clone()),
                ready: true,
                error: None,
            }],
            ..Default::default()
        };
        let prepared = ui.prepare_composer(ComposerAction::UpdateEditor(editor.clone()), &state);
        ui.commit_composer(prepared, &state);
        let prepared = ui.prepare_composer(ComposerAction::Submit(editor.clone()), &state);
        let command = prepared.effect.command.clone().unwrap();
        // Simulate a delivery failure after materializing the upload.
        assert!(
            deliver_remote_command(&hub.attachments, root.path(), command.clone(), |_| bail!(
                "offline"
            ))
            .is_err()
        );
        assert_eq!(ui.projection().composer.view.editor.text, editor.text);
        assert!(hub.attachments.lock().unwrap().contains_key(&id));
        deliver_remote_command(&hub.attachments, root.path(), command, |command| {
            let FrontendCommand::Submit {
                text,
                attachment_ids,
                ..
            } = command
            else {
                panic!("expected submit")
            };
            assert!(attachment_ids.is_empty());
            assert!(text.contains(REMOTE_FILE_CONTEXT_OPEN));
            assert!(text.contains("note.txt"));
            assert_eq!(
                fs::read(
                    root.path()
                        .join(".yeet/remote-attachments")
                        .join(&id)
                        .join("note.txt")
                )
                .unwrap(),
                b"attachment contents"
            );
            Ok(())
        })
        .unwrap();
        let (_, effect) = ui.commit_composer(prepared, &state);
        assert_eq!(effect.ui.accepted_editor.unwrap().text, editor.text);
        assert!(!hub.attachments.lock().unwrap().contains_key(&id));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn opening_a_tui_session_routes_to_its_live_daemon_and_keeps_streaming() {
        use super::*;
        use std::{
            collections::hash_map::DefaultHasher,
            hash::{Hash, Hasher},
            io::{BufRead, BufReader, Write},
        };

        let workspace = tempfile::tempdir().unwrap();
        let workspace = workspace.path().canonicalize().unwrap();
        // Bind the workspace daemon endpoint before attaching Remote. This
        // fixture represents an already-running TUI daemon, without a provider.
        let mut key = DefaultHasher::new();
        workspace.to_string_lossy().hash(&mut key);
        let directory = crate::config::ConfigStore::default()
            .directory
            .join("background");
        fs::create_dir_all(&directory).unwrap();
        let endpoint = directory.join(format!("{:016x}.sock", key.finish()));
        let listener = crate::platform::bind_local(&endpoint).unwrap();
        let (advance, continued) = mpsc::channel();
        let daemon = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(10)))
                .unwrap();
            let ready = crate::background::protocol::ready_frame(
                &crate::background::protocol::DaemonHandshake::current(),
            )
            .unwrap();
            stream.write_all(&ready).unwrap();
            stream.write_all(b"\n").unwrap();
            let publish = |stream: &mut crate::platform::LocalStream, state| {
                serde_json::to_writer(
                    &mut *stream,
                    &BridgeEnvelope {
                        kind: "state".into(),
                        state: Some(state),
                        message: None,
                    },
                )
                .unwrap();
                stream.write_all(b"\n").unwrap();
            };
            publish(&mut stream, BridgeState::default());
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut command = String::new();
            reader.read_line(&mut command).unwrap();
            assert!(
                matches!(serde_json::from_str::<FrontendCommand>(&command).unwrap(),
                FrontendCommand::LoadSession { session_id } if session_id == "tui-live")
            );
            let mut state = BridgeState {
                current_session_id: Some("tui-live".into()),
                is_streaming: true,
                active_run_id: Some("tui-run".into()),
                active_assistant_text: "Still working".into(),
                ..Default::default()
            };
            publish(&mut stream, state.clone());
            continued.recv_timeout(Duration::from_secs(10)).unwrap();
            state.active_assistant_text.push_str(" from the TUI");
            publish(&mut stream, state);
            // Closing Remote must detach rather than cancel the TUI's run.
            command.clear();
            assert_eq!(reader.read_line(&mut command).unwrap(), 0);
        });
        let runtime =
            RemoteClientRuntime::spawn(&workspace, Arc::new(Mutex::new(HashMap::new()))).unwrap();
        runtime.ensure_session(Some("tui-live")).await.unwrap();
        assert!(runtime.is_streaming());
        assert_eq!(
            runtime
                .shared
                .lock()
                .unwrap()
                .state
                .active_run_id
                .as_deref(),
            Some("tui-run")
        );
        advance.send(()).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            if runtime.shared.lock().unwrap().state.active_assistant_text
                == "Still working from the TUI"
            {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "live TUI updates did not reach Remote"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(runtime.is_streaming());
        drop(runtime);
        daemon.join().unwrap();
        fs::remove_file(endpoint).unwrap();
    }

    #[test]
    fn transport_hydrates_theme_snapshots_and_changed_preference_patches() {
        use super::*;
        let shared = Arc::new(Mutex::new(RuntimeShared {
            theme_cache: crate::theme::ThemeProjectionCache::default(),
            state: BridgeState::default(),
            sequence: 0,
            history: VecDeque::new(),
            history_bytes: 0,
            last_touched: Instant::now(),
        }));
        let (events, mut receiver) = broadcast::channel(8);
        let mut state = BridgeState {
            current_session_id: Some("theme-session".into()),
            ..Default::default()
        };
        state.runtime_settings.theme_dark = "quiet-night".into();
        process_state_update(&shared, &events, state.clone());
        let ServerMessage::Snapshot {
            state: snapshot, ..
        } = receiver.try_recv().unwrap()
        else {
            panic!("initial snapshot")
        };
        assert!(
            !snapshot
                .runtime_settings
                .theme_dark_palette
                .background
                .is_empty()
        );
        assert!(!snapshot.runtime_settings.theme_catalog.is_empty());
        state.runtime_settings.theme_dark = "/missing/theme-for-remote-test.json".into();
        process_state_update(&shared, &events, state);
        let patch = std::iter::from_fn(|| receiver.try_recv().ok())
            .find_map(|message| match message {
                ServerMessage::StateUpdate { patch, .. } => Some(patch),
                _ => None,
            })
            .expect("theme preference patch");
        assert_eq!(patch["runtime_settings"]["themeDarkResolved"], "yeet");
        assert!(patch["runtime_settings"]["themeDarkWarning"].is_string());
        assert!(
            !patch["runtime_settings"]["themeDarkPalette"]["background"]
                .as_str()
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn shared_transcript_projects_accumulated_sparse_updates_and_stream_deltas() {
        use super::*;
        use crate::shared_ui::application_session::ApplicationSession;
        let initial = BridgeState {
            conversation: Some(
                serde_json::from_value(serde_json::json!([
                    {"id":"user", "kind":{"type":"user","content":"keep history"}},
                    {"id":"reasoning", "kind":{"type":"reasoning","content":"","summary":""}}
                ]))
                .unwrap(),
            ),
            ..Default::default()
        };
        let shared = Arc::new(Mutex::new(RuntimeShared {
            theme_cache: crate::theme::ThemeProjectionCache::default(),
            state: initial.clone(),
            sequence: 0,
            history: VecDeque::new(),
            history_bytes: 0,
            last_touched: Instant::now(),
        }));
        let (events, mut receiver) = broadcast::channel(32);
        let mut ui = ApplicationSession::new(&initial);
        let mut sparse = initial.without_conversation();
        sparse.is_streaming = true;
        sparse.active_reasoning_entry_id = Some("reasoning".into());
        sparse.active_reasoning_text = "Inspecting latest changes".into();
        sparse.active_reasoning_summary = "Reviewing changes".into();
        sparse.conversation_revision = 1;
        process_envelope(
            &shared,
            &events,
            BridgeEnvelope {
                kind: "state".into(),
                state: Some(sparse),
                message: None,
            },
        );
        let state = shared.lock().unwrap();
        let projection = ui.refresh(&state.state).expect("stream changes shared UI");
        let wire = serde_json::to_value(conversation_message(projection.conversation, None, None))
            .unwrap();
        assert_eq!(
            wire["view"]["items"][0]["entry"]["kind"]["content"],
            "keep history"
        );
        assert_eq!(
            wire["view"]["items"][1]["content"],
            "Inspecting latest changes"
        );
        assert!(wire.get("sequence").is_none());
        assert!(
            std::iter::from_fn(|| receiver.try_recv().ok())
                .any(|message| matches!(message, ServerMessage::ReasoningDelta { .. }))
        );
        assert_eq!(state.state.conversation.as_ref().unwrap().len(), 2);
    }

    #[test]
    fn ui_actions_are_client_local_and_do_not_advance_harness_cursors() {
        use super::ServerMessage;
        use crate::shared_ui::application_session::ApplicationSession;
        use crate::shared_ui::shell::{ShellAction, Surface};
        let mut first = ApplicationSession::default();
        let second = ApplicationSession::default();
        let projection = first.apply_shell(
            ShellAction::OpenModels,
            &crate::harness::HarnessState::default(),
        );
        let [message, ..] =
            super::application_messages(projection, Some("open-models".into()), None);
        assert_eq!(message.sequence(), None);
        assert_eq!(message.revision(), None);
        match message {
            ServerMessage::UiState {
                ui_revision,
                request_id,
                state,
                view,
                ..
            } => {
                assert_eq!(ui_revision, 1);
                assert_eq!(request_id.as_deref(), Some("open-models"));
                assert!(state.models);
                assert_eq!(view.dismiss, Some(Surface::Models));
            }
            _ => panic!("expected shared UI projection"),
        }
        assert!(!second.shell_projection().state.models);
        assert_eq!(second.shell_projection().ui_revision, 0);
        let opened = first.apply_shell(
            ShellAction::OpenAgents,
            &crate::harness::HarnessState::default(),
        );
        let [shell, agents, ..] = super::application_messages(opened, None, None);
        let shell = serde_json::to_value(shell).unwrap();
        let agents = serde_json::to_value(agents).unwrap();
        assert_eq!(shell["state"]["agents"], true);
        assert_eq!(agents["view"]["state"]["open"], true);
        first.apply_shell(
            ShellAction::CloseModels,
            &crate::harness::HarnessState::default(),
        );
        let dismissed = first.apply_shell(
            ShellAction::Dismiss,
            &crate::harness::HarnessState::default(),
        );
        let [shell, agents, ..] = super::application_messages(dismissed, None, None);
        assert_eq!(
            serde_json::to_value(shell).unwrap()["state"]["agents"],
            false
        );
        assert_eq!(
            serde_json::to_value(agents).unwrap()["view"]["state"]["open"],
            false
        );
        let decoded = super::decode_client_message(
            r#"{"type":"ui_action","version":1,"action":{"type":"dismiss"}}"#,
        )
        .unwrap();
        assert!(matches!(
            decoded,
            super::ClientMessage::UiAction {
                action: ShellAction::Dismiss,
                ..
            }
        ));
    }

    #[test]
    fn home_inventory_uses_a_revisioned_ui_message_without_harness_cursors() {
        use crate::shared_ui::home::{
            ResourceItem, ResourceKind, ResourceTarget, WorkspaceContent,
        };
        let mut ui = crate::shared_ui::application_session::ApplicationSession::default();
        let mut content = WorkspaceContent::default();
        content.sessions.push(ResourceItem::new(
            ResourceTarget::Session("session-1".into()),
            ResourceKind::Session,
            "Recent work",
        ));
        let projection = ui.update_home_content(content).expect("home changed");
        let messages = super::application_messages(projection, None, None);
        assert_eq!(
            serde_json::to_value(&messages[0]).unwrap()["application"]["content"],
            "home"
        );
        let message = messages
            .into_iter()
            .find(|message| matches!(message, super::ServerMessage::UiHome { .. }))
            .expect("home message");
        let wire = serde_json::to_value(&message).unwrap();
        assert_eq!(wire["type"], "ui_home");
        assert_eq!(wire["view"]["activity"][1]["value"]["title"], "Recent work");
        assert_eq!(wire["home_revision"], 1);
        assert_eq!(message.sequence(), None);
        assert_eq!(message.revision(), None);
        let decoded = super::decode_client_message(
            r#"{"type":"ui_home_action","version":1,"request_id":"open-home","action":{"type":"open","value":{"type":"session","value":"session-1"}}}"#,
        )
        .unwrap();
        assert!(matches!(
            decoded,
            super::ClientMessage::UiHomeAction {
                action: crate::shared_ui::home::HomeAction::Open(
                    crate::shared_ui::home::ResourceTarget::Session(id)
                ),
                request_id: Some(request_id),
                ..
            } if id == "session-1" && request_id == "open-home"
        ));
    }

    #[test]
    fn agents_wire_preserves_harness_cursors_and_delivers_only_ui_effects() {
        use crate::shared_ui::{agents::AgentAction, application_session::ApplicationSession};
        let state = crate::harness::HarnessState::default();
        let mut first = ApplicationSession::new(&state);
        let second = ApplicationSession::new(&state);
        let prepared = first.prepare_agent(AgentAction::CreateGroup, &state);
        first.commit_agent(prepared, &state);
        let prepared =
            first.prepare_agent(AgentAction::SubmitDraft("group objective".into()), &state);
        assert!(prepared.effect.command.is_some());
        let (projection, effect) = first.commit_agent(prepared, &state);
        let message = super::super::ui_host::agents_message(
            projection.agents,
            Some("accepted".into()),
            Some((&effect).into()),
        );
        assert_eq!(message.sequence(), None);
        assert_eq!(message.revision(), None);
        let wire = serde_json::to_value(&message).unwrap();
        assert_eq!(wire["type"], "ui_agents");
        assert_eq!(wire["request_id"], "accepted");
        assert_eq!(wire["agents_revision"], 2);
        assert_eq!(wire["effect"]["submitted_text"], "group objective");
        assert!(wire["effect"].get("command").is_none());
        assert_eq!(second.agents_projection().agents_revision, 0);
        let action = super::decode_client_message(
            r#"{"type":"ui_agent_action","version":1,"action":{"type":"create_group"}}"#,
        )
        .unwrap();
        assert!(matches!(
            action,
            super::ClientMessage::UiAgentAction {
                action: AgentAction::CreateGroup,
                ..
            }
        ));
    }

    #[test]
    fn workspace_fallback_is_home_not_process_cwd() {
        let home = dirs::home_dir()
            .expect("home directory")
            .canonicalize()
            .expect("canonical home directory");
        let hub = RemoteHub::new();

        assert_eq!(hub.resolve_workspace(None).unwrap(), home);
        assert_eq!(hub.resolve_workspace(Some(".")).unwrap(), home);
    }

    #[test]
    fn diff_projection_and_scoped_action_have_stable_remote_wire_shape() {
        let mut ui = crate::shared_ui::application_session::ApplicationSession::default();
        let mut tabs = crate::shared_ui::surfaces::Tabs::default();
        let id = tabs.open("Diff", ());
        let file = std::path::PathBuf::from("/w/a.rs");
        let projection = ui
            .update_diff_content(crate::shared_ui::diff::DiffContent {
                id,
                root: "/w".into(),
                files: vec![file.clone()],
                selected: None,
            })
            .unwrap();
        let message = super::application_messages(projection, None, None)
            .into_iter()
            .find(|m| matches!(m, super::ServerMessage::UiDiff { .. }))
            .unwrap();
        let wire = serde_json::to_value(&message).unwrap();
        assert_eq!(wire["type"], "ui_diff");
        assert_eq!(wire["diff_revision"], 1);
        assert_eq!(wire["views"][0]["selected"], "/w/a.rs");
        let action = serde_json::json!({"type":"ui_diff_action","version":1,
            "action":{"type":"set_full","value":{"view":wire["views"][0]["id"],"full":true}}});
        assert!(matches!(
            serde_json::from_value::<super::ClientMessage>(action).unwrap(),
            super::ClientMessage::UiDiffAction { .. }
        ));
    }

    #[test]
    fn replay_history_is_bounded_by_bytes_as_well_as_message_count() {
        use super::*;
        let shared = Arc::new(Mutex::new(RuntimeShared {
            theme_cache: crate::theme::ThemeProjectionCache::default(),
            state: BridgeState::default(),
            sequence: 0,
            history: VecDeque::new(),
            history_bytes: 0,
            last_touched: Instant::now(),
        }));
        // A long transcript used to be pinned by count alone: 1024 messages,
        // each carrying a whole conversation, is hundreds of megabytes.
        let half_budget = "y".repeat(EVENT_HISTORY_BYTES / 2);
        let big = |sequence: u64| ServerMessage::AssistantDelta {
            version: REMOTE_PROTOCOL_VERSION,
            sequence,
            revision: sequence,
            entry_id: Some("stream".into()),
            delta: half_budget.clone(),
            content: half_budget.clone(),
            reset: false,
        };
        {
            let mut guard = shared.lock().unwrap();
            retain_history(&mut guard, &[big(1), big(2), big(3)]);
            assert!(guard.history.len() < 3);
            let newest = retained_bytes(guard.history.back().unwrap());
            assert!(
                guard.history_bytes <= newest,
                "retained {} bytes for a {newest}-byte newest message",
                guard.history_bytes
            );
            // The newest message always survives so the replay cursor stays valid.
            assert_eq!(
                guard.history.back().and_then(ServerMessage::sequence),
                Some(3)
            );
        }
        // Small messages still replay up to the count limit, not the byte limit.
        let small = |sequence: u64| ServerMessage::AssistantDelta {
            version: REMOTE_PROTOCOL_VERSION,
            sequence,
            revision: sequence,
            entry_id: None,
            delta: "a".into(),
            content: "a".into(),
            reset: false,
        };
        let batch: Vec<ServerMessage> = (100..(100 + EVENT_HISTORY_LIMIT as u64 + 20))
            .map(small)
            .collect();
        let mut guard = shared.lock().unwrap();
        retain_history(&mut guard, &batch);
        assert_eq!(guard.history.len(), EVENT_HISTORY_LIMIT);
        assert!(guard.history_bytes < EVENT_HISTORY_BYTES);
    }
}
