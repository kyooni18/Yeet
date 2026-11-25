export const REMOTE_PROTOCOL_VERSION = 1 as const
export const REMOTE_PROTOCOL_MIN_VERSION = 1 as const
export const REMOTE_PROTOCOL_MAX_VERSION = 1 as const

export interface RemoteProtocolInfo {
  version: number
  minVersion: number
  maxVersion: number
  websocket: string
}

export type ConnectionStatus =
  | 'connecting'
  | 'connected'
  | 'reconnecting'
  | 'offline'
  | 'auth-required'
  | 'failed'

export interface Usage {
  input_tokens?: number
  output_tokens?: number
  reasoning_tokens?: number
  cached_input_tokens?: number
  cache_creation_input_tokens?: number
  model_calls?: number
  [key: string]: unknown
}

export interface ProviderUsageWindow {
  id: string
  label: string
  usedPercent: number
  remainingPercent: number
  resetsAt?: string | null
}

export interface ProviderUsageStatus {
  provider: string
  available: boolean
  source: string
  fetchedAt: string
  plan?: string | null
  windows: ProviderUsageWindow[]
  message?: string | null
}

export interface AuthProviderItem {
  provider: string
  authenticated: boolean
  method: string
  expires_at?: string | null
  usage?: ProviderUsageStatus | null
  error?: string | null
}

export interface ProviderConfigurationItem {
  id: string
  base_url: string
  require_api_key: boolean
  header_count: number
}

export interface ModelCatalogItem {
  id: string
  provider: string
  model: string
  context_length?: number | null
}

export interface CapabilityToggleItem {
  id: string
  kind: string
  name: string
  description: string
  enabled: boolean
}

export interface ShellPermission {
  id: string
  kind: string
  command: string
  operation: string
  reason: string
}

export interface NativeAppPermission {
  id: string
  server: string
  tool: string
  bundleId?: string | null
  appName?: string | null
  operation: string
  reason: string
}

export interface SessionSummary {
  id: string
  title: string
  updated_at: string
  model: string
  message_count: number
}

export interface WorkspaceSummary {
  id: string
  path: string
  display_name: string
  updated_at?: string | null
  session_count: number
  is_current: boolean
}

export interface WorkspaceSessionGroup {
  workspace_id: string
  sessions: SessionSummary[]
}

export type ToolCallStatus =
  | 'preparing'
  | 'awaiting_permission'
  | 'running'
  | 'completed'
  | 'failed'
  | 'cancelled'
  | 'interrupted'
  | 'timed_out'
  | 'suppressed'

export interface ConversationToolCall {
  id: string
  index?: number | null
  callID?: string | null
  name: string
  arguments: string
  status: ToolCallStatus
  /** Backend-authored operation label; clients should not infer semantics. */
  label?: string | null
  detail?: string | null
  startedAt?: string | null
  endedAt?: string | null
  durationMs?: number | null
  attempt?: number | null
  parentCallId?: string | null
  parallelGroupId?: string | null
  jobId?: string | null
  result?: unknown
  error?: string | null
}

export interface ModelActivity {
  phase: unknown
  title: string
  detail?: string | null
  run_id?: string | null
  durationMs?: number | null
}

export type ConversationKind =
  | { type: 'user'; content: string }
  | { type: 'assistant'; content: string; toolCalls?: ConversationToolCall[] }
  | { type: 'reasoning'; content: string; summary?: string | null }
  | { type: 'activity'; activity: ModelActivity }
  | { type: 'toolCall'; toolCall: ConversationToolCall }
  | { type: 'skill'; name: string; content: string; status?: string | null }
  | { type: 'mcp'; server: string; name: string; content: string; isError: boolean }
  | { type: 'system'; content: string }
  | { type: 'error'; content: string }

export interface ConversationEntry {
  id: string
  kind: ConversationKind
  /** Browser-only transient flag; never sent back to the Remote backend. */
  uiStreaming?: boolean
}

export interface SandboxNetworkItem {
  host: string
  port?: number | null
}

export interface SandboxEnvironmentItem {
  key: string
  value: string
}

export interface SandboxLimitsState {
  wall_time_seconds: number
  max_stdout_bytes: number
  max_stderr_bytes: number
  max_memory_bytes: number
  max_processes: number
}

export interface SandboxSettingsState {
  preset: string
  execution_mode: string
  auto_approve: boolean
  workspace_mode: string
  workspace_paths: string[]
  scratch_writable: boolean
  network_allow: SandboxNetworkItem[]
  environment: SandboxEnvironmentItem[]
  secret_ids: string[]
  limits: SandboxLimitsState
}

export interface ThemePaletteState {
  background: string
  surface: string
  surfaceRaised: string
  codeBackground: string
  selected: string
  muted: string
  border: string
  borderDim: string
  accent: string
  accentHot: string
  accentWarm: string
  warning: string
  success: string
  text: string
  textDim: string
  user: string
  userSurface: string
  error: string
}

