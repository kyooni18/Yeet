import { State } from '@munar/core'
import { remoteStore } from '@/store/remoteStore'

export interface AccessKey {
  id: string
  name: string
  hint: string
  permissions: string[]
  workspaces: string[]
  createdAt: number
  expiresAt: number | null
  expired: boolean
}

export const permissionChoices = [
  { id: 'prompt', title: 'Send prompts', detail: 'Start and stop runs, answer questions, rename sessions' },
  { id: 'approve', title: 'Approve actions', detail: 'Allow shell commands and other gated actions' },
  { id: 'manage', title: 'Change settings', detail: 'Models, sandbox, providers, tasks, delete sessions' },
  { id: 'admin', title: 'Manage access keys', detail: 'Create and revoke keys, in every workspace' },
]

export const expiryChoices = [
  { value: '', label: 'Never' },
  { value: '1', label: '1 day' },
  { value: '7', label: '7 days' },
  { value: '30', label: '30 days' },
  { value: '90', label: '90 days' },
]

/** True only for a signed-in admin; the server enforces the same rule. */
export const canManageKeys = State(false)
export const accessKeys = State<AccessKey[]>([])
export const currentKey = State<string | null>(null)
export const keyError = State('')
export const keyBusy = State(false)
export const createdKey = State<{ name: string; secret: string; ownerSecret: string | null } | null>(null)
export const confirmRevoke = State('')

export const creating = State(false)
export const draftName = State('')
export const draftPermissions = State<string[]>(['prompt'])
export const draftEverywhere = State(false)
export const draftFolders = State<string[]>([])
export const draftPath = State('')
export const draftExpiry = State('')

async function call<T>(path: string, init?: RequestInit): Promise<T> {
  const response = await fetch(path, {
    credentials: 'same-origin',
    cache: 'no-store',
    ...init,
    headers: { 'content-type': 'application/json' },
  })
  const body = await response.json().catch(() => ({})) as { error?: string }
  if (!response.ok) throw new Error(body.error || `${response.status} ${response.statusText}`)
  return body as T
}

async function attempt(work: () => Promise<void>) {
  if (keyBusy.value) return
  keyBusy.value = true
  keyError.value = ''
  try { await work() }
  catch (failure) { keyError.value = failure instanceof Error ? failure.message : String(failure) }
  finally { keyBusy.value = false }
}

async function refresh() {
  const result = await call<{ keys: AccessKey[]; current: string | null }>('/api/keys')
  accessKeys.value = result.keys
  currentKey.value = result.current
}

export async function loadAccess() {
  try {
    canManageKeys.value = (await call<{ manageKeys?: boolean }>('/api/auth/status')).manageKeys === true
  } catch { canManageKeys.value = false }
}

export function openAccessKeys(workspace: string) {
  createdKey.value = null
  confirmRevoke.value = ''
  creating.value = false
  draftName.value = ''
  draftPermissions.value = ['prompt']
  draftEverywhere.value = false
  draftFolders.value = workspace ? [workspace] : []
  draftPath.value = ''
  draftExpiry.value = ''
  void attempt(refresh)
}

export function togglePermission(id: string) {
  const on = !draftPermissions.value.includes(id)
  draftPermissions.value = on ? [...draftPermissions.value, id] : draftPermissions.value.filter(item => item !== id)
  // A key that manages keys cannot be limited to folders.
  if (on && id === 'admin') draftEverywhere.value = true
}

export function chooseScope(everywhere: boolean) {
  draftEverywhere.value = everywhere
  if (!everywhere) draftPermissions.value = draftPermissions.value.filter(item => item !== 'admin')
}

export function toggleFolder(path: string) {
  draftFolders.value = draftFolders.value.includes(path)
    ? draftFolders.value.filter(item => item !== path)
    : [...draftFolders.value, path]
}

export function createKey() {
  return attempt(async () => {
    const typed = draftPath.value.trim()
    const workspaces = draftEverywhere.value ? [] : [...draftFolders.value, ...(typed ? [typed] : [])]
    if (!draftEverywhere.value && !workspaces.length) throw new Error('Choose at least one folder, or every workspace.')
    const result = await call<{ key: AccessKey; secret: string; ownerSecret: string | null }>('/api/keys', {
      method: 'POST',
      body: JSON.stringify({
        name: draftName.value,
        permissions: draftPermissions.value,
        workspaces,
        expiresInDays: draftExpiry.value ? Number(draftExpiry.value) : undefined,
      }),
    })
    creating.value = false
    createdKey.value = { name: result.key.name, secret: result.secret, ownerSecret: result.ownerSecret }
    await refresh()
  })
}

export function revokeKey(id: string) {
  return attempt(async () => {
    await call(`/api/keys/${encodeURIComponent(id)}`, { method: 'DELETE' })
    confirmRevoke.value = ''
    // Revoking the key this browser signed in with ends this session.
    if (id === currentKey.value) location.reload()
    else await refresh()
  })
}

export async function signOut() {
  await call('/api/auth/logout', { method: 'POST' }).catch(() => {})
  location.reload()
}

export function keySummary(key: AccessKey): string {
  const allowed = permissionChoices.filter(item => key.permissions.includes(item.id)).map(item => item.title.toLowerCase())
  const scope = key.workspaces.length ? key.workspaces.map(path => path.split('/').filter(Boolean).pop() || path).join(', ') : 'every workspace'
  const days = key.expiresAt ? Math.ceil((key.expiresAt - Date.now() / 1000) / 86400) : 0
  const expiry = !key.expiresAt ? '' : key.expired ? ' · expired' : ` · ${days}d left`
  return `${allowed.length ? allowed.join(', ') : 'read only'} · ${scope}${expiry}`
}

let connected = false
remoteStore.subscribe(() => {
  const now = remoteStore.getSnapshot().connection === 'connected'
  if (now && !connected) void loadAccess()
  connected = now
})
