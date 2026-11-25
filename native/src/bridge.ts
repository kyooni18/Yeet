/** The Tauri IPC surface (`withGlobalTauri`). Only the bundled UI has it; there is no network fallback. */
interface TauriChannel<T> { onmessage: (message: T) => void }
interface Tauri {
  core: {
    invoke<T>(command: string, args?: unknown, options?: { headers?: Record<string, string> }): Promise<T>
    Channel: new <T>() => TauriChannel<T>
  }
}

export type GatewayEvent = { event: 'message'; data: string } | { event: 'closed' }

export function tauri(): Tauri {
  const bridge = (globalThis as typeof globalThis & { __TAURI__?: Tauri }).__TAURI__
  if (!bridge) throw new Error('The Yeet native bridge is unavailable. Run this UI inside the Yeet app.')
  return bridge
}