export interface ThemeCatalogItem {
  id: string
  label: string
  appearance: 'dark' | 'light'
  background: string
  surface: string
  accent: string
  text: string
}

export interface RuntimeSettingsState {
  appearance: 'auto' | 'dark' | 'light' | string
  themeDark: string
  themeLight: string
  themeDarkResolved: string
  themeLightResolved: string
  themeDarkPalette: ThemePaletteState
  themeLightPalette: ThemePaletteState
  themeCatalog: ThemeCatalogItem[]
  themeDarkWarning?: string | null
  themeLightWarning?: string | null
  contextLengthOverride?: number | null
  agentGroup?: { autoDeploy: boolean; writePolicy: string }
}

export type AgentMode = 'single' | 'adaptive'
export type AutonomyMode = 'manual' | 'goal' | 'infinite' | 'autonomous'
export interface AgentTaskItem {
  id: string
  role: 'researcher' | 'implementer' | 'verifier' | string
  objective: string
  status: string
  summary?: string | null
}


export interface AgentGroupEventItem {
  groupId: string
  sequence: number
  memberId?: string | null
  taskId?: string | null
  at: string
  kind: string
  detail: string
}

export interface AgentGroupFindingItem {
  memberId: string
  taskId: string
  at: string
  summary: string
}

export interface AgentMemberItem {
  id: string
  description: string
  role: string
  model: string
  status: string
  activityState: string
  taskStatus: string
  summary?: string | null
  startedAt: string
}

export type AgentActivityKind = 'message' | 'steer' | 'tool' | 'finished' | 'failed' | 'stopped'

export interface AgentActivityItem {
  at: string
  from?: string | null
  to?: string | null
  kind: AgentActivityKind
  tool?: string | null
  text: string
}

/** Snapshot of the parent execution unit and all subordinate member activity. */
export interface AgentGroupItem {
  groupId: string
  objective?: string | null
  status: string
  finalResult?: string | null
  checkpointSummary?: string | null
  members: AgentMemberItem[]
  /** Legacy activity feed, oldest first. Prefer sequence-numbered events. */
  activity: AgentActivityItem[]
  startedAt?: string | null
  events: AgentGroupEventItem[]
  sharedFindings: AgentGroupFindingItem[]
}


export interface BridgeState {
  scheduled_tasks?: ScheduledTask[]
  tasks_notice?: string | null
  tasks_response_id?: string | null
  tasks_scheduler_running?: boolean
  extension_commands?: Array<{ extensionId: string; command: string; description: string }>
  workspace_root?: string | null
  conversation_revision: number
  conversation?: ConversationEntry[] | null
  active_assistant_entry_id?: string | null
  active_assistant_text: string
  active_activity_entry_id?: string | null
  active_reasoning_entry_id?: string | null
  active_reasoning_text: string
  active_reasoning_summary: string
  is_streaming: boolean
  goal_mode: boolean
  agent_mode: AgentMode
  autonomy_mode: AutonomyMode
  agent_tasks: AgentTaskItem[]
  agent_group: AgentGroupItem
  error_message?: string | null
  active_model: string
  active_reasoning_level: string
  active_model_context_length?: number | null
  current_context_tokens?: number | null
  token_usage: Usage
  credit_usage: number
  pending_shell_permission?: ShellPermission | null
  pending_native_app_permission?: NativeAppPermission | null
  pending_user_question?: { id: string; question: string; options: string[]; allow_custom: boolean } | null
  available_models: string[]
  model_catalog: ModelCatalogItem[]
  is_loading_models: boolean
  saved_sessions: SessionSummary[]
  known_workspaces: WorkspaceSummary[]
  workspace_session_groups: WorkspaceSessionGroup[]
  current_session_id?: string | null
  active_run_id?: string | null
  available_capabilities: CapabilityToggleItem[]
  is_loading_capabilities: boolean
  auth_providers: AuthProviderItem[]
  auth_notice?: string | null
  auth_working: boolean
  provider_configurations: ProviderConfigurationItem[]
  providers_notice?: string | null
  providers_working: boolean
  openai_flex: boolean
  web_backend: string
  web_server: string
  web_searxng_url?: string | null
  web_search_working?: boolean
  web_status?: WebSearchStatus | null
  web_test_result?: { success: boolean; message: string } | null
  web_setup_plan?: { install?: string | null; missingDependencies: string[]; message: string } | null
  web_mcp_servers?: string[]
  web_mcp_error?: string | null
  settings_notice?: string | null
  settings_working: boolean
  runtime_settings?: RuntimeSettingsState | null
  sandbox_settings?: SandboxSettingsState | null
  sandbox_notice?: string | null
  sandbox_working: boolean
  debate?: DebateState | null
}

