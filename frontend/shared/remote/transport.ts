import type { DiffAction, HomeAction, ToolbarAction } from './protocol'
import {
  decodeServerMessage,
  encodeCommand,
  encodeHello,
  encodePing,
  type FrontendCommand,
  type AgentAction,
  type ConversationAction,
  type ComposerAction,
  type SettingsAction,
  type ShellAction,
  type RemoteProtocolInfo,
  type RemoteResumeState,
  type RemoteServerMessage,
} from './protocol'

export interface RemoteTransportEvents {
  onOpen: () => void
  onMessage: (message: RemoteServerMessage) => void
  onStatus: (status: 'connecting' | 'reconnecting' | 'offline' | 'auth-required' | 'failed') => void
  onError: (message: string) => void
}

const RESUME_KEY = 'yeet.remote.resume.v1'

/** Minimal socket contract supported by browsers and React Native. */
export interface RemoteSocket {
  readonly readyState: number
  send(data: string): void
  close(code?: number, reason?: string): void
  addEventListener(type: 'open' | 'error' | 'close', listener: () => void): void
  addEventListener(type: 'message', listener: (event: { data: unknown }) => void): void
}

/** Platform services; the semantic client never reads browser globals. */
export interface RemoteTransportAdapter {
  request<T>(path: string): Promise<T>
  websocketUrl(serverPath?: string): string
  createSocket(url: string, protocol: string): RemoteSocket
  storage: { getItem(key: string): string | null; setItem(key: string, value: string): void }
  isOnline(): boolean
  now(): number
  requestId(): string
  setTimeout(callback: () => void, milliseconds: number): number
  clearTimeout(handle: number): void
  setInterval(callback: () => void, milliseconds: number): number
  clearInterval(handle: number): void
}

const readResumeState = (adapter: RemoteTransportAdapter): RemoteResumeState => {
  try {
    const value = adapter.storage.getItem(RESUME_KEY)
    if (!value) return {}
    const stored = JSON.parse(value) as RemoteResumeState
    // Persist identity, never a semantic cursor whose in-memory state was lost.
    return {
      clientId: stored.clientId ?? null,
      workspace: stored.workspace ?? null,
      sessionId: stored.sessionId ?? null,
    }
  } catch { return {} }
}

const writeResumeState = (adapter: RemoteTransportAdapter, value: RemoteResumeState): void => {
  try {
    adapter.storage.setItem(RESUME_KEY, JSON.stringify({
      clientId: value.clientId ?? null,
      workspace: value.workspace ?? null,
      sessionId: value.sessionId ?? null,
    }))
  } catch { /* storage unavailable */ }
}

export class RemoteTransport {
  private socket: RemoteSocket | null = null
  private closedByClient = false
  private reconnectAttempt = 0
  private reconnectTimer: number | undefined
  private heartbeatTimer: number | undefined
  private lastMessageAt = 0
  private welcomed = false
  private pendingInterrupt = false
  private generation = 0
  private resume: RemoteResumeState
  private lastReceivedSequence: number | null
  private protocolInfo: RemoteProtocolInfo | null = null

  constructor(
    private readonly events: RemoteTransportEvents,
    private readonly adapter: RemoteTransportAdapter,
  ) {
    this.resume = readResumeState(adapter)
    this.lastReceivedSequence = this.resume.lastSequence ?? null
  }

  async connect(): Promise<void> {
    const generation = ++this.generation
    this.clearReconnect()
    this.detachSocket()
    this.closedByClient = false
    this.events.onStatus(this.reconnectAttempt > 0 ? 'reconnecting' : 'connecting')
    try {
      const auth = await this.adapter.request<{ required: boolean; authenticated: boolean }>('/api/auth/status')
      if (generation !== this.generation || this.closedByClient) return
      if (auth.required && !auth.authenticated) {
        this.events.onStatus('auth-required')
        return
      }
      const protocol = await this.adapter.request<RemoteProtocolInfo>('/api/protocol')
      if (generation !== this.generation || this.closedByClient) return
      this.protocolInfo = protocol
      if (protocol.maxVersion < 1 || protocol.minVersion > 1) {
        this.events.onStatus('failed')
        this.events.onError(`Remote protocol ${protocol.minVersion}..${protocol.maxVersion} is not supported by this WebUI.`)
        return
      }
      this.openSocket(protocol, generation)
    } catch (error) {
      if (generation !== this.generation || this.closedByClient) return
      this.events.onError(error instanceof Error ? error.message : String(error))
      this.scheduleReconnect()
    }
  }

  reconnectAfterAuth(): void {
    this.reconnectAttempt = 0
    void this.connect()
  }

  switchWorkspace(workspace: string): void {
    const next = workspace.trim()
    if (!next) return
    this.resume.workspace = next
    this.resume.sessionId = null
    this.resume.lastSequence = null
    this.resume.lastRevision = null
    this.lastReceivedSequence = null
    writeResumeState(this.adapter, this.resume)
    this.reconnectAttempt = 0
    this.pendingInterrupt = false
    void this.connect()
  }

