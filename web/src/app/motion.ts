import { Animation, Transition, animationCSSStyle } from '@munar/core'
import { animateNative } from '@munar/animation/dom'

/**
 * Yeet's motion vocabulary. Every value is a Mün `Animation`, so `.animation()`,
 * `.transition()` and `withAnimation` play it on the Mün animation runtime
 * (`@munar/animation`): interruptible springs that retarget from their current
 * position and velocity instead of restarting.
 *
 * The parameters are the runtime's own profiles (`@munar/animation` specs.js)
 * at the response a UI-sized move resolves to, so app motion and runtime-driven
 * motion feel like one system.
 */

/** Appear, disappear, move: the runtime `snappy` profile (response 0.19-0.27, damping 0.88). Settles in ~0.3s. */
export const snappy = Animation.spring(0.24, 0.88)
/** Hover, press and selection fills on a control: the runtime `interactive` profile, short and unbouncy. */
export const interactive = Animation.spring(0.16, 0.92)
/** Materials (blur, scrim) follow their surface without lingering behind it. */
export const material = Animation.spring(0.2, 0.9)
/** Settle time of `material` in ms, for APIs that take a plain duration (blur fades). */
export const materialMs = Math.round(parseFloat(animationCSSStyle(material)?.transitionDuration ?? '0.27') * 1000)

/** Floating glass moves as a unit without opacity or scale, preserving its backdrop. */
export const floatingTransition = Transition.move('bottom', 6).animation(material)
/** Inline disclosure leaves the surrounding text still. */
export const disclosureTransition = Transition.opacity.animation(material)
/** Sheets emerge from their resting position instead of zooming the contents. */
export const sheetEntrance = Transition.asymmetric(
  Transition.opacity.combined(Transition.move('bottom', 8)), Transition.identity,
).animation(material)

/**
 * CSS that the view tree cannot own (pseudo-elements, third-party DOM such as the
 * progressive blur's layers) reads the same springs through variables generated
 * here, never through hand-copied curves.
 */
export function publishMotionTokens(root: HTMLElement = document.documentElement) {
  const tokens: Array<[string, Animation]> = [['spring', snappy], ['interactive', interactive], ['material', material]]
  for (const [name, animation] of tokens) {
    const style = animationCSSStyle(animation)
    if (!style) continue
    root.style.setProperty(`--${name}`, style.transitionTimingFunction)
    root.style.setProperty(`--${name}-duration`, style.transitionDuration)
  }
}

const reducedMotion = typeof matchMedia === 'function' ? matchMedia('(prefers-reduced-motion: reduce)') : undefined

/**
 * Activity rings use fixed compositor keyframes without a view update per frame.
 * Cancel the animation when the reduced-motion preference changes, so the ring
 * retains its resting appearance rather than freezing at an arbitrary angle.
 */
const spinners = new WeakMap<Element, globalThis.Animation>()
const syncSpinner = (animation: globalThis.Animation) => {
  if (reducedMotion?.matches) animation.cancel() // no effect at all, not a frozen frame
  else animation.play()
}
reducedMotion?.addEventListener('change', () => {
  document.querySelectorAll('.activity-spinner').forEach(element => {
    const animation = spinners.get(element)
    if (animation) syncSpinner(animation)
  })
})

/** A brief rotation marks the start of work; the label carries longer waits. */
export function spinRef(element: HTMLElement | null) {
  if (!element || spinners.has(element)) return
  element.classList.add('activity-spinner')
  const animation = animateNative(element, [{ rotate: '0deg' }, { rotate: '360deg' }], { duration: 0.8, easing: 'linear', fill: 'none' })
  animation.effect?.updateTiming({ iterations: 5 })
  spinners.set(element, animation)
  syncSpinner(animation)
}