export interface WebSearchProviderHealth {
  installed: boolean | null
  connectivity: 'unknown' | 'connected' | 'unavailable'
  error?: string | null
}
export interface WebSearchStatus {
  backend: 'builtin' | 'agent-reach' | 'searxng' | 'mcp'
  server: string
  selectedProvider?: string | null
  fallbackAvailable?: boolean | null
  agentReach: WebSearchProviderHealth
  searxng: WebSearchProviderHealth
  searxngUrl: string
  mcp?: WebSearchProviderHealth | null
  path: string
}

export const emptyBridgeState = (): BridgeState => ({
  conversation_revision: 0,
  conversation: [],
  active_assistant_text: '',
  active_reasoning_text: '',
  active_reasoning_summary: '',
  is_streaming: false,
  goal_mode: false,
  agent_mode: 'single',
  autonomy_mode: 'manual',
  agent_tasks: [],
  agent_group: {
    groupId: '',
    status: 'idle',
    members: [],
    activity: [],
    events: [],
    sharedFindings: [],
  },
  active_model: '',
  active_reasoning_level: 'auto',
  token_usage: {},
  credit_usage: 0,
  available_models: [],
  model_catalog: [],
  is_loading_models: false,
  saved_sessions: [],
  known_workspaces: [],
  workspace_session_groups: [],
  available_capabilities: [],
  is_loading_capabilities: false,
  auth_providers: [],
  auth_working: false,
  provider_configurations: [],
  providers_working: false,
  openai_flex: false,
  web_backend: 'auto',
  web_server: 'web',
  settings_working: false,
  sandbox_working: false,
})

export type SandboxAction =
  | { type: 'apply_preset'; preset: string }
  | { type: 'set_execution_mode'; mode: string }
  | { type: 'set_auto_approve'; enabled: boolean }
  | { type: 'set_workspace_mode'; mode: string }
  | { type: 'add_workspace_path'; path: string }
  | { type: 'remove_workspace_path'; path: string }
  | { type: 'set_scratch_writable'; enabled: boolean }
  | { type: 'add_network'; host: string; port?: number | null }
  | { type: 'remove_network'; host: string; port?: number | null }
  | { type: 'set_environment'; key: string; value: string }
  | { type: 'remove_environment'; key: string }
  | { type: 'add_secret'; id: string }
  | { type: 'remove_secret'; id: string }
  | { type: 'set_limit'; name: string; value: number }
  | { type: 'reset' }

export interface ShellJobOutputEvent {
  offset: number
  nextOffset: number
  stream: 'stdout' | 'stderr' | 'pty'
  dataBase64: string
}
export interface ShellJobOutputPage {
  events: ShellJobOutputEvent[]
  nextOffset: number
  totalBytes: number
  finished: boolean
  truncated: boolean
  status?: 'running' | 'completed' | 'failed' | 'interrupted'
}
export interface ShellJobResponse {
  jobId: string
  requestId: string
  action: string
  result?: ShellJobOutputPage | { delivered: boolean }
  error?: string
  retryable?: boolean
}

export type FrontendCommand =
  | { type: 'request_tasks' }
  | { type: 'manage_task'; action: TaskAction; request_id: string }
  | { type: 'submit'; text: string; attachment_ids?: string[] }
  | { type: 'interrupt' }
  | { type: 'shell_job'; job_id: string; action: 'output' | 'input' | 'resize' | 'interrupt' | 'stop'; request_id: string; offset?: number; data?: string; rows?: number; cols?: number }
  | { type: 'regenerate_last' }
  | { type: 'edit_last'; text: string }
  | { type: 'resolve_permission'; request_id: string; granted: boolean; session?: boolean }
  | { type: 'answer_question'; request_id: string; answer: string | null }
  | { type: 'allow_shell' }
  | { type: 'deny_shell' }
  | { type: 'allow_native_app' }
  | { type: 'deny_native_app' }
  | { type: 'request_models' }
  | { type: 'select_model'; model: string }
  | { type: 'select_reasoning'; level: string }
  | { type: 'set_goal'; enabled: boolean }
  | { type: 'set_agent_mode'; mode: AgentMode }
  | { type: 'set_autonomy_mode'; mode: AutonomyMode }
  | { type: 'create_agent_group'; objective: string }
  | { type: 'start_agent_group'; group_id: string }
  | { type: 'resume_agent_group'; group_id: string }
  | { type: 'cancel_agent_group'; group_id: string }
  | { type: 'stop_agent_group'; group_id: string }
  | { type: 'inspect_agent_group'; group_id: string }
  | { type: 'message_agent'; agent_id: string; message: string }
  | { type: 'stop_agent' | 'remove_agent'; agent_id?: string | null }
  | { type: 'request_sessions' }
  | { type: 'rename_session'; session_id: string; title: string }
  | { type: 'move_session'; session_id: string; workspace_path: string }
  | { type: 'delete_session'; session_id: string }
  | { type: 'load_session'; session_id: string }
  | { type: 'new_session' }
  | { type: 'request_capabilities' }
  | { type: 'toggle_capability'; id: string }
  | { type: 'request_auth' }
  | { type: 'auth_login'; provider: string }
  | { type: 'auth_logout'; provider: string }
  | { type: 'auth_set_api_key'; provider: string; key: string }
  | { type: 'request_providers' }
  | { type: 'save_provider'; id: string; base_url: string; require_api_key: boolean }
  | { type: 'remove_provider'; id: string }
  | { type: 'request_settings' }
  | { type: 'set_context_length'; length: number | null }
  | { type: 'set_agent_group_settings'; settings: { autoDeploy: boolean; writePolicy: string } }
  | { type: 'set_open_ai_flex'; enabled: boolean }
  | { type: 'set_service_backend'; service: string; backend: string; server?: string | null }
  | { type: 'request_web_search_status' | 'plan_web_search_setup' | 'test_web_search' }
  | { type: 'install_web_search'; target: string }
  | { type: 'set_web_search_endpoint'; url?: string | null }
  | { type: 'set_appearance'; appearance: string }
  | { type: 'set_theme'; mode: 'dark' | 'light' | 'both'; value: string }
  | { type: 'request_sandbox' }
  | { type: 'update_sandbox'; action: SandboxAction }
  | { type: 'start_debate'; topic: string; models?: DebateModels | null }
  | { type: 'extension_command'; command: string; args?: string[] }

