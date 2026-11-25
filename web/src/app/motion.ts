import { Animation, animationCSSStyle } from '@mun/core'
import { animateNative } from '@mun/animation/dom'

/**
 * Yeet's motion vocabulary. Every value is a Mün `Animation`, so `.animation()`,
 * `.transition()` and `withAnimation` play it on the Mün animation runtime
 * (`@mun-ui/animation`): interruptible springs that retarget from their current
 * position and velocity instead of restarting.
 *
 * The parameters are the runtime's own profiles (`@mun-ui/animation` specs.js)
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
 * Ambient loops (activity rings, the working wash's breath) are fixed compositor keyframes,
 * the case the runtime hands to the platform (`animateNative`, WAAPI), so they never cost a
 * main-thread frame or a view update. Several can be mounted at once, and an element's
 * animation ends with the element, so a ref only starts it once. Reduced motion pauses
 * every loop, live, rather than only at mount: the element then shows its own style.
 */
const AMBIENT = 'ambient-motion'
const ambient = new WeakMap<Element, globalThis.Animation>()
const syncAmbient = (animation: globalThis.Animation) => {
  if (reducedMotion?.matches) animation.cancel() // no effect at all, not a frozen frame
  else animation.play()
}
reducedMotion?.addEventListener('change', () => {
  document.querySelectorAll(`.${AMBIENT}`).forEach(element => { const animation = ambient.get(element); if (animation) syncAmbient(animation) })
})
function startAmbient(element: HTMLElement | null, start: (element: HTMLElement) => globalThis.Animation) {
  if (!element || ambient.has(element)) return
  element.classList.add(AMBIENT)
  const animation = start(element)
  ambient.set(element, animation)
  syncAmbient(animation)
}

/** Continuous rotation for an activity ring. */
export function spinRef(element: HTMLElement | null) {
  element?.classList.add('activity-spinner')
  startAmbient(element, element => {
    const animation = animateNative(element, [{ rotate: '0deg' }, { rotate: '360deg' }], { duration: 0.8, easing: 'linear', fill: 'none' })
    animation.effect?.updateTiming({ iterations: Infinity })
    return animation
  })
}

/**
 * The working wash's breath: opacity 0.3 ↔ 1 over 2.8s each way, ease-in-out, for as long
 * as the wash is mounted. It is sampled into held steps rather than eased every frame. The
 * wash fills the window beneath the title bar and composer blurs, so each change of its
 * opacity re-blurs every backdrop layer; a smooth loop did that at the display's full
 * frame rate for a whole run and heated phones. About 9 changes a second on a soft
 * gradient read as the same breath (no step moves the bloom by more than ~1.2% of its
 * colour) at a small fraction of the cost. Reduced motion shows it fully lit and still.
 */
const BREATH_SECONDS = 2.8
const BREATH_STEPS = 24
const BREATH_LOW = 0.3
export function breatheRef(element: HTMLElement | null) {
  startAmbient(element, element => {
    const keyframes = Array.from({ length: BREATH_STEPS + 1 }, (_, index) => {
      const t = index / BREATH_STEPS
      const eased = t * t * (3 - 2 * t)
      return { opacity: String(Math.round((BREATH_LOW + (1 - BREATH_LOW) * eased) * 1000) / 1000), easing: 'step-end' }
    })
    const animation = animateNative(element, keyframes, { duration: BREATH_SECONDS, easing: 'linear', fill: 'none' })
    animation.effect?.updateTiming({ iterations: Infinity, direction: 'alternate' })
    return animation
  })
}