  send(command: FrontendCommand): boolean {
    if (!this.socket || this.socket.readyState !== 1 || !this.welcomed) {
      if (command.type === 'interrupt') {
        this.pendingInterrupt = true
        return true
      }
      return false
    }
    const requestId = this.adapter.requestId()
    this.socket.send(encodeCommand(command, requestId))
    if (command.type === 'load_session') {
      this.resume.sessionId = command.session_id
      writeResumeState(this.adapter, this.resume)
    }
    return true
  }

  sendToolbarUi(action: ToolbarAction): boolean {
    if (!this.socket || this.socket.readyState !== 1 || !this.welcomed) return false
    this.socket.send(JSON.stringify({type:'ui_toolbar_action',version:1,request_id:this.adapter.requestId(),action}))
    return true
  }
  sendDiffUi(action: DiffAction): boolean {
    if (!this.socket || this.socket.readyState !== 1 || !this.welcomed) return false
    this.socket.send(JSON.stringify({ type: 'ui_diff_action', version: 1,
      request_id: this.adapter.requestId(), action }))
    return true
  }
  /** Returns the request id so callers can discard superseded replies. */
  requestWorkspaceFiles(path: string, selected: string | null): string | null {
    if (!this.socket || this.socket.readyState !== 1 || !this.welcomed) return null
    const requestId = this.adapter.requestId()
    this.socket.send(JSON.stringify({ type: 'workspace_files_request', version: 1, request_id: requestId, path, selected }))
    return requestId
  }
  requestWorkspaceChanges(file: string | null, full: boolean): string | null {
    if (!this.socket || this.socket.readyState !== 1 || !this.welcomed) return null
    const requestId = this.adapter.requestId()
    this.socket.send(JSON.stringify({ type: 'workspace_changes_request', version: 1, request_id: requestId, file, full }))
    return requestId
  }
  sendHomeUi(action: HomeAction): boolean {
    if (!this.socket || this.socket.readyState !== 1 || !this.welcomed) return false
    this.socket.send(JSON.stringify({ type: 'ui_home_action', version: 1,
      request_id: this.adapter.requestId(), action }))
    return true
  }
  sendSettingsUi(action: SettingsAction): boolean {
    if (!this.socket || this.socket.readyState !== 1 || !this.welcomed) return false
    this.socket.send(JSON.stringify({ type: 'ui_settings_action', version: 1,
      request_id: this.adapter.requestId(), action }))
    return true
  }

  sendComposerUi(action: ComposerAction): boolean {
    if (!this.socket || this.socket.readyState !== 1 || !this.welcomed) return false
    this.socket.send(JSON.stringify({ type: 'ui_composer_action', version: 1,
      request_id: this.adapter.requestId(), action }))
    return true
  }

  sendConversationUi(action: ConversationAction): boolean {
    if (!this.socket || this.socket.readyState !== 1 || !this.welcomed) return false
    this.socket.send(JSON.stringify({ type: 'ui_conversation_action', version: 1,
      request_id: this.adapter.requestId(), action }))
    return true
  }

  sendAgentUi(action: AgentAction): boolean {
    if (!this.socket || this.socket.readyState !== 1 || !this.welcomed) return false
    this.socket.send(JSON.stringify({ type: 'ui_agent_action', version: 1,
      request_id: this.adapter.requestId(), action }))
    return true
  }

  sendUi(action: ShellAction): boolean {
    if (!this.socket || this.socket.readyState !== 1 || !this.welcomed) return false
    this.socket.send(JSON.stringify({ type: 'ui_action', version: 1,
      request_id: this.adapter.requestId(), action }))
    return true
  }

  close(): void {
    ++this.generation
    this.closedByClient = true
    this.clearReconnect()
    this.detachSocket()
  }

  private clearReconnect(): void {
    if (this.reconnectTimer !== undefined) this.adapter.clearTimeout(this.reconnectTimer)
    this.reconnectTimer = undefined
  }

  private detachSocket(): void {
    this.stopHeartbeat()
    this.welcomed = false
    const socket = this.socket
    this.socket = null
    socket?.close(1000, 'connection replaced')
  }

  markApplied(message: RemoteServerMessage): void {
    if (!this.isSequenced(message)) return
    this.resume.lastSequence = message.sequence
    this.resume.lastRevision = message.revision
    if (message.type === 'snapshot') this.resume.sessionId = message.state.current_session_id ?? null
    if (message.type === 'state_update' && 'current_session_id' in message.patch) {
      this.resume.sessionId = message.patch.current_session_id ?? null
    }
    // Identity/session affinity survives a reload. The semantic cursor stays
    // memory-only and is reused only for a live socket reconnect.
    writeResumeState(this.adapter, this.resume)
  }