export type TaskSchedule = { kind: 'at'; at: string } | { kind: 'interval'; seconds: number } | { kind: 'quota_reset' }
export interface TaskDraft { name: string; prompt: string; folder: string; model: string; schedule: TaskSchedule }
export interface ScheduledTask {
  id: string; draft: TaskDraft; enabled: boolean; running: boolean
  next_run: string | null; last_run: string | null; last_result: string | null; session_id: string | null
}
export type TaskAction = { action: 'save'; id: string | null; draft: TaskDraft }
  | { action: 'set_enabled'; id: string; enabled: boolean } | { action: 'delete'; id: string }
export interface DebateModels { pro: string; con: string; jury: string }
export interface DebateState {
  topic: string; status: string; models: DebateModels; verdict: string | null
  speeches: Array<{ stage: number; pro: boolean; text: string }>
  ballots: Array<{ pro: number[]; con: number[]; reason: string }>
}

export interface RemoteAuthStatus {
  required: boolean
  authenticated: boolean
  key: boolean
  passkey: boolean
  enrollmentValid?: boolean
}

export interface RemoteHello {
  type: 'hello'
  min_version: number
  max_version: number
  client_id?: string | null
  workspace?: string | null
  session_id?: string | null
  last_sequence?: number | null
  last_revision?: number | null
}

// Shared UI projections authored by Rust UI/shell.rs. Adapters render these
// semantic views; visibility and transition rules are never reimplemented here.
export type ShellSurface = 'navigation' | 'inspector' | 'models' | 'settings' | 'agents'
export type ShellAction =
  | { type: 'set_layout'; layout: 'compact' | 'expanded' }
  | { type: 'open_navigation' | 'close_navigation' | 'toggle_inspector' | 'close_inspector'
      | 'open_models' | 'close_models' | 'open_settings' | 'close_settings'
      | 'open_agents' | 'close_agents' | 'dismiss' }
export interface ShellState {
  layout: 'compact' | 'expanded'
  navigation: boolean
  inspector: boolean
  models: boolean
  settings: boolean
  agents: boolean
}
export interface ShellView {
  layout: 'compact' | 'expanded'
  views: Array<{
    kind: ShellSurface | 'workspace'
    placement: 'hidden' | 'docked' | 'overlay' | 'content'
    children: Array<'session_header' | 'conversation' | 'composer'>
  }>
  skip_conversation: boolean
  dismiss: ShellSurface | null
}
export type ToolbarAction = { type: 'activate'; value: string } | { type: 'choose'; value: { id: string; value: string } } | { type: 'choose_workspace'; value: { id: string; source_workspace: string } }
export interface ToolbarControl { id: string; label: string; icon: 'menu'|'new_session'|'controls'|'interrupt'|'model'|'reasoning'|'goal'|'settings'|'sessions'|'files'|'capabilities'; kind: 'button'|'choice'|'toggle'; value: string; enabled: boolean; pressed: boolean | null; options: {value:string;label:string;description:string}[] }
export interface ToolbarWorkspaceChoice { id: string; path: string; label: string; selected: boolean }
export interface ToolbarView { groups: {id:string;controls:ToolbarControl[]}[]; quick_title:string; quick_sections:('workspace'|'response'|'permissions'|'sandbox'|'context'|'usage')[]; sandbox_controls?:ToolbarControl[]; workspace_choices?:ToolbarWorkspaceChoice[]; workspace_source?:string }
export interface UiProjection {
  toolbar?: ToolbarView
  ui_revision: number
  state: ShellState
  view: ShellView
  application?: ApplicationView
}

