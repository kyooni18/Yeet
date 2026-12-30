import { State, withAnimation } from '@munar/core'
import { snappy } from './motion'
import { releaseModal, setSheetOrigin } from './modal'
import { releaseDrawer, type DrawerId } from './drawer'
import type { ToolbarControl } from '@/remote/protocol'
import { remoteStore } from '@/store/remoteStore'
import { bindElement } from './dom'

/** Full snapshot for effects and small controls. Heavy views use stable slices. */
export const remote = State(remoteStore.getSnapshot())
export const connection = State(remote.value.connection)
export const runtimeState = State(remote.value.state)
export const conversationView = State(remote.value.conversation)
export const workspaceFiles = State(remote.value.workspaceFiles)
export const workspaceChanges = State(remote.value.workspaceChanges)
export const toolbarView = State(remote.value.ui?.toolbar)
export const currentSessions = State(remote.value.currentWorkspaceSessions)
export const activeAgents = State(remote.value.agents?.active_count ?? 0)
export const statusSnapshot = State(remote.value)
export const streaming = State(remote.value.state.is_streaming)
/** The composer projection alone: the full snapshot is replaced on every streamed chunk. */
export const composerView = State(remote.value.composer)

/** Session list entry. The client shows one list, never one list per workspace. */
export interface ListedSession {
  id: string
  title: string
  updated_at: string
  model: string
  message_count: number
  workspace_path: string
  workspace_label: string
}

function workspaceLabel(state: typeof remote.value.state, path: string): string {
  const workspace = state.known_workspaces.find(item => item.id === path || item.path === path)
  return workspace?.display_name || path.split('/').filter(Boolean).pop() || path
}

function sessionCatalogFrom(snapshot: typeof remote.value): ListedSession[] {
  const byId = new Map<string, ListedSession>()
  const add = (session: any, workspacePath: string) => {
    if (session?.id && !byId.has(session.id)) {
      byId.set(session.id, { ...session, workspace_path: workspacePath, workspace_label: workspaceLabel(snapshot.state, workspacePath) })
    }
  }
  for (const group of snapshot.state.workspace_session_groups ?? []) {
    const workspace = snapshot.state.known_workspaces.find(item => item.id === group.workspace_id)
    const path = workspace?.path || group.workspace_id
    for (const session of group.sessions) add(session, path)
  }
  // Servers without a workspace catalog still list the current workspace.
  if (!byId.size) for (const session of snapshot.currentWorkspaceSessions) add(session, snapshot.state.workspace_root || '')
  return [...byId.values()].sort((left, right) => (right.updated_at || '').localeCompare(left.updated_at || ''))
}

export const sessionCatalog = State(sessionCatalogFrom(remoteStore.getSnapshot()))

/** Only label rows when the single list actually mixes workspaces. */
export function spansWorkspaces(): boolean {
  return new Set(sessionCatalog.value.map(session => session.workspace_path)).size > 1
}

/** A cross-workspace pick waits for its workspace handshake before loading. */
let pendingSession: { id: string; workspace: string } | null = null
// One linear pass, not a findIndex for every item on every editor acknowledgement.
// Every projection arrives as freshly parsed JSON, so unchanged rows are reused
// by content: views keyed on an identical object skip re-rendering entirely,
// which keeps streaming cost proportional to what changed, not transcript size.
// Only the newest rows are mounted; older ones are revealed on request, so DOM
// size and per-update work stay bounded during long sessions.
const TRANSCRIPT_WINDOW = 120
type SpacedItem = NonNullable<typeof remote.value.conversation>['items'][number] & { spacing: string }
let spacedCache = new Map<string, { signature: string; item: SpacedItem }>()
let lastSpaced: SpacedItem[] = []
let transcriptLimit = TRANSCRIPT_WINDOW
// Mün's keyed reconciler misplaces rows when a list is prepended to twice in a
// row, so each reveal remounts the window under fresh keys instead.
let transcriptGeneration = 0
export function transcriptKey(item: { id: string | number }): string {
  return transcriptGeneration + ':' + item.id
}
export const hiddenTranscriptCount = State(0)
function spacedItems(view: typeof remote.value.conversation): SpacedItem[] {
  const items = view?.items ?? []
  const start = Math.max(0, items.length - transcriptLimit)
  hiddenTranscriptCount.value = start
  const next = new Map<string, { signature: string; item: SpacedItem }>()
  const result: SpacedItem[] = []
  for (let index = start; index < items.length; index++) {
    const item = items[index]
    const spacing = !index || (item.type !== 'entry' && items[index - 1].type !== 'entry') ? '0' : '24px'
    const signature = spacing + JSON.stringify(item)
    const key = String(item.id)
    const cached = spacedCache.get(key)
    const entry = cached && cached.signature === signature ? cached : { signature, item: Object.freeze({ ...item, spacing }) }
    next.set(key, entry)
    result.push(entry.item)
  }
  spacedCache = next
  // Same rows, same array: a streamed chunk changes only the reply being written, and a
  // fresh array would re-render the whole thread to find that out.
  if (result.length === lastSpaced.length && result.every((item, index) => item === lastSpaced[index])) return lastSpaced
  lastSpaced = result
  return result
}
export const transcriptItems = State(spacedItems(remote.value.conversation))