  private openSocket(protocolInfo: RemoteProtocolInfo, generation: number): void {
    this.welcomed = false
    this.lastReceivedSequence = this.resume.lastSequence ?? null
    const socket = this.adapter.createSocket(this.adapter.websocketUrl(protocolInfo.websocket), 'yeet.remote.v1')
    this.socket = socket
    const current = () => generation === this.generation && this.socket === socket && !this.closedByClient

    socket.addEventListener('open', () => {
      if (!current()) return
      this.lastMessageAt = this.adapter.now()
      socket.send(encodeHello(this.resume))
    })

    socket.addEventListener('message', (event) => {
      if (!current()) return
      this.lastMessageAt = this.adapter.now()
      if (typeof event.data !== 'string') return
      const message = decodeServerMessage(event.data)
      if (!message) return

      if (message.type === 'error') {
        this.events.onError(`${message.code}: ${message.message}`)
        if (message.fatal) {
          // A key limited to other folders starts over in one it may open.
          if (message.code === 'workspace_mismatch' || (message.code === 'workspace_forbidden' && this.resume.workspace)) {
            this.resume = {}
            this.lastReceivedSequence = null
            writeResumeState(this.adapter, this.resume)
            void this.connect()
            return
          }
          this.events.onStatus('failed')
          this.close()
          return
        }
      }

      if (message.type === 'welcome') {
        this.welcomed = true
        this.reconnectAttempt = 0
        if (!message.resumed) {
          this.resume.lastSequence = null
          this.resume.lastRevision = null
          this.lastReceivedSequence = null
        } else {
          this.lastReceivedSequence = this.resume.lastSequence ?? null
        }
        this.resume.clientId = message.client_id
        this.resume.workspace = message.workspace
        this.resume.sessionId = message.session_id ?? null
        writeResumeState(this.adapter, this.resume)
        this.events.onMessage(message)
        this.events.onOpen()
        if (this.pendingInterrupt) {
          this.pendingInterrupt = false
          this.send({ type: 'interrupt' })
        }
        this.startHeartbeat()
        return
      }

      if (this.isSequenced(message) && !this.acceptSequence(message)) return
      this.events.onMessage(message)
    })

    socket.addEventListener('error', () => {
      if (!current()) return
      this.events.onError('Remote connection failed.')
    })

    socket.addEventListener('close', () => {
      if (!current()) return
      this.stopHeartbeat()
      this.socket = null
      this.welcomed = false
      this.scheduleReconnect()
    })
  }

  private isSequenced(message: RemoteServerMessage): message is Extract<RemoteServerMessage, { sequence: number }> {
    return 'sequence' in message && typeof message.sequence === 'number' && message.type !== 'welcome'
  }

  private acceptSequence(message: Extract<RemoteServerMessage, { sequence: number }>): boolean {
    const previous = this.lastReceivedSequence
    if (previous != null && message.sequence <= previous && message.type !== 'snapshot') return false
    if (previous != null && message.sequence > previous + 1 && message.type !== 'snapshot') {
      this.socket?.close(4001, 'sequence gap')
      return false
    }
    this.lastReceivedSequence = message.sequence
    return true
  }

  private scheduleReconnect(): void {
    if (this.closedByClient) return
    this.reconnectAttempt += 1
    this.events.onStatus(this.adapter.isOnline() ? 'reconnecting' : 'offline')
    const delay = Math.min(12_000, 500 * 2 ** Math.min(this.reconnectAttempt - 1, 5))
    this.clearReconnect()
    const generation = this.generation
    this.reconnectTimer = this.adapter.setTimeout(() => {
      if (generation === this.generation && !this.closedByClient) void this.connect()
    }, delay)
  }

  private startHeartbeat(): void {
    this.stopHeartbeat()
    this.heartbeatTimer = this.adapter.setInterval(() => {
      const socket = this.socket
      if (!socket || socket.readyState !== 1 || !this.welcomed) return
      if (this.adapter.now() - this.lastMessageAt > 25_000) {
        socket.close(4000, 'heartbeat timeout')
        return
      }
      socket.send(encodePing(`${this.adapter.now()}`))
    }, 10_000)
  }

  private stopHeartbeat(): void {
    if (this.heartbeatTimer) this.adapter.clearInterval(this.heartbeatTimer)
    this.heartbeatTimer = undefined
  }
}

/** Semantic transport contract for Remote clients and test adapters. */
export type RemoteClientTransport = Pick<RemoteTransport,
  'connect' | 'send' | 'close' | 'markApplied' | 'switchWorkspace' | 'reconnectAfterAuth'
> & Partial<Pick<RemoteTransport, 'sendUi' | 'sendAgentUi' | 'sendConversationUi' | 'sendComposerUi' | 'sendSettingsUi' | 'sendToolbarUi' | 'sendHomeUi' | 'sendDiffUi' | 'requestWorkspaceFiles' | 'requestWorkspaceChanges'>>
// Legacy test/host transports can opt into the additive UI channel.