// Rust UI/application.rs and UI/navigation.rs own this application structure.
// Screen keeps its Rust serde variant spelling; Content and WorkspaceView use
// their declared snake_case serde names.
export type ApplicationContent = 'home' | 'session' | 'files' | 'diff' | 'agents' | 'auxiliary'
export type ApplicationScreen =
  | 'Chat' | 'Debate' | 'Models' | 'Reasoning' | 'Goal' | 'Sessions' | 'Capabilities'
  | 'CapabilityDetail' | 'Auth' | 'AuthKey' | 'Providers' | 'ProviderEdit' | 'Settings'
  | 'SandboxPresets' | 'SandboxPolicy' | 'SettingsEdit' | 'Status' | 'Help' | 'Files'
  | 'Diff' | 'Agents' | 'AgentGroup' | 'Views'
export interface ApplicationView {
  content: ApplicationContent
  surfaces: ApplicationScreen[]
  overlays: ApplicationScreen[]
  workspace_children: Array<'session_header' | 'conversation' | 'composer'>
}

export type ResourceTarget =
  | { type: 'current_session' }
  | { type: 'session' | 'task'; value: string }
  | { type: 'files' | 'file' | 'diff'; value: string }
  | { type: 'status' }
export type ResourceKind = 'session' | 'view' | 'file' | 'diff' | 'task'
export interface ResourceChanges { added: number; removed: number }
export interface HomeResourceView {
  target: ResourceTarget
  kind: ResourceKind
  title: string
  context: string
  age: string
  detail: string
  changes: ResourceChanges | null
}
export type HomeRow =
  | { type: 'heading' | 'message'; value: string }
  | { type: 'item'; value: HomeResourceView }
  | { type: 'gap' }
export interface HomeView {
  workspace: string
  overview_label: string
  summary: string
  providers: HomeProviderUsage[]
  recent: HomeResourceView[]
  activity: HomeRow[]
  selected: ResourceTarget | null
  inspector: HomeResourceView | null
  open_label: string
  new_session_label: string
  recent_empty: string
  inspector_empty: string
  usage_empty_label: string
  usage_label: string
}
export interface HomeProviderUsageWindow { label: string; used_percent: number }
export interface HomeProviderUsage {
  provider: string
  available: boolean
  windows: HomeProviderUsageWindow[]
  message: string | null
}
export type HomeAction =
  | { type: 'select' | 'open'; value: ResourceTarget }
  | { type: 'move_selection'; value: number }
  | { type: 'new_session' }
export type SurfaceId = number
export interface DiffView {
  id: SurfaceId
  root: string
  files: string[]
  selected: string | null
  full: boolean
}
export type DiffAction =
  | { type: 'select_file'; value: { view: SurfaceId; target: string } }
  | { type: 'set_full'; value: { view: SurfaceId; full: boolean } }
export interface WorkspaceFileRow {
  name: string; path: string; directory: boolean; size: number
  items: number | null; modified: number | null; status: string | null
}
export interface WorkspaceFileInfo {
  path: string; name: string; size: number; modified: number | null; created: number | null
  permissions: string | null; lines: number | null; status: string | null
  preview?: { lines: string[]; truncated: boolean; message: string | null } | null
  added: number | null; removed: number | null
}
export interface WorkspaceFilesView {
  root: string; path: string; parent: string | null; branch: string
  entries: WorkspaceFileRow[]; selected: string | null; info: WorkspaceFileInfo | null
}
export interface WorkspaceChangeRow { path: string; status: string; added: number | null; removed: number | null }
export interface WorkspaceChangesView {
  root: string; branch: string; files: WorkspaceChangeRow[]
  selected: string | null; full: boolean; patch: string[]; message: string | null
}
export interface HomeUiEffect { open: ResourceTarget | null }

// Rust UI/agents.rs owns these application views and effects.
export type AgentAction =
  | { type: 'select'; value: string | null }
  | { type: 'submit_draft'; value: string }
  | { type: 'open' | 'close' | 'steer' | 'stop' | 'create_group' | 'run_group'
      | 'cancel_group' | 'stop_group' | 'remove' | 'agent_group' | 'inspect_group' | 'cancel_draft' }