const TRANSCRIPT_ROWS = ':scope > .message-block, :scope > .activity-group, :scope > .reasoning-trace'
/** Reveal older rows without moving what the reader is looking at. */
export function showEarlierTranscript() {
  const element = conversationElement
  const content = element?.firstElementChild
  const top = (node: Element) => node.getBoundingClientRect().top
  const previousFirst = content?.querySelector(TRANSCRIPT_ROWS)
  const offset = element && previousFirst ? top(previousFirst) - top(element) : 0
  const hiddenBefore = hiddenTranscriptCount.value
  transcriptLimit += TRANSCRIPT_WINDOW
  transcriptGeneration += 1
  transcriptItems.value = spacedItems(conversationView.value)
  const revealed = hiddenBefore - hiddenTranscriptCount.value
  if (!element || !content || !previousFirst || revealed <= 0) return
  // The row that was first is now `revealed` rows down. Re-pin it until it has held its
  // place for a few frames in a row (rows near the viewport take their real height once
  // laid out, which is later on a slow device), within a bounded number of frames.
  let frames = 36
  let steady = 0
  const settle = () => {
    const anchor = content.querySelectorAll(TRANSCRIPT_ROWS)[revealed]
    let drift = 0
    if (anchor) {
      drift = top(anchor) - top(element) - offset
      if (Math.abs(drift) > 0.5) element.scrollTop += drift
    }
    steady = Math.abs(drift) > 0.5 ? 0 : steady + 1
    if (--frames > 0 && steady < 6) requestAnimationFrame(settle)
  }
  requestAnimationFrame(settle)
}

function resetTranscriptWindow() {
  if (transcriptLimit === TRANSCRIPT_WINDOW) return
  transcriptLimit = TRANSCRIPT_WINDOW
  transcriptItems.value = spacedItems(conversationView.value)
}

export type Page = 'chat' | 'files' | 'diff' | 'agents' | 'tasks' | 'debate' | 'extensions'
export type Sheet = 'none' | 'settings' | 'model' | 'reasoning' | 'permissions' | 'auth' | 'providers' | 'capabilities' | 'agent-settings' | 'session' | 'workspace' | 'keys'

const wide = () => window.matchMedia('(min-width: 900px)').matches
const desktop = () => window.matchMedia('(min-width: 1280px)').matches
const touch = () => window.matchMedia('(hover: none), (pointer: coarse)').matches
/** A pane's last explicit open/closed choice on a layout where it docks; null until made. */
function panePreference(key: string): boolean | null {
  try {
    const saved = localStorage.getItem(key)
    return saved == null ? null : saved === 'open'
  } catch { return null }
}
function savePanePreference(key: string, open: boolean) {
  try { localStorage.setItem(key, open ? 'open' : 'closed') } catch { /* Private browsing. */ }
}
const SIDEBAR_KEY = 'yeet.remote.sidebar'
const INSPECTOR_KEY = 'yeet.remote.inspector'
let preferredSidebar = panePreference(SIDEBAR_KEY)
let preferredInspector = panePreference(INSPECTOR_KEY)

export const page = State<Page>('chat')
export const sheet = State<Sheet>('none')
export const sidebarOpen = State(wide() && (preferredSidebar ?? true))
export const isWide = State(wide())
export const isDesktop = State(desktop())
/** Coarse or hover-less pointer: controls grow to 44px targets. */
export const isTouch = State(touch())
/** Controls take 44px targets on touch devices and on narrow layouts. */
export const isRoomy = () => isTouch.value || !isWide.value
export const inspectorOpen = State(desktop() && (preferredInspector ?? true))
export const inspectorTab = State<'status' | 'changes' | 'files'>('status')
export const toast = State('')
export const sessionQuery = State('')
/** Local draft, initialized only when the shared settings editor opens. */
export const settingsEditorValue = State('')
export const managedSession = State<{ id: string; title: string } | null>(null)

export const sessionTitle = State('')
export const sessionWorkspace = State('')
export const sessionConfirming = State(false)

export function manageSession(id: string, title: string) {
  sessionTitle.value = title
  sessionWorkspace.value = ''
  sessionConfirming.value = false
  managedSession.value = { id, title }
  openSheet('session')
}

/** Route every destination advertised by the Remote host to a real surface. */
export function navigateDestination(destination: string) {
  if (destination === 'models') openSheet('model')
  else if (destination === 'sessions') { openSheet('none'); openPage('chat'); toggleSidebar(true) }
  else if (destination === 'agents') { openSheet('none'); openPage('agents') }
  else if (['settings', 'reasoning', 'permissions', 'auth', 'providers', 'capabilities'].includes(destination)) openSheet(destination as Sheet)
}

