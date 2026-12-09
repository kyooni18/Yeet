import { bindElement, tabStops } from './dom'
import { drawerTrigger, type DrawerId } from './drawer'

/** A dialog still on screen only for its exit animation (Mün moves it to a transition layer). */
const leaving = (node: Element) => !!node.closest('[data-mun-transition-layer]')
const openDialog = () => [...document.querySelectorAll('[data-sheet-dialog]')].some(node => !leaving(node))

let releaseActive: (() => void) | null = null
let fromDrawer: DrawerId | null = null

/** The drawer's invoker will disappear when a sheet replaces the drawer. */
export function setSheetOrigin(drawer: DrawerId | null) {
  fromDrawer = drawer
}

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
  const origin = fromDrawer
  fromDrawer = null
  // The slots persist even if panes open or close at a breakpoint while the sheet is up.
  const background = [...document.querySelectorAll<HTMLElement>('#main, .app-shell .pane-slot')]
  let previous: boolean[] = []
  let released = false
  const frame = requestAnimationFrame(() => {
    // Navigation unmounts in the same commit. Wait for its inert cleanup before
    // taking ownership, otherwise closing a sheet leaves mobile main inert.
    previous = background.map(node => node.inert)
    background.forEach(node => { node.inert = true })
    // Someone already chose a control inside the sheet: keep their focus.
    if (!element.contains(document.activeElement)) (tabStops(element)[0] ?? element).focus({ preventScroll: true })
  })
  const trap = (event: KeyboardEvent) => {
    if (event.key !== 'Tab') return
    const list = tabStops(element), first = list[0], last = list.at(-1)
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
    element.inert = true
    cancelAnimationFrame(frame)
    document.removeEventListener('keydown', trap)
    previous.forEach((value, index) => { background[index].inert = value })
    requestAnimationFrame(() => {
      if (openDialog()) return
      // Focus already moved somewhere live (a click during the exit): leave it there.
      const active = document.activeElement
      if (active && active !== document.body && !element.contains(active) && !leaving(active)) return
      const fallback = (origin && drawerTrigger(origin)) || document.querySelector<HTMLElement>('#main')
      const target = restore?.isConnected && restore !== document.body && !restore.closest('[inert]') && !leaving(restore) && restore.getClientRects().length > 0
        ? restore : fallback
      target?.focus({ preventScroll: true })
    })
  }
  releaseActive = release
  return release
})