export type AgentIcon = 'add' | 'play' | 'stop' | 'remove' | 'settings' | 'refresh' | 'message' | 'tool' | 'complete' | 'error'
export type AgentTone = 'active' | 'error' | 'waiting' | 'complete' | 'idle'
export interface AgentControl { label: string; icon: AgentIcon; enabled: boolean; visible: boolean; action: AgentAction }
export interface AgentUiState { open: boolean; selected: string | null; creating_group: boolean; input_focused: boolean }
export interface AgentUiEffect { open_group_settings: boolean; submitted_text: string | null }
export interface AgentsView {
  state: AgentUiState
  group: AgentGroupItem
  group_status: { key: string; label: string; tone: AgentTone }
  title: string
  headline: string
  accessible_label: string
  empty_title: string
  empty_message: string
  composer_hint: string
  create_hint: string
  create_control: AgentControl
  settings_control: AgentControl
  result: string | null
  members: Array<{ member: AgentMemberItem; status: { key: string; label: string; tone: AgentTone }; selected: boolean; select_action: AgentAction }>
  feed: Array<{ id: string; sequence: number | null; at: string; kind: string; detail: string; member_id: string | null; actor: string; icon: AgentIcon; running: boolean; tool: string | null }>
  findings: Array<{ member_id: string; task_id: string; at: string; summary: string; actor: string }>
  active_count: number
  waiting_count: number
  group_controls: AgentControl[]
  selection_controls: AgentControl[]
  sections: Array<{ kind: 'objective' | 'result' | 'members' | 'activity' | 'findings'; label: string; visible: boolean; layout: 'full_width' | 'column' }>
}

export type ConversationAction =
  | { type: 'toggle' | 'copy' | 'edit' | 'regenerate'; value: string }
  | { type: 'select'; value: string | null }
  | { type: 'move_selection'; value: number }
  | { type: 'set_expand_all' | 'set_inspect_work'; value: boolean }
  | { type: 'reset' }
export type ConversationIcon = 'terminal' | 'edit' | 'file' | 'search' | 'folder' | 'screen' | 'web' | 'mcp' | 'skill' | 'tool' | 'reasoning' | 'info' | 'error' | 'copy' | 'refresh' | 'activity'
export interface ConversationDetail { title: string; content: string; monospaced: boolean; is_error: boolean; has_background: boolean }
// Semantic tool views projected by Rust UI/conversation/types.rs. Hosts paint
// these records; they must not reconstruct edits or re-read current files.
export interface ToolExternalized { artifact_id: string | null; bytes: number | null }
export interface ToolDiffLine { kind: 'context' | 'added' | 'removed' | 'omitted'; old: number | null; new: number | null; text: string }
export interface ToolDiffHunk { old_start: number; old_end: number | null; new_start: number; new_end: number | null; lines: ToolDiffLine[]; truncated: boolean; header?: string }
export interface ToolDiffFile { path: string; previous_path: string | null; operation: string; hunks: ToolDiffHunk[]; warnings: string[]; has_diff: boolean; truncated: boolean; added?: number; removed?: number }
export interface ToolOutputStream { text: string; bytes: number | null; truncated: boolean; tail: boolean }
export interface ToolTerminalDetail {
  type: 'terminal'; working_directory: string | null; command: string | null
  state: 'waiting' | 'running' | 'background_job' | 'succeeded' | 'failed' | 'cancelled' | 'timed_out' | 'interrupted'
  exit_code: number | null; duration_ms: number | null; stdout: ToolOutputStream | null; stderr: ToolOutputStream | null
  combined: string | null; job_id: string | null; artifact_id: string | null; windowed: boolean
  /** State, exit code and duration as one caption, projected by Rust. */
  status?: string
}
export interface ToolSourceFile {
  path: string; start_line: number | null; end_line: number | null; total_lines: number | null; next_start_line: number | null
  availability: 'lines' | 'preview' | 'pending' | 'failed'; lines: Array<{ number: number; text: string }>; artifact_id: string | null; error: string | null
}
export type ConversationRichDetail =
  | ToolTerminalDetail
  | { type: 'diff'; files: ToolDiffFile[]; externalized: ToolExternalized | null }
  | { type: 'source'; files: ToolSourceFile[] }
  | { type: 'diagnostics'; items: Array<{ severity: string; path: string | null; line: number | null; column: number | null; message: string }> }
  | { type: 'notice'; message: string; is_error: boolean }