/** Run clock: one tick per second while work is running, read by `elapsed()`. */
export const tick = State(0)
let runStartedAt = 0
let tickTimer: number | undefined

function busyIn(snapshot: typeof remote.value): boolean {
  return snapshot.state.is_streaming || !!snapshot.conversation?.preparing || (snapshot.agents?.active_count ?? 0) > 0
}
/**
 * Whether the session is busy, and whether it is reasoning without output. Their inputs
 * (the snapshot, the conversation) are replaced on every streamed chunk while the answers
 * hold for a whole run. Views read these booleans, which only notify when the answer flips,
 * so the shell and the chat surface do not re-render per chunk just to learn nothing changed.
 */
const busy = State(busyIn(remote.value))
const reasoningOnly = State(!!remote.value.conversation?.thinking)
export function isWorking(): boolean { return busy.value }
export function isThinking(): boolean { return reasoningOnly.value }

export function formatElapsed(totalSeconds: number): string {
  const seconds = Math.max(0, Math.floor(totalSeconds))
  const hours = Math.floor(seconds / 3600)
  const minutes = Math.floor((seconds % 3600) / 60)
  const secs = seconds % 60
  if (hours > 0) return `${hours}h ${minutes}m ${String(secs).padStart(2, '0')}s`
  if (minutes > 0) return `${minutes}m ${String(secs).padStart(2, '0')}s`
  return `${secs}s`
}

function clearRunTimer() {
  if (tickTimer !== undefined) {
    window.clearTimeout(tickTimer)
    tickTimer = undefined
  }
}

function scheduleRunTick() {
  clearRunTimer()
  if (!runStartedAt) return
  const elapsedMs = Math.max(0, Date.now() - runStartedAt)
  const delay = 1000 - (elapsedMs % 1000) + 10
  tickTimer = window.setTimeout(() => {
    if (!runStartedAt || !isWorking()) {
      clearRunTimer()
      return
    }
    tick.value += 1
    scheduleRunTick()
  }, delay)
}

function syncRunClock(working: boolean, reset = false) {
  if (working) {
    if (!runStartedAt || reset) {
      runStartedAt = Date.now()
      tick.value += 1
      scheduleRunTick()
    }
  } else {
    runStartedAt = 0
    clearRunTimer()
  }
}

export function elapsed(): string {
  void tick.value // re-render the clock label each second, and only the label
  if (!runStartedAt) return ''
  const seconds = Math.max(0, Math.floor((Date.now() - runStartedAt) / 1000))
  return formatElapsed(seconds)
}

syncRunClock(busy.value)


export const connected = () => connection.value === 'connected'

export function activeDrawer(): DrawerId | null {
  if (inspectorOpen.value && !isDesktop.value) return 'workspace-panel'
  if (sidebarOpen.value && !isWide.value) return 'sidebar'
  return null
}

export function closeDrawer() {
  const drawer = activeDrawer()
  if (drawer === 'workspace-panel') toggleInspector(false)
  else if (drawer === 'sidebar') toggleSidebar(false)
}

export function toggleSidebar(open = !sidebarOpen.value) {
  // Only the docked sidebar's state is a preference; the narrow drawer always starts closed.
  if (isWide.value && open !== sidebarOpen.value) {
    preferredSidebar = open
    savePanePreference(SIDEBAR_KEY, open)
  }
  if (!open) releaseDrawer('sidebar')
  else if (!isWide.value) releaseDrawer('workspace-panel')
  withAnimation(snappy, () => {
    sidebarOpen.value = open
    if (open && !isWide.value) inspectorOpen.value = false
  })
}

export function refreshInspector() {
  if (!connected()) return
  if (inspectorTab.value === 'status') remoteStore.refreshProviderUsage()
  remoteStore.requestChanges(remote.value.workspaceChanges?.selected ?? null, false)
  if (inspectorTab.value === 'files') remoteStore.requestFiles(remote.value.workspaceFiles?.path ?? '', remote.value.workspaceFiles?.selected ?? null)
}

export function toggleInspector(open = !inspectorOpen.value) {
  preferredInspector = open
  savePanePreference(INSPECTOR_KEY, open)
  if (!open) releaseDrawer('workspace-panel')
  else if (!isWide.value) releaseDrawer('sidebar')
  withAnimation(snappy, () => {
    inspectorOpen.value = open
    if (open && !isWide.value) sidebarOpen.value = false
  })
  if (open) refreshInspector()
}

export function selectInspectorTab(tab: 'status' | 'changes' | 'files') {
  inspectorTab.value = tab
  if (tab === 'files' && connected()) remoteStore.requestFiles(remote.value.workspaceFiles?.path ?? '', remote.value.workspaceFiles?.selected ?? null)
}

