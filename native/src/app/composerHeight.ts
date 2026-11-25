import { bindElement } from './dom'

/**
 * The composer floats over the transcript, so the transcript needs to know how
 * much of its bottom edge is covered. Publishes it as `--composer-h` on the root.
 */
export const composerRef = bindElement(element => {
  const root = document.documentElement
  // A root custom property restyles the whole document: write it only when it changes.
  let published = ''
  const publish = () => {
    const height = `${Math.ceil(element.getBoundingClientRect().height)}px`
    if (height !== published) root.style.setProperty('--composer-h', published = height)
  }
  publish()
  const observer = new ResizeObserver(publish)
  observer.observe(element)
  return () => { observer.disconnect(); root.style.removeProperty('--composer-h'); published = '' }
})