export interface ConversationTrace {
  id: string; title: string; summary: string | null; status_label: string | null; metadata: string | null; icon: ConversationIcon; active: boolean; expanded: boolean; details: ConversationDetail[]
  rich?: ConversationRichDetail[]; raw?: ConversationDetail[]; raw_expanded?: boolean
  /** Presentation derived by Rust: hosts render these instead of parsing status copy. */
  label?: string; context?: string; attention?: { label: string; kind: 'approval' | 'problem' }; has_details?: boolean
}
export interface ConversationActivityEvent { type: 'activity' | 'tool' | 'skill' | 'mcp'; key: string; trace: ConversationTrace }
export interface ConversationActivityGroup { id: string; events: ConversationActivityEvent[]; summary: string; narration?: string | null; thinking?: string | null; status_label?: string | null; active: boolean; failed: boolean; awaits_permission: boolean; expanded: boolean }
export interface ConversationControl { label: string; icon: ConversationIcon; action: ConversationAction; enabled: boolean }
export type ConversationDisplayItem =
  | { type: 'entry'; id: string; entry: ConversationEntry; controls: ConversationControl[]; prompt?: { preview: string; expanded: boolean } }
  | { type: 'activity'; id: string; group: ConversationActivityGroup }
  | { type: 'reasoning'; id: string; content: string; summary: string | null; is_active: boolean; trace: ConversationTrace }
export interface ConversationView { items: ConversationDisplayItem[]; last_user_id: string | null; last_assistant_id: string | null; streaming_text: string; streaming: boolean; preparing: boolean; preparing_label: string; thinking?: boolean; error: string | null; selected: string | null }
export interface ConversationUiEffect { copy: { entry_id: string; text: string } | null; edit_draft: string | null }

export interface ComposerContext { workspace: string; session_id: string | null; unsaved_generation: number }
export type ComposerMode = { type: 'draft' } | { type: 'edit_last'; has_attachments: boolean }
export interface ComposerAttachmentSnapshot { id: string; name: string; attachment_id: string | null; ready: boolean; error: string | null }
export interface EditorSnapshot { context: ComposerContext; text: string; revision: number; mode: ComposerMode; attachments: ComposerAttachmentSnapshot[] }
export type ComposerDestination = 'models' | 'sessions' | 'settings' | 'memories' | 'reasoning' | 'goal' | 'agents' | 'files' | 'views' | 'capabilities' | 'permissions' | 'status' | 'auth' | 'providers' | 'debate' | 'help'
export interface ComposerPermissionTarget { kind: 'shell' | 'native_app'; id: string }
export type ComposerAction =
  | { type: 'update_editor' | 'submit' | 'cancel_edit'; value: EditorSnapshot }
  | { type: 'interrupt' | 'new_session' }
  | { type: 'select_suggestion'; value: { editor: EditorSnapshot; command: string } }
  | { type: 'respond_permission'; value: { target: ComposerPermissionTarget; allow: boolean; session?: boolean } }
  | { type: 'answer_question'; value: { id: string; answer: string | null } }
export type ComposerIcon = 'send' | 'stop' | 'edit' | 'close' | 'terminal' | 'application' | 'allow' | 'deny'
export interface ComposerControl { label: string; icon: ComposerIcon; action: ComposerAction; enabled: boolean }
export interface ComposerPermissionView { target: ComposerPermissionTarget; title: string; detail: string; operation: string; reason: string; icon: ComposerIcon; controls: ComposerControl[] }
export interface ComposerQuestionView { id: string; question: string; options: string[]; allow_custom: boolean; enabled: boolean }
export interface ComposerView { context: ComposerContext; editor: EditorSnapshot; placeholder: string; editable: boolean; can_submit: boolean; primary_control: ComposerControl; edit_banner: string | null; cancel_edit_control: ComposerControl | null; permissions: ComposerPermissionView[]; question?: ComposerQuestionView | null; suggestions: ComposerSuggestion[] }
export interface ComposerSuggestion { command: string; description: string; destination: ComposerDestination | null; arguments?: string | null }
export interface ComposerUiEffect { accepted_editor: EditorSnapshot | null; cancel_edit: EditorSnapshot | null; destination: ComposerDestination | null; replace_editor: { editor: EditorSnapshot; text: string } | null }

export type SettingsIcon = 'appearance' | 'settings' | 'memory' | 'web' | 'model' | 'reasoning' | 'context' | 'theme' | 'policy' | 'agents' | 'permissions' | 'provider' | 'capabilities'
export type SettingsDestination = 'memories' | 'models' | 'reasoning' | 'agents' | 'permissions' | 'auth' | 'providers' | 'capabilities'
export type SettingsEditorKind = 'context_length' | 'dark_theme' | 'light_theme' | 'web_endpoint'
export type SettingsAction =
  | { type: 'select'; value: string | null }
  | { type: 'move_selection'; value: number }
  | { type: 'activate' | 'submit_editor'; value: string }
  | { type: 'set_choice'; value: { id: string; value: string } }
  | { type: 'set_toggle'; value: { id: string; enabled: boolean } }
  | { type: 'cancel_editor' | 'refresh' }