export function openPage(next: Page) {
  page.value = next
  if (next === 'files') remoteStore.requestFiles(remote.value.workspaceFiles?.path ?? '', null)
  if (next === 'diff') remoteStore.requestChanges(remote.value.workspaceChanges?.selected ?? null, false)
  if (next === 'tasks') remoteStore.send({ type: 'request_tasks' })
  if (!isWide.value) toggleSidebar(false)
  if (!isDesktop.value && inspectorOpen.value) toggleInspector(false)
}

export function openSheet(next: Sheet) {
  if (next === 'settings') remoteStore.sendSettingsUi({ type: 'refresh' })
  if (next === 'model') remoteStore.send({ type: 'request_models' })
  if (next === 'auth') remoteStore.send({ type: 'request_auth' })
  if (next === 'providers') remoteStore.send({ type: 'request_providers' })
  if (next === 'capabilities') remoteStore.send({ type: 'request_capabilities' })
  if (next === 'permissions') remoteStore.send({ type: 'request_sandbox' })
  if (next !== 'none') {
    if (sheet.value === 'none') setSheetOrigin(activeDrawer())
    if (!isWide.value) toggleSidebar(false)
    if (!isDesktop.value && inspectorOpen.value) toggleInspector(false)
  }
  if (next === 'none') releaseModal()
  withAnimation(snappy, () => { sheet.value = next })
}

export function showToast(message: string) {
  withAnimation(snappy, () => { toast.value = message })
  window.setTimeout(() => {
    if (toast.value === message) withAnimation(snappy, () => { toast.value = '' })
  }, 1800)
}

export function toolbarControl(id: string): ToolbarControl | null {
  for (const group of toolbarView.value?.groups ?? []) {
    const control = group.controls.find(item => item.id === id)
    if (control) return control
  }
  return null
}

/** Label of the selected reasoning level, empty when the model has none to choose. */
export function reasoningLabel(): string {
  const control = toolbarControl('reasoning')
  return control?.options?.find(option => option.value === control.value)?.label ?? ''
}

export function newSession() {
  if (remote.value.home) remoteStore.sendHomeUi({ type: 'new_session' })
  else remoteStore.newSession()
  openPage('chat')
}

export function openSession(id: string, workspacePath?: string) {
  const target = (workspacePath ?? '').trim()
  if (target && target !== remote.value.state.workspace_root) {
    // A session belongs to its own workspace: land there before loading it.
    pendingSession = { id, workspace: target }
    remoteStore.switchWorkspace(target)
  } else {
    remoteStore.loadSession(id)
  }
  openPage('chat')
}

export function chooseWorkspace(path: string, id: string) {
  const toolbar = remote.value.ui?.toolbar
  if (toolbar?.workspace_choices && toolbar.workspace_source) {
    remoteStore.sendToolbarUi({ type: 'choose_workspace', value: { id, source_workspace: toolbar.workspace_source } })
  } else {
    remoteStore.switchWorkspace(path)
  }
}

export function workspaces(): { id: string; path: string; label: string; selected: boolean }[] {
  const toolbar = toolbarView.value
  if (toolbar?.workspace_choices) return toolbar.workspace_choices
  const current = runtimeState.value.workspace_root
  return runtimeState.value.known_workspaces.map(item => ({
    id: item.id, path: item.path, label: item.display_name, selected: item.is_current || item.path === current,
  }))
}

export function age(iso: string): string {
  const seconds = Math.max(0, (Date.now() - Date.parse(iso)) / 1000)
  if (!Number.isFinite(seconds)) return ''
  if (seconds < 60) return 'now'
  if (seconds < 3600) return `${Math.floor(seconds / 60)}m`
  if (seconds < 86400) return `${Math.floor(seconds / 3600)}h`
  return `${Math.floor(seconds / 86400)}d`
}

/** `/Users/name/Code/Yeet` → `~/Code/Yeet` for headers. */
export function displayPath(path: string | null | undefined): string {
  return (path ?? '').replace(/^\/(Users|home)\/[^/]+/, '~')
}

export function workspaceLine(): string {
  const snapshot = remote.value
  const path = displayPath(snapshot.currentWorkspace?.path || snapshot.state.workspace_root)
  const branch = snapshot.workspaceFiles?.branch || snapshot.workspaceChanges?.branch || ''
  return [path, branch].filter(Boolean).join(' · ')
}

export function clearSessionSearch() {
  sessionQuery.value = ''
  document.querySelector<HTMLInputElement>('.session-search')?.focus()
}

export function filteredSessions() {
  const needle = sessionQuery.value.trim().toLowerCase()
  const sessions = sessionCatalog.value
  if (!needle) return sessions
  return sessions.filter(session => [session.title, session.model, session.workspace_label, session.workspace_path, session.id]
    .some(value => (value || '').toLowerCase().includes(needle)))
}

