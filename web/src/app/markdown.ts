import DOMPurify from 'dompurify'
import MarkdownIt from 'markdown-it'

const md = new MarkdownIt({ html: false, linkify: true, breaks: true })

const style = new CSSStyleSheet()
style.replaceSync(`
  :host { display: block; overflow-wrap: anywhere; }
  .body > :first-child { margin-top: 0; }
  .body > :last-child { margin-bottom: 0; }
  p, ul, ol, pre, blockquote, table { margin: 0 0 0.75em; }
  ul, ol { padding-inline-start: 1.5em; }
  li + li { margin-top: 0.25em; }
  li > :last-child { margin-bottom: 0; }
  pre { padding: 12px 16px; border: 1px solid var(--line); border-radius: var(--r-inline, 6px); background: var(--panel); overflow-x: auto; font: 13px/1.55 var(--mono); }
  code { font-family: var(--mono); font-size: 0.92em; }
  pre code { font: inherit; }
  :not(pre) > code { padding: 0.1em 0.3em; border-radius: var(--r-inline); background: var(--hover); }
  h1, h2, h3, h4, h5, h6 { margin: 1.25em 0 0.4em; line-height: 1.35; font-size: 1em; font-weight: var(--w-emphasis); }
  h1 { font-size: 1.35em; }
  h2 { font-size: 1.2em; }
  h3 { font-size: 1.08em; }
  strong, b { font-weight: var(--w-emphasis, 400); }
  a { color: inherit; text-underline-offset: 0.18em; }
  blockquote { padding-left: 12px; border-left: 2px solid var(--line); color: var(--muted); }
  table { border-collapse: collapse; }
  th, td { padding: 6px 16px 6px 0; border-bottom: 1px solid var(--line); text-align: left; vertical-align: top; }
  th { font-weight: var(--w-emphasis, 400); }
  tr:last-child > td { border-bottom: 0; }
`)

const listItem = /^(?:[-*+]|\d{1,9}[.)])(?:[ \t]|$)/
const fenceOpen = /^ {0,3}(`{3,}|~{3,})/

/**
 * The furthest point at or after `from` (itself such a point) where `source` can be cut so
 * the parts render to exactly the HTML of the whole: the start of a complete line that
 * follows a blank line outside a code fence and begins a new top-level block, so it is not
 * indented (a continuation or indented code) and is not a list item (which could join the
 * list above). A cut never splits a block, so settled blocks never change as text streams in.
 */
function settledEnd(source: string, from: number): number {
  let cut = from
  let fence: { char: string; length: number } | undefined
  let blankBefore = false
  for (let start = from; start < source.length;) {
    const end = source.indexOf('\n', start)
    if (end < 0) break // the last line is still arriving
    const line = source.slice(start, end)
    const blank = line.trim() === ''
    if (!fence && blankBefore && !blank && !/^\s/.test(line) && !listItem.test(line)) cut = start
    const marker = line.match(fenceOpen)?.[1]
    if (fence) {
      if (marker && marker[0] === fence.char && marker.length >= fence.length && line.trim() === marker) fence = undefined
    } else if (marker) {
      fence = { char: marker[0], length: marker.length }
    }
    blankBefore = blank
    start = end + 1
  }
  return cut
}

const render = (source: string): DocumentFragment => DOMPurify.sanitize(md.render(source), { RETURN_DOM_FRAGMENT: true })

/**
 * `<yeet-markdown source="…">`. Mün owns an element's light-DOM children and
 * cannot set innerHTML, so the rendered markdown lives in a shadow root.
 *
 * Streaming replaces the source many times a second, each time with a longer copy of the
 * same text. Blocks that can no longer change are rendered once and kept; only the
 * unsettled tail is parsed, sanitized and replaced. Re-rendering the whole message per
 * update made every reply cost quadratic work in its length.
 */
class YeetMarkdown extends HTMLElement {
  static observedAttributes = ['source']
  private readonly body: HTMLDivElement
  private text: string | null = null
  /** Length of the source prefix rendered as settled blocks. */
  private settled = 0
  /** The nodes rendered from the unsettled tail, replaced on every update. */
  private tail: ChildNode[] = []

  constructor() {
    super()
    const root = this.attachShadow({ mode: 'open' })
    root.adoptedStyleSheets = [style]
    this.body = document.createElement('div')
    this.body.className = 'body'
    root.append(this.body)
  }

  get source() { return this.text ?? '' }
  set source(value: string) {
    value = value ?? ''
    if (value === this.text) return
    const previous = this.text ?? ''
    this.text = value
    if (!value.startsWith(previous.slice(0, this.settled))) {
      this.body.replaceChildren()
      this.settled = 0
    } else {
      for (const node of this.tail) node.remove()
    }
    const cut = settledEnd(value, this.settled)
    if (cut > this.settled) {
      this.body.append(render(value.slice(this.settled, cut)))
      this.settled = cut
    }
    const tail = render(value.slice(this.settled))
    this.tail = [...tail.childNodes]
    this.body.append(tail)
  }

  attributeChangedCallback(_name: string, _old: string | null, value: string | null) { this.source = value ?? '' }
}

if (!customElements.get('yeet-markdown')) customElements.define('yeet-markdown', YeetMarkdown)
