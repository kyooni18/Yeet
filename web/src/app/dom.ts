/** Mün web refs receive null on detach (their return value is not a cleanup). */
export function bindElement(setup: (element: HTMLElement) => () => void) {
  let current: HTMLElement | null = null
  let cleanup: (() => void) | undefined
  return (element: HTMLElement | null) => {
    if (element === current) return
    cleanup?.()
    current = element
    cleanup = element ? setup(element) : undefined
  }
}

/** Native controls and explicitly focusable regions, in document tab order. */
export function tabStops(element: HTMLElement) {
  return [...element.querySelectorAll<HTMLElement>('button, input, select, textarea, a[href], [tabindex]')]
    .filter(node => node.tabIndex >= 0 && !node.matches(':disabled') && !node.closest('[inert]') && node.getClientRects().length > 0 && getComputedStyle(node).visibility === 'visible')
}