export interface SettingsOption { value: string; label: string; selected: boolean; action: SettingsAction }
export interface SettingsControl { id: string; label: string; detail: string; icon: SettingsIcon; kind: 'toggle' | 'choice' | 'navigation' | 'editor'; value: string; checked: boolean | null; enabled: boolean; options: SettingsOption[]; action: SettingsAction; provider: string | null; action_label: string }
export interface SettingsSection { id: string; label: string; icon: SettingsIcon; controls: SettingsControl[] }
export interface SettingsEditorView { kind: SettingsEditorKind; label: string; value: string; hint: string }
export interface SettingsView { title: string; subtitle: string; sections: SettingsSection[]; selected: string | null; editor: SettingsEditorView | null; notice: string | null; working: boolean }
export interface SettingsUiEffect { destination: SettingsDestination | null; accepted_editor: SettingsEditorView | null }

export type RemoteServerMessage =
  | { version: number; type: 'shell_job'; payload: ShellJobResponse }
  | { version: number; type: 'workspace_switch_requested'; id: string; path: string; source_workspace: string }
  | { version: number; type: 'ui_home'; home_revision: number; request_id?: string | null; view: HomeView }
  | { version: number; type: 'ui_diff'; diff_revision: number; request_id?: string | null; views: DiffView[] }
  | { version: number; type: 'workspace_files'; request_id?: string | null; view: WorkspaceFilesView }
  | { version: number; type: 'workspace_changes'; request_id?: string | null; view: WorkspaceChangesView }
  | { version: number; type: 'ui_home_effect'; request_id?: string | null; open: ResourceTarget | null }
  | { version: number; type: 'ui_settings'; settings_revision: number; request_id?: string | null; view: SettingsView; effect?: SettingsUiEffect | null }
  | { version: number; type: 'ui_composer'; composer_revision: number; request_id?: string | null; view: ComposerView; effect?: ComposerUiEffect | null }
  | { version: number; type: 'ui_conversation'; conversation_revision: number; request_id?: string | null; view: ConversationView; effect?: ConversationUiEffect | null }
  | { version: number; type: 'ui_agents'; agents_revision: number; request_id?: string | null; view: AgentsView; effect?: AgentUiEffect | null }
  | ({ version: number; type: 'ui_state'; request_id?: string | null } & UiProjection)
  | { version: number; type: 'welcome'; client_id: string; workspace: string; session_id?: string | null; sequence: number; revision: number; resumed: boolean }
  | { version: number; type: 'snapshot'; sequence: number; revision: number; state: BridgeState }
  | { version: number; type: 'state_update'; sequence: number; revision: number; patch: Partial<BridgeState> }
  | { version: number; type: 'assistant_delta'; sequence: number; revision: number; entry_id?: string | null; delta: string; content: string; reset: boolean }
  | { version: number; type: 'reasoning_delta'; sequence: number; revision: number; entry_id?: string | null; delta: string; content: string; summary: boolean; reset: boolean }
  | { version: number; type: 'conversation_entry'; sequence: number; revision: number; entry: ConversationEntry }
  | { version: number; type: 'conversation_reset'; sequence: number; revision: number; conversation: ConversationEntry[] }
  | { version: number; type: 'tool_update'; sequence: number; revision: number; entry: ConversationEntry; tool_call?: ConversationToolCall | null }
  | { version: number; type: 'activity_update'; sequence: number; revision: number; entry: ConversationEntry; activity: ModelActivity }
  | { version: number; type: 'ack'; request_id?: string | null }
  | { version: number; type: 'error'; code: string; message: string; fatal: boolean; request_id?: string | null; supported_min_version: number; supported_max_version: number }
  | { version: number; type: 'pong'; nonce?: string | null }

export interface RemoteResumeState {
  clientId?: string | null
  workspace?: string | null
  sessionId?: string | null
  lastSequence?: number | null
  lastRevision?: number | null
}

export function encodeHello(resume: RemoteResumeState): string {
  return JSON.stringify({
    type: 'hello',
    min_version: REMOTE_PROTOCOL_MIN_VERSION,
    max_version: REMOTE_PROTOCOL_MAX_VERSION,
    client_id: resume.clientId ?? null,
    workspace: resume.workspace ?? null,
    session_id: resume.sessionId ?? null,
    last_sequence: resume.lastSequence ?? null,
    last_revision: resume.lastRevision ?? null,
  })
}

export function encodeCommand(command: FrontendCommand, requestId?: string): string {
  return JSON.stringify({
    type: 'command',
    version: REMOTE_PROTOCOL_VERSION,
    request_id: requestId ?? null,
    command,
  })
}

export function encodePing(nonce?: string): string {
  return JSON.stringify({ type: 'ping', version: REMOTE_PROTOCOL_VERSION, nonce: nonce ?? null })
}

export function decodeServerMessage(raw: string): RemoteServerMessage | null {
  let parsed: unknown
  try {
    parsed = JSON.parse(raw)
  } catch {
    return null
  }
  if (!parsed || typeof parsed !== 'object') return null
  const value = parsed as Record<string, unknown>

  return typeof value.type === 'string' ? value as RemoteServerMessage : null
}
