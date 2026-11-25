import { tauri } from './bridge'

export interface UploadedAttachment {
  id: string
  name?: string | null
  media_type: string
  size: number
}

/** Same contract as the web build's HTTP upload; the bytes go to the in-process gateway. */
export async function uploadAttachment(file: Blob, name: string, mediaType: string): Promise<UploadedAttachment> {
  const bytes = new Uint8Array(await file.arrayBuffer())
  return tauri().core.invoke<UploadedAttachment>('gateway_store_attachment', bytes, {
    headers: { 'content-type': mediaType || 'application/octet-stream', 'x-yeet-name': encodeURIComponent(name) },
  })
}

export async function deleteAttachment(id: string): Promise<void> {
  await tauri().core.invoke('gateway_remove_attachment', { id })
}

export async function remoteFeatureSet(): Promise<Set<string>> {
  const info = await tauri().core.invoke<{ features?: string[] }>('gateway_info').catch(() => ({}) as { features?: string[] })
  return new Set(Array.isArray(info.features) ? info.features : [])
}