/** The sidebar mounts only this many rows until the user expands the list. */
export const SESSION_PREVIEW_COUNT = 30
export const sessionsExpanded = State(false)

/** Rows actually mounted in the sidebar: the first 30 unless expanded. */
export function visibleSessions() {
  const sessions = filteredSessions()
  return sessionsExpanded.value ? sessions : sessions.slice(0, SESSION_PREVIEW_COUNT)
}

export function shortModel(model: string): string {
  return model.split('/').pop() || model
}

const BRANDS: Record<string, string> = {
  gpt: 'GPT', claude: 'Claude', gemini: 'Gemini', llama: 'Llama', mistral: 'Mistral', qwen: 'Qwen',
  deepseek: 'DeepSeek', grok: 'Grok', kimi: 'Kimi', glm: 'GLM', phi: 'Phi', gemma: 'Gemma',
}
const PROVIDERS: Record<string, string> = {
  openai: 'OpenAI', anthropic: 'Anthropic', google: 'Google', openrouter: 'OpenRouter', xai: 'xAI',
  mistral: 'Mistral', deepseek: 'DeepSeek', ollama: 'Ollama', groq: 'Groq', azure: 'Azure', bedrock: 'Bedrock',
}

/**
 * A model id as people say it: `anthropic/claude-opus-5-5` reads "Claude Opus 5.5",
 * `gpt-5.6-sol` reads "GPT-5.6 Sol", `llama-3.1-70b-instruct` reads "Llama 3.1 70B Instruct".
 * Presentation only; the id stays the value that is sent and shown in tooltips.
 */
export function modelName(model: string): string {
  const id = shortModel(model ?? '').replace(/[-_@](\d{8}|latest)$/i, '')
  if (!id) return ''
  const words: string[] = []
  for (const token of id.split(/[-_\s]+/).filter(Boolean)) {
    const previous = words[words.length - 1]
    // Consecutive bare numbers are one version: 5-5 → 5.5.
    if (/^\d+$/.test(token) && previous && /^\d+(\.\d+)*$/.test(previous)) { words[words.length - 1] = `${previous}.${token}`; continue }
    // GPT keeps its hyphen to the version that follows: GPT-5.6, GPT-4o.
    if (previous === 'GPT' && /^\d/.test(token)) { words[words.length - 1] = `GPT-${token}`; continue }
    const brand = BRANDS[token.toLowerCase()]
    const fused = /^([a-z]+)(\d.*)$/i.exec(token)
    if (brand) words.push(brand)
    else if (fused && BRANDS[fused[1].toLowerCase()]) words.push(BRANDS[fused[1].toLowerCase()] + fused[2]) // qwen3 → Qwen3
    else if (/^v\d/i.test(token)) words.push('V' + token.slice(1))
    else if (/^\d+(\.\d+)?[bkm]$/i.test(token)) words.push(token.toUpperCase())
    else if (/^[a-z]/.test(token) && !/\d/.test(token)) words.push(token[0].toUpperCase() + token.slice(1))
    else words.push(token)
  }
  return words.join(' ')
}

/** A provider id as a name: `openai` reads "OpenAI". */
export function providerName(provider: string): string {
  if (!provider) return ''
  return PROVIDERS[provider.toLowerCase()] ?? provider[0].toUpperCase() + provider.slice(1)
}

export function contextLabel(): string {
  const percent = statusSnapshot.value.contextPercent
  return percent == null ? '' : `${Math.round(percent)}% context`
}

/** The percentage alone; the word "context" is a quiet suffix that narrow layouts may drop. */
export function contextPercentLabel(): string {
  const percent = statusSnapshot.value.contextPercent
  return percent == null ? '' : `${Math.round(percent)}%`
}

/** One formatter for the whole session: `toLocaleString` builds one per call, on every render. */
const tokenCount = new Intl.NumberFormat()

export function contextDescription(): string {
  const state = runtimeState.value
  return state.current_context_tokens == null || state.active_model_context_length == null
    ? 'Context usage not reported'
    : `${tokenCount.format(state.current_context_tokens)} / ${tokenCount.format(state.active_model_context_length)} context tokens`
}

function newChatIn(snapshot: typeof remote.value): boolean {
  const view = snapshot.conversation
  return !snapshot.state.is_streaming && !view?.items.length && !view?.streaming_text
}
/**
 * What the thread shows around its rows, held as plain values so a streamed chunk notifies
 * only the reply being written (`streamingText`), not every view that asks whether there is
 * a conversation, a working row or an error.
 */
