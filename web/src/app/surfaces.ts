import { State, type StateRef, type View } from '@munar/core'
import { color } from './theme'
import { isTouch } from './state'
import { interactive } from './motion'

/**
 * Interactive surfaces, applied with Mün's built-in modifiers. A view reads its
 * hover and press state from `isHovered(key)` / `isPressed(key)` and passes it to
 * `.background(fill(s))`, `.foregroundStyle(ink(s))`, `.fontWeight(weight(s))` and
 * `.animation(interactive, value: motionKey(s))`; the values come from one place, so every row and quiet control has the
 * same hover, pressed and selected states (CONTROL-02: pressed is distinct from hover,
 * selection is a fill plus weight, never hue alone).
 */
export interface Interaction {
  readonly hovering: boolean
  readonly pressed: boolean
  readonly selected?: boolean
  readonly enabled?: boolean
  /** Fill while selected; rows in different panes use different selection tokens. */
  readonly selectedFill?: string
  /** Ink at rest. Hover and selection raise it to `color.text`. */
  readonly ink?: string
  readonly radius?: number
}

/** Background of a row or quiet control: pressed, then selected, then hovered. */
export function fill(state: Interaction): string {
  const enabled = state.enabled !== false
  if (enabled && state.pressed) return color.pressed
  if (state.selected) return state.selectedFill ?? color.rowSelect
  if (enabled && state.hovering) return color.hover
  return 'transparent'
}

/** Ink: hover and selection raise it to `color.text`. */
export function ink(state: Interaction): string {
  const enabled = state.enabled !== false
  return state.selected || (enabled && state.hovering) ? color.text : state.ink ?? color.text2
}

/** Selection is carried by weight as well as fill. */
export function weight(state: Interaction): 'semibold' | null {
  return state.selected ? 'semibold' : null
}

/** Value for `.animation(interactive, value:)`: any interaction change animates. */
export function motionKey(state: Interaction): string {
  return `${state.hovering}|${state.pressed}|${state.selected}|${state.enabled}`
}

/**
 * The whole interactive look as one reusable modifier: `.modifier(surface(look(key)))`.
 * Ink, fill, selection weight, corner radius and the interactive spring, all through
 * Mün's built-in modifiers. The spring covers every modifier written before it on the
 * same view (a press scale, a reveal opacity); pass the state those depend on as
 * `also` so their changes animate too.
 */
export function surface(state: Interaction, radius = state.radius ?? 8, also: unknown = '') {
  return (content: View) => content
    .foregroundStyle(ink(state))
    .background(fill(state))
    .fontWeight(weight(state))
    .cornerRadius(radius)
    .animation(interactive, `${motionKey(state)}|${String(also)}`)
}

/**
 * Hover and press, tracked once for the whole document. A view marks its interactive
 * element with `interactProps(key)` and reads `isHovered(key)` / `isPressed(key)`; only the
 * views whose key changes state re-render.
 *
 * Why not per-element listeners: Mün caches a view's event closures, and when the server
 * re-renders a row in place (expanding a transcript step) the cached leave handler still
 * pointed at the previous instance's state, so the row stayed lit. A document tracker
 * has no closures to go stale. Every interactive ancestor under the pointer counts as
 * hovered, so a row stays lit while the pointer is on a button inside it.
 */
const hoverStates = new Map<string, StateRef<boolean>>()
const pressStates = new Map<string, StateRef<boolean>>()
let hoveredKeys: string[] = []
let pressedKey = ''

function stateFor(map: Map<string, StateRef<boolean>>, key: string): StateRef<boolean> {
  let state = map.get(key)
  if (!state) map.set(key, state = State(false))
  return state
}

export function isHovered(key: string): boolean {
  return stateFor(hoverStates, key).value
}

export function isPressed(key: string): boolean {
  return stateFor(pressStates, key).value
}

let nextKey = 0
/** A key for a view without a natural identity; keep it in `@State` so it survives re-renders. */
export function interactionKey(prefix = 'control'): string {
  nextKey += 1
  return `${prefix}:${nextKey}`
}

/** A view's interaction state for `fill`/`ink`/`weight`/`motionKey`. `pressKey` names a
 * different element for press when only part of the row is the button. */
export function look(key: string, extras: Omit<Interaction, 'hovering' | 'pressed'> = {}, pressKey = key): Interaction {
  return { ...extras, hovering: isHovered(key), pressed: isPressed(pressKey) }
}

export function interactProps(key: string) {
  return { 'data-interact': key }
}

function keysAt(target: EventTarget | null): string[] {
  const keys: string[] = []
  let element = target instanceof Element ? target.closest('[data-interact]') : null
  while (element) {
    const key = element.getAttribute('data-interact')
    if (key) keys.push(key)
    element = element.parentElement?.closest('[data-interact]') ?? null
  }
  return keys
}

function setHovered(keys: string[]) {
  if (keys.length === hoveredKeys.length && keys.every((key, index) => key === hoveredKeys[index])) return
  for (const key of hoveredKeys) if (!keys.includes(key)) stateFor(hoverStates, key).value = false
  for (const key of keys) if (!hoveredKeys.includes(key)) stateFor(hoverStates, key).value = true
  hoveredKeys = keys
}

function setPressed(key: string) {
  if (key === pressedKey) return
  if (pressedKey) stateFor(pressStates, pressedKey).value = false
  if (key) stateFor(pressStates, key).value = true
  pressedKey = key
}

if (typeof document !== 'undefined') {
  document.addEventListener('pointerover', event => { if (event.pointerType !== 'touch') setHovered(keysAt(event.target)) }, { passive: true })
  document.documentElement.addEventListener('pointerleave', () => { setHovered([]); setPressed('') }, { passive: true })
  document.addEventListener('pointerdown', event => setPressed(keysAt(event.target)[0] ?? ''), { passive: true })
  for (const type of ['pointerup', 'pointercancel', 'dragstart'] as const) document.addEventListener(type, () => setPressed(''), { passive: true })
  // Leaving a pressed control cancels its pressed look, as a native button does.
  document.addEventListener('pointerout', event => { if (pressedKey && !keysAt(event.relatedTarget).includes(pressedKey)) setPressed('') }, { passive: true })
}

/**
 * A disclosure row in the transcript (a tool call, a narration dropdown): hover and press
 * fill only, since its label sets its own ink. One modifier, so every row moves alike.
 */
export function disclosureRow(key: string) {
  return (content: View) => content
    .padding(8)
    .background(fill(look(key)))
    .cornerRadius(6)
    .animation(interactive, motionKey(look(key)))
    .style({ width: '100%', minHeight: isTouch.value ? '44px' : '36px' })
}

/** Height of a list row: 30px for a pointer, 44px for touch. */
export function rowHeight(): number {
  return isTouch.value ? 44 : 30
}

/** Drawn side of a filled key (send): 28px for a pointer, 34px inside a 44px touch target. */
export function keySide(): number {
  return isTouch.value ? 34 : 28
}

/** Side of a square icon control: 28px for a pointer, 44px for touch. */
export function controlSide(): number {
  return isTouch.value ? 44 : 28
}
