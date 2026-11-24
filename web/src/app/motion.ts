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
/** Ambient "still working" pulse; it loops until its view leaves. */
export const breathe = Animation.easeInOut(1.2).repeatForever(true)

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
 * Continuous rotation for an activity ring. A fixed compositor keyframe is the case the
 * runtime hands to the platform (`animateNative`, WAAPI), so spinning never costs a
 * main-thread frame or a view update. Several rings can be mounted at once, and an
 * element's animation ends with the element, so the ref only starts it once. Reduced
 * motion pauses every ring, live, rather than only at mount.
 */
const SPINNER = 'activity-spinner'
const spinning = new WeakMap<Element, globalThis.Animation>()
const syncSpin = (animation: globalThis.Animation) => {
  if (reducedMotion?.matches) animation.cancel() // no effect at all, not a frozen 0deg
  else animation.play()
}
reducedMotion?.addEventListener('change', () => {
  document.querySelectorAll(`.${SPINNER}`).forEach(element => { const animation = spinning.get(element); if (animation) syncSpin(animation) })
})
export function spinRef(element: HTMLElement | null) {
  if (!element || spinning.has(element)) return
  element.classList.add(SPINNER)
  const animation = animateNative(element, [{ rotate: '0deg' }, { rotate: '360deg' }], { duration: 0.8, easing: 'linear', fill: 'none' })
  animation.effect?.updateTiming({ iterations: Infinity })
  spinning.set(element, animation)
  syncSpin(animation)
}