export const streamingText = State(remote.value.conversation?.streaming_text ?? '')
const threadFacts = (snapshot: typeof remote.value) => {
  const view = snapshot.conversation
  return {
    content: !!(view?.items.length || view?.streaming_text),
    replying: !!view?.streaming_text,
    // Keep the working row mounted throughout the run instead of blinking across phases.
    workingRow: !!(snapshot.state.is_streaming || view?.preparing),
    error: view?.error ?? '',
  }
}
const initialFacts = threadFacts(remote.value)
const threadHasContent = State(initialFacts.content)
const threadReplying = State(initialFacts.replying)
const threadWorkingRow = State(initialFacts.workingRow)
export const conversationError = State(initialFacts.error)
export function hasConversation(): boolean { return threadHasContent.value }
export function isReplying(): boolean { return threadReplying.value }
export function showWorkingRow(): boolean { return threadWorkingRow.value }

/** Like `busy`: a boolean the title bar reads without re-rendering for every chunk. */
const newChat = State(newChatIn(remote.value))
export function isNewChat(): boolean { return newChat.value }

export const showJumpToLatest = State(false)
let conversationElement: HTMLElement | null = null

/** Shows or hides the chip with the snappy spring, so its transition plays. */
function setJumpToLatest(visible: boolean) {
  if (showJumpToLatest.value !== visible) withAnimation(snappy, () => { showJumpToLatest.value = visible })
}

export function jumpToLatest() {
  if (!conversationElement) return
  conversationElement.scrollTop = conversationElement.scrollHeight
  conversationElement.focus({ preventScroll: true })
  setJumpToLatest(false)
}

/** Follow output (including shadow-DOM markdown growth), never drag a reader down. */
function pinToBottom(element: HTMLElement) {
  conversationElement = element
  setJumpToLatest(false)
  let pinned = true
  const follow = () => { if (pinned) element.scrollTop = element.scrollHeight }
  // Streaming mutates the DOM in many tasks per frame, and reading scrollHeight
  // after each one forces a layout. Mutations settle once per frame instead.
  let followFrame = 0
  const scheduleFollow = () => {
    if (followFrame || !pinned) return
    followFrame = requestAnimationFrame(() => { followFrame = 0; follow() })
  }
  const onScroll = () => {
    pinned = element.scrollHeight - element.scrollTop - element.clientHeight < 80
    setJumpToLatest(!pinned)
  }
  const context = () => {
    const snapshot = remoteStore.getSnapshot()
    return `${snapshot.state.workspace_root}:${snapshot.state.current_session_id}:${snapshot.sessionResetRevision}`
  }
  let lastContext = context()
  let frame = 0
  const unsubscribe = remoteStore.subscribe(() => {
    const next = context()
    if (next === lastContext) return
    lastContext = next
    resetTranscriptWindow()
    pinned = true
    setJumpToLatest(false)
    cancelAnimationFrame(frame)
    frame = requestAnimationFrame(follow)
  })
  const observer = new MutationObserver(scheduleFollow)
  // Resize callbacks already run once per frame on a clean layout. Following
  // there, before paint, means the next scroll event sees a settled position
  // and a replaced transcript cannot unpin the reader.
  const resize = new ResizeObserver(follow)
  if (element.firstElementChild) resize.observe(element.firstElementChild)
  resize.observe(element)
  element.addEventListener('scroll', onScroll, { passive: true })
  observer.observe(element, { childList: true, subtree: true, characterData: true })
  follow()
  return () => {
    unsubscribe()
    cancelAnimationFrame(frame)
    cancelAnimationFrame(followFrame)
    observer.disconnect()
    resize.disconnect()
    element.removeEventListener('scroll', onScroll)
    if (conversationElement === element) conversationElement = null
  }
}

export const conversationRef = bindElement(pinToBottom)

async function copyText(text: string) {
  try { await navigator.clipboard.writeText(text); showToast('Copied') }
  catch { showToast('Copy failed') }
}

let handledConversation = 0
let handledSettings = 0
let handledHome = 0

/** One-shot effects the Rust UI projections hand back to the browser. */
function consumeEffects(onEditDraft: (text: string) => void) {
  const snapshot = remote.value
  const conversation = snapshot.conversationEffect
  if (conversation && conversation.revision !== handledConversation) {
    handledConversation = conversation.revision
    const effect = remoteStore.consumeConversationEffect(conversation.revision)
    if (effect?.copy) void copyText(effect.copy.text)
    if (effect?.edit_draft != null) onEditDraft(effect.edit_draft)
  }
  const settings = snapshot.settingsEffect
  if (settings && settings.revision !== handledSettings) {
    handledSettings = settings.revision
    const effect = remoteStore.consumeSettingsEffect(settings.revision)
    if (effect?.destination) navigateDestination(effect.destination)
  }
  const home = snapshot.homeEffect
  if (home && home.id !== handledHome) {
    handledHome = home.id
    const target = remoteStore.consumeHomeEffect(home.id)
    if (target) openPage('chat')
  }
}

const writtenVars = new Map<string, string>()
/** Set a root variable only when its value changes, so polling the viewport costs no style work. */
function setVar(root: HTMLElement, name: string, value: string) {
  if (writtenVars.get(name) === value) return
  writtenVars.set(name, value)
  root.style.setProperty(name, value)
}

