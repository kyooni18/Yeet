/**
 * Pane geometry, in one place: the sidebar and workspace panel read their widths here,
 * slide by a distance derived from them, and the main area keeps the same space free
 * while a pane is docked (remote.css reads the published `--sidebar-w` / `--inspector-w`).
 */
export const SIDEBAR_WIDTH = 264
export const INSPECTOR_WIDTH = 320
/** Inset of a pane from the window edge; remote.css uses the same 8px (or the safe area). */
export const PANE_INSET = 8

/** A pane slides by its width plus both insets, so its shadow also leaves the window. */
export function slideDistance(width: number): number {
  return width + PANE_INSET * 2
}

export function publishPaneTokens(root: HTMLElement = document.documentElement) {
  root.style.setProperty('--sidebar-w', `${SIDEBAR_WIDTH}px`)
  root.style.setProperty('--inspector-w', `${INSPECTOR_WIDTH}px`)
}
