import { bindElement } from './dom'

/** A dialog still on screen only for its exit animation (Mün moves it to a transition layer). */
const leaving = (node: Element) => !!node.closest('[data-mun-transition-layer]')
const openDialog = () => [...document.querySelectorAll('[data-sheet-dialog]')].some(node => !leaving(node))

let releaseActive: (() => void) | null = null

/**
 * Gives the background back as soon as the sheet is dismissed. The dialog fades out after
 * that, but it no longer owns focus or input, so a click during the fade lands.
 */
export function releaseModal() {
  releaseActive?.()
}

/** Focus behavior only; sheet routing stays in the shell. */
export const modalRef = bindElement(element => {
  const restore = document.activeElement instanceof HTMLElement ? document.activeElement : null
  const background = [...document.querySelectorAll<HTMLElement>('#main, #sidebar, #workspace-panel')]
  let previous: boolean[] = []
  let released = false
  const items = () => [...element.querySelectorAll<HTMLElement>('button:not(:disabled), input:not(:disabled), select:not(:disabled), textarea:not(:disabled), [tabindex="0"]')]
    .filter(node => node.getClientRects().length && !node.closest('[inert]'))
  const frame = requestAnimationFrame(() => {
    // Navigation unmounts in the same commit. Wait for its inert cleanup before
    // taking ownership, otherwise closing a sheet leaves mobile main inert.
    previous = background.map(node => node.inert)
    background.forEach(node => { node.inert = true })
    // Someone already chose a control inside the sheet: keep their focus.
    if (!element.contains(document.activeElement)) items()[0]?.focus({ preventScroll: true })
  })
  const trap = (event: KeyboardEvent) => {
    if (event.key !== 'Tab') return
    const list = items(), first = list[0], last = list.at(-1)
    if (!first) { event.preventDefault(); element.focus(); return }
    if (event.shiftKey && (document.activeElement === first || !element.contains(document.activeElement))) {
      event.preventDefault(); last?.focus()
    } else if (!event.shiftKey && (document.activeElement === last || !element.contains(document.activeElement))) {
      event.preventDefault(); first.focus()
    }
  }
  document.addEventListener('keydown', trap)
  const release = () => {
    if (released) return
    released = true
    if (releaseActive === release) releaseActive = null
    cancelAnimationFrame(frame)
    document.removeEventListener('keydown', trap)
    background.forEach((node, index) => { node.inert = previous[index] ?? false })
    requestAnimationFrame(() => {
      if (openDialog()) return
      // Focus already moved somewhere live (a click during the exit): leave it there.
      const active = document.activeElement
      if (active && active !== document.body && !element.contains(active) && !leaving(active)) return
      const fallback = document.querySelector<HTMLElement>('[aria-controls="sidebar"]')
      const target = restore?.isConnected && !restore.closest('[inert]') && !leaving(restore) ? restore : fallback
      target?.focus({ preventScroll: true })
    })
  }
  releaseActive = release
  return release
})
