import {
  RemoteTransport as PortableRemoteTransport,
  type RemoteSocket,
  type RemoteTransportAdapter,
  type RemoteTransportEvents,
} from '../../../frontend/shared/remote/transport'
import { tauri, type GatewayEvent } from './bridge'

export type { RemoteTransportEvents, RemoteTransportAdapter } from '../../../frontend/shared/remote/transport'

const RESUME_KEY = 'yeet.remote.resume.v1'
const CONNECTING = 0
const OPEN = 1
const CLOSED = 3

type Listener = (event: { data: unknown }) => void

/**
 * A WebSocket-shaped connection to the gateway embedded in the app. Messages are the Remote
 * protocol's JSON text, delivered over Tauri IPC instead of a network socket, so nothing is
 * listening on a port and there is nothing to authenticate against.
 */
class GatewaySocket implements RemoteSocket {
  readyState = CONNECTING
  private id: number | null = null
  private pending: Promise<unknown>
  private listeners: Record<string, Listener[]> = { open: [], error: [], close: [], message: [] }

  constructor() {
    const { core } = tauri()
    const channel = new core.Channel<GatewayEvent>()
    channel.onmessage = event => {
      if (event.event === 'message') this.emit('message', { data: event.data })
      else this.finish()
    }
    this.pending = core.invoke<number>('gateway_open', { onEvent: channel }).then(
      id => {
        this.id = id
        if (this.readyState === CLOSED) { void core.invoke('gateway_close', { id }); return }
        this.readyState = OPEN
        this.emit('open', { data: null })
      },
      () => { this.emit('error', { data: null }); this.finish() },
    )
  }

  addEventListener(type: string, listener: Listener): void { this.listeners[type]?.push(listener) }

  send(data: string): void {
    // One call per message, chained so the hello always reaches the gateway first.
    this.pending = this.pending.then(() => {
      if (this.id === null || this.readyState !== OPEN) return
      return tauri().core.invoke('gateway_send', { id: this.id, text: data }).catch(() => { this.emit('error', { data: null }) })
    })
  }

  close(): void {
    if (this.readyState === CLOSED) return
    const id = this.id
    this.finish()
    if (id !== null) void tauri().core.invoke('gateway_close', { id })
  }

  private finish(): void {
    if (this.readyState === CLOSED) return
    this.readyState = CLOSED
    this.emit('close', { data: null })
  }

  private emit(type: string, event: { data: unknown }): void {
    for (const listener of this.listeners[type] ?? []) listener(event)
  }
}

interface GatewayInfo { defaultWorkspace?: string | null; [key: string]: unknown }

// Read once, before the store builds its transport: the resume state it loads then already
// knows the workspace `native.json` names for a first launch.
const info = await tauri().core.invoke<GatewayInfo>('gateway_info')
const defaultWorkspace = info.defaultWorkspace ?? null

const adapter: RemoteTransportAdapter = {
  async request<T>(path: string): Promise<T> {
    if (path === '/api/auth/status') {
      return { required: false, authenticated: true, key: false, passkey: false } as T
    }
    return info as T
  },
  websocketUrl: () => 'yeet-native://gateway',
  createSocket: () => new GatewaySocket(),
  // Local storage, not per-tab: the app remembers its workspace and session across restarts,
  // and `native.json` can name the workspace a first launch opens.
  storage: {
    getItem(key) {
      const stored = localStorage.getItem(key)
      if (stored || key !== RESUME_KEY || !defaultWorkspace) return stored
      return JSON.stringify({ workspace: defaultWorkspace })
    },
    setItem: (key, value) => localStorage.setItem(key, value),
  },
  isOnline: () => true,
  now: () => performance.now(),
  requestId: () => typeof crypto.randomUUID === 'function' ? crypto.randomUUID() : `${Date.now()}-${Math.random()}`,
  setTimeout: (callback, milliseconds) => window.setTimeout(callback, milliseconds),
  clearTimeout: handle => window.clearTimeout(handle),
  setInterval: (callback, milliseconds) => window.setInterval(callback, milliseconds),
  clearInterval: handle => window.clearInterval(handle),
}

export class RemoteTransport extends PortableRemoteTransport {
  constructor(events: RemoteTransportEvents) { super(events, adapter) }
}