export function startRemote(onEditDraft: (text: string) => void) {
  // Safari can scroll the document as well as pan the visual viewport.
  // Anchor the shell in document coordinates rather than fighting caret scroll.
  const viewport = window.visualViewport
  let restingHeight = window.innerHeight
  let keyboardOpen = false
  const sizeViewport = () => {
    const root = document.documentElement
    const editing = document.activeElement?.matches('.composer textarea') ?? false
    if (!editing && !keyboardOpen) restingHeight = window.innerHeight
    keyboardOpen = (editing || keyboardOpen) && Math.max(restingHeight, window.innerHeight) - (viewport?.height ?? window.innerHeight) > 80
    const keyboardState = keyboardOpen ? 'true' : 'false'
    if (root.dataset.keyboardOpen !== keyboardState) root.dataset.keyboardOpen = keyboardState
    setVar(root, '--app-height', `${viewport?.height ?? window.innerHeight}px`)
    setVar(root, '--app-width', `${viewport?.width ?? window.innerWidth}px`)
    setVar(root, '--app-top', `${viewport?.pageTop ?? window.scrollY}px`)
    setVar(root, '--app-left', `${viewport?.pageLeft ?? window.scrollX}px`)
    if (debugViewport) {
      const composer = document.querySelector('.composer')?.getBoundingClientRect()
      debugViewport.textContent = [
        `inner ${window.innerWidth}×${window.innerHeight}  outer ${window.outerHeight}`,
        `vv ${viewport?.width.toFixed(1)}×${viewport?.height.toFixed(1)} off ${viewport?.offsetTop.toFixed(1)} page ${viewport?.pageTop.toFixed(1)} scale ${viewport?.scale}`,
        `scrollY ${window.scrollY}  resting ${restingHeight}  kb ${keyboardOpen}  editing ${editing}`,
        `composer bottom ${composer?.bottom.toFixed(1)}  doc ${document.documentElement.clientHeight}`,
      ].join('\n')
    }
  }
  // Opt-in readout for diagnosing mobile keyboard geometry on a real device: add ?viewport-debug to the URL.
  const debugViewport = new URLSearchParams(location.search).has('viewport-debug') ? document.createElement('pre') : null
  if (debugViewport) {
    Object.assign(debugViewport.style, { position: 'fixed', top: 'env(safe-area-inset-top)', left: '4px', zIndex: '99', margin: '0', padding: '4px 6px', font: '10px/1.3 ui-monospace, monospace', background: 'rgba(0,0,0,.75)', color: '#7f7', pointerEvents: 'none', whiteSpace: 'pre' })
    document.body.appendChild(debugViewport)
  }
  viewport?.addEventListener('resize', sizeViewport)
  viewport?.addEventListener('scroll', sizeViewport)
  window.addEventListener('resize', sizeViewport)
  window.addEventListener('scroll', sizeViewport, { passive: true })
  // Safari can report the final keyboard geometry after its focus event.
  let settleFrame = 0
  const settleViewport = () => {
    cancelAnimationFrame(settleFrame)
    const until = performance.now() + 1000
    const tick = () => {
      sizeViewport()
      if (performance.now() < until) settleFrame = requestAnimationFrame(tick)
    }
    tick()
  }
  document.addEventListener('focusin', settleViewport)
  document.addEventListener('focusout', settleViewport)
  // iOS Safari can settle the keyboard and its floating address bar without firing a
  // resize, leaving the composer parked high above the keyboard. While the message field
  // has focus, re-read the (cheap) viewport geometry a few times a second; sizeViewport
  // only writes when it runs, and the variables it sets are compared by the browser.
  let editingPoll = 0
  document.addEventListener('focusin', event => {
    if (!(event.target as Element | null)?.matches?.('.composer textarea') || editingPoll) return
    editingPoll = window.setInterval(sizeViewport, 250)
  })
  document.addEventListener('focusout', event => {
    if (!(event.target as Element | null)?.matches?.('.composer textarea')) return
    clearInterval(editingPoll)
    editingPoll = 0
  })
  sizeViewport()
  let lastWorkspace = remote.value.state.workspace_root
  let wasStreaming = remote.value.state.is_streaming
  let refreshFrame = 0
  let priorSnapshot = remoteStore.getSnapshot()
  let catalogInput: { groups: unknown; sessions: unknown; workspaces: unknown } = { groups: null, sessions: null, workspaces: null }
  remoteStore.subscribe(() => {
    // Compare raw store references, not Mün's reactive proxies.
    const previous = priorSnapshot
    const previousEditor = previous.settings?.editor
    const snapshot = remoteStore.getSnapshot()
    priorSnapshot = snapshot
    const editor = snapshot.settings?.editor
    if (editor && (!previousEditor || previousEditor.kind !== editor.kind)) {
      settingsEditorValue.value = editor.value
    } else if (!editor && previousEditor) {
      settingsEditorValue.value = ''
    }
    // The store replaces these containers instead of mutating them. A shallow
    // freeze stops Mün's ownership walk at their root, so a streaming update no
    // longer costs a traversal of every transcript entry and projected row.
    if (snapshot.entries && !Object.isFrozen(snapshot.entries)) Object.freeze(snapshot.entries)
    if (snapshot.conversation && !Object.isFrozen(snapshot.conversation)) Object.freeze(snapshot.conversation)
    remote.value = snapshot
    connection.value = snapshot.connection
    runtimeState.value = snapshot.state
    workspaceFiles.value = snapshot.workspaceFiles
    workspaceChanges.value = snapshot.workspaceChanges
    toolbarView.value = snapshot.ui?.toolbar
    if (catalogInput.groups !== snapshot.state.workspace_session_groups
      || catalogInput.sessions !== snapshot.currentWorkspaceSessions
      || catalogInput.workspaces !== snapshot.state.known_workspaces) {
      catalogInput = {
        groups: snapshot.state.workspace_session_groups,
        sessions: snapshot.currentWorkspaceSessions,
        workspaces: snapshot.state.known_workspaces,
      }
      sessionCatalog.value = sessionCatalogFrom(snapshot)
    }
    if (pendingSession && snapshot.connection === 'connected' && snapshot.state.workspace_root === pendingSession.workspace) {
      const pending = pendingSession
      pendingSession = null
      remoteStore.loadSession(pending.id)
    }
    currentSessions.value = snapshot.currentWorkspaceSessions
    activeAgents.value = snapshot.agents?.active_count ?? 0
    streaming.value = snapshot.state.is_streaming
    const nextBusy = busyIn(snapshot)
    const sessionChanged = previous.state.current_session_id !== snapshot.state.current_session_id
    busy.value = nextBusy
    syncRunClock(nextBusy, sessionChanged)
    newChat.value = newChatIn(snapshot)
    composerView.value = snapshot.composer
    const facts = threadFacts(snapshot)
    threadHasContent.value = facts.content
    threadReplying.value = facts.replying
    threadWorkingRow.value = facts.workingRow
    conversationError.value = facts.error
    streamingText.value = snapshot.conversation?.streaming_text ?? ''
    reasoningOnly.value = !!snapshot.conversation?.thinking
    if (snapshot.conversation !== previous.conversation) {
      conversationView.value = snapshot.conversation
      transcriptItems.value = spacedItems(snapshot.conversation)
    }
    if (snapshot.state !== previous.state || snapshot.connection !== previous.connection || snapshot.agents !== previous.agents) {
      statusSnapshot.value = snapshot
    }
    if (inspectorOpen.value && snapshot.connection === 'connected' && (
      previous.connection !== 'connected' || lastWorkspace !== snapshot.state.workspace_root ||
      (wasStreaming && !snapshot.state.is_streaming)
    )) {
      // Welcome clears request cursors in the store's frame-batched queue.
      // Issue reads after that batch, not synchronously from onOpen.
      cancelAnimationFrame(refreshFrame)
      refreshFrame = requestAnimationFrame(() => { if (inspectorOpen.value) refreshInspector() })
    }
    lastWorkspace = snapshot.state.workspace_root
    wasStreaming = snapshot.state.is_streaming
    consumeEffects(onEditDraft)
  })
  const media = window.matchMedia('(min-width: 900px)')
  media.addEventListener('change', () => {
    const open = media.matches && (preferredSidebar ?? true)
    if (!open) releaseDrawer('sidebar')
    isWide.value = media.matches
    // Crossing into a wide layout restores the user's choice instead of forcing the sidebar open.
    withAnimation(snappy, () => { sidebarOpen.value = open })
  })
  const touchMedia = window.matchMedia('(hover: none), (pointer: coarse)')
  touchMedia.addEventListener('change', () => { isTouch.value = touchMedia.matches })
  const desktopMedia = window.matchMedia('(min-width: 1280px)')
  desktopMedia.addEventListener('change', () => {
    const open = desktopMedia.matches && (preferredInspector ?? true)
    if (!open) releaseDrawer('workspace-panel')
    isDesktop.value = desktopMedia.matches
    withAnimation(snappy, () => { inspectorOpen.value = open })
    if (inspectorOpen.value) refreshInspector()
  })
  window.addEventListener('keydown', event => {
    if (event.key === 'Escape') {
      if (sheet.value !== 'none') openSheet('none')
      else if (event.target instanceof HTMLInputElement && event.target.matches('.session-search') && sessionQuery.value) {
        if (event.isComposing) return
        event.preventDefault()
        clearSessionSearch()
      } else closeDrawer()
    }
    if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'b') {
      event.preventDefault()
      if (sheet.value !== 'none') return
      if (event.shiftKey) toggleInspector()
      else toggleSidebar()
    }
  })
  remoteStore.init()
}
