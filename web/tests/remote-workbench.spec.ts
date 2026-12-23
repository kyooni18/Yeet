import { expect, test, type Page } from '@playwright/test'
import { installMockRemote } from './mockRemote'

async function emit(page: Page, patch: Record<string, unknown>, sequence = 2) {
  await page.evaluate(({ patch, sequence }) => {
    (window as unknown as { __yeetEmit: (message: unknown) => void }).__yeetEmit({
      type: 'state_update', version: 1, sequence, revision: sequence, patch,
    })
  }, { patch, sequence })
}

test.beforeEach(async ({ page }) => {
  await page.route('https://static.cloudflareinsights.com/**', route => route.fulfill({ body: '' }))
  await installMockRemote(page)
  await page.goto('/')
  await expect(page.getByText('Interface ready')).toBeVisible()
})

test('large workspace and session lists scroll without displacing navigation or settings', async ({ page }) => {
  await emit(page, {
    known_workspaces: Array.from({ length: 50 }, (_, i) => ({
      id: i ? `/work/${i}` : '/Users/test/Code/Rust/Yeet',
      path: i ? `/work/${i}` : '/Users/test/Code/Rust/Yeet',
      display_name: i ? `Workspace ${i}` : 'Yeet', updated_at: new Date().toISOString(), session_count: 1, is_current: !i,
    })),
    saved_sessions: Array.from({ length: 60 }, (_, i) => ({
      id: `session-${i}`, title: `Session ${i}`, updated_at: new Date().toISOString(), model: 'gpt-5.6-sol', message_count: 1,
    })),
  })
  const sidebar = page.locator('#sidebar')
  if (!await sidebar.isVisible()) await page.getByRole('button', { name: 'Toggle sidebar', exact: true }).click()
  await expect(sidebar.getByRole('combobox')).toHaveCount(0)
  await expect(sidebar.getByRole('button', { name: 'Switch workspace' })).toHaveCount(0)
  const scroll = sidebar.locator('.sidebar-scroll')
  // The list renders after the emit; poll rather than read it once.
  await expect.poll(() => scroll.evaluate(el => el.scrollHeight > el.clientHeight)).toBe(true)
  await sidebar.locator('.session-row').last().focus()
  await expect(sidebar.locator('.session-row').last()).toBeInViewport()
  await expect(sidebar.getByRole('button', { name: 'New session', exact: true })).toBeInViewport()
  await expect(sidebar.getByRole('button', { name: 'Settings', exact: true })).toBeInViewport()
  const search = sidebar.getByRole('searchbox', { name: 'Search sessions' })
  await search.fill('session-59')
  await expect(sidebar.getByText('Search results (1)')).toBeVisible()
  await expect(sidebar.locator('.session-row')).toHaveCount(1)
  await search.press('Escape')
  await expect(search).toHaveValue('')
  await search.fill('not a session')
  await expect(sidebar.getByText('No matching sessions')).toBeVisible()
  await sidebar.getByRole('button', { name: 'Clear search' }).click()
  await expect(search).toBeFocused()
  await expect(sidebar.getByText('Recent sessions')).toBeVisible()
  await emit(page, { conversation: [], current_session_id: null }, 3)
  if ((page.viewportSize()?.width ?? 0) < 900) await sidebar.getByRole('button', { name: 'Hide sidebar' }).click()
  const picker = page.getByRole('combobox', { name: 'Workspace for new chat' })
  await expect(picker).toBeVisible()
  await expect(picker.locator('option')).toHaveCount(50)
  await picker.selectOption('/work/49')
  await expect.poll(() => page.evaluate(() => (window as any).__yeetSent.filter((message: any) => message.type === 'ui_toolbar_action' && message.action?.type === 'choose_workspace').at(-1)?.action.value.id)).toBe('/work/49')

})

test('workspace panel reads live changes and files, preserves the draft, and remembers dismissal', async ({ page }, testInfo) => {
  const editor = page.getByRole('textbox', { name: 'Message', exact: true })
  await editor.fill('Keep this draft while I browse')
  const panel = page.locator('#workspace-panel')
  if (!await panel.isVisible()) await page.getByRole('button', { name: 'Toggle workspace panel' }).click()
  await expect(panel.getByRole('button', { name: 'Status', exact: true })).toHaveAttribute('aria-pressed', 'true')
  await expect(panel.locator('.panel-summary')).toContainText('2 changed files')
  await expect(panel.getByLabel('Context usage')).toHaveAttribute('value', '21')
  await expect(panel.getByText('42,000 / 200,000 tokens')).toBeAttached()
  await expect(panel.getByRole('button', { name: 'Model GPT-5.6 Sol' })).toBeAttached()
  await expect(panel).toContainText('69% remaining')
  await expect(panel.locator('.status-row').filter({ hasText: 'Cost' })).toHaveCount(0)
  await expect(page.locator('.composer-context')).toContainText('21% context')
  await panel.getByRole('button', { name: /^Changes/ }).click()
  await expect(panel.getByLabel('Diff preview')).toContainText('refill')
  await panel.getByRole('button', { name: 'docs/notes.md' }).click()
  await expect(panel.getByRole('button', { name: 'docs/notes.md' })).toHaveAttribute('aria-pressed', 'true')
  await panel.getByRole('button', { name: 'Files', exact: true }).click()
  await panel.getByRole('button', { name: /^src/ }).click()
  await panel.getByRole('button', { name: /^limiter.ts/ }).click()
  await expect(panel.getByText('FILE DETAILS')).toBeVisible()
  await panel.getByRole('button', { name: 'Review changes →' }).click()
  await expect(panel.getByLabel('Diff preview')).toBeVisible()
  await expect(editor).toHaveValue('Keep this draft while I browse')
  const reads = () => page.evaluate(() => (window as unknown as { __yeetSent: { type: string }[] })
    .__yeetSent.filter(message => message.type === 'workspace_changes_request').length)
  const beforeRun = await reads()
  await emit(page, { is_streaming: true })
  await expect(page.locator('.send-button [data-mun="RoundedRectangle"]')).toHaveCount(1)
  await emit(page, { is_streaming: false }, 3)
  await expect.poll(reads).toBeGreaterThan(beforeRun)
  await page.screenshot({ path: testInfo.outputPath('workspace-panel.png') })
  await panel.getByRole('button', { name: 'Hide workspace panel' }).click()
  await expect(panel).toHaveCount(0)
  await expect(editor).toHaveValue('Keep this draft while I browse')
  await page.reload()
  await expect(page.getByText('Interface ready')).toBeVisible()
  await expect(panel).toHaveCount(0)
  await page.getByRole('button', { name: 'Toggle workspace panel' }).click()
  await panel.getByRole('button', { name: /^Changes/ }).click()
  await expect(panel.locator('.panel-row').first()).toContainText('src/limiter.ts')
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true)
})

test('docked panes never cover the main area, and a drawer closes from an outside tap', async ({ page }) => {
  const width = page.viewportSize()!.width
  // Every control a reader needs stays hit-testable beside whatever panes are docked.
  const covered = () => page.evaluate(() => ['Session settings', 'Attach files', 'Model and reasoning', 'Message', 'Toggle workspace panel']
    .filter(name => {
      const element = document.querySelector<HTMLElement>(`[aria-label="${name}"]`)
      if (!element) return false
      const box = element.getBoundingClientRect()
      return !element.contains(document.elementFromPoint(box.x + box.width / 2, box.y + box.height / 2))
    }))
  await expect.poll(covered).toEqual([])
  // A drawer (narrow sidebar, or the workspace panel below desktop width) dismisses from outside.
  if (width >= 1280) return
  const drawer = width < 900 ? '#sidebar' : '#workspace-panel'
  await page.getByRole('button', { name: width < 900 ? 'Toggle sidebar' : 'Toggle workspace panel', exact: true }).click()
  await expect(page.locator(drawer)).toBeVisible()
  // Points no drawer reaches, whatever its slide position: past the narrow sidebar's 40px
  // reserve, or left of a 320px workspace panel.
  await page.mouse.click(width < 900 ? width - 8 : 300, page.viewportSize()!.height / 2)
  await expect(page.locator(drawer)).toHaveCount(0)
})

test('overlay drawers contain keyboard focus, dismiss with Escape, and return focus', async ({ page }) => {
  test.skip((page.viewportSize()?.width ?? 0) >= 1280, 'Docked panels are deliberately non-modal')
  const toggle = page.getByRole('button', { name: 'Toggle workspace panel' })
  await toggle.click()
  const panel = page.getByRole('dialog', { name: 'Workspace panel' })
  await expect(panel).toHaveAttribute('aria-modal', 'true')
  await expect(page.locator('#main')).toHaveAttribute('inert', '')
  const last = panel.getByRole('button', { name: 'Manage providers & authentication' })
  await last.focus()
  await page.keyboard.press('Tab')
  await expect(panel.getByRole('button', { name: 'Refresh workspace' })).toBeFocused()
  await page.keyboard.press('Shift+Tab')
  await expect(last).toBeFocused()
  await page.keyboard.press('Escape')
  await expect(panel).toHaveCount(0)
  await expect(page.locator('#main')).not.toHaveAttribute('inert', '')
  await expect(toggle).toBeFocused()
  if ((page.viewportSize()?.width ?? 0) < 900) {
    const navToggle = page.getByRole('button', { name: 'Toggle sidebar', exact: true })
    await navToggle.click()
    await expect(page.getByRole('dialog', { name: 'Workspace navigation' })).toHaveAttribute('aria-modal', 'true')
    await page.keyboard.press('Escape')
    await expect(page.locator('#sidebar')).toHaveCount(0)
    await expect(navToggle).toBeFocused()
  }
})

test('transcript follows growing output but preserves a reader’s scroll position', async ({ page }) => {
  const thread = page.getByRole('region', { name: 'Conversation', exact: true })
  const content = Array.from({ length: 70 }, (_, i) => `Paragraph ${i}: a readable update about the workspace.`).join('\n\n')
  const entries = (text: string) => [{ id: 'long-response', kind: { type: 'assistant', content: text } }]
  await emit(page, { conversation: entries(content) })
  await expect(page.getByText('Paragraph 69:', { exact: false })).toBeVisible()
  const distance = () => thread.evaluate(el => el.scrollHeight - el.clientHeight - el.scrollTop)
  await expect.poll(distance).toBeLessThan(3)
  await thread.evaluate(el => { el.scrollTop = 0 })
  const jump = page.getByRole('button', { name: 'Jump to latest' })
  await expect(jump).toBeVisible()
  // The chip stands above the composer, never across its edge.
  const jumpBox = await jump.boundingBox(), composerBox = await page.locator('.composer-surface').boundingBox()
  expect(jumpBox!.y + jumpBox!.height).toBeLessThanOrEqual(composerBox!.y)
  // Same custom markdown element: ResizeObserver must see shadow-DOM growth.
  await emit(page, { conversation: entries(content + '\n\nNew output at the bottom.') }, 3)
  await expect.poll(() => thread.evaluate(el => el.scrollTop)).toBeLessThan(3)
  await jump.click()
  await expect.poll(distance).toBeLessThan(3)
  await expect(jump).toHaveCount(0)
  await emit(page, { conversation: entries(content + '\n\n' + 'More output.\n\n'.repeat(20)) }, 4)
  await expect.poll(distance).toBeLessThan(3)
  await expect(page.getByRole('textbox', { name: 'Message', exact: true })).toBeInViewport()
  await expect(page.getByRole('button', { name: 'Send', exact: true })).toBeInViewport()
  await emit(page, { conversation: [] }, 5)
  await expect(page.getByText('What should we work on?', { exact: true })).toBeInViewport()
  await expect(page.getByRole('textbox', { name: 'Message', exact: true })).toBeInViewport()
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true)
})

test('working indicator is hollow and respects reduced motion', async ({ page }) => {
  await page.emulateMedia({ reducedMotion: 'reduce' })
  await emit(page, { is_streaming: true })
  const spinner = page.locator('.activity-spinner').first()
  await expect(spinner).toBeVisible()
  await expect(spinner).toHaveCSS('background-color', 'rgba(0, 0, 0, 0)')
  await expect(spinner.locator('svg')).toHaveCount(0)
  await expect(spinner).toHaveCSS('border-top-style', 'solid')
  expect(await spinner.evaluate(el => getComputedStyle(el).borderTopColor !== getComputedStyle(el).borderBottomColor)).toBe(true)
  await expect(page.locator('.composer-hint')).toHaveCount(0)
  await expect(spinner).toHaveCSS('rotate', 'none')
  await page.waitForTimeout(400) // The working timer advances more than once.
  await expect(spinner).toHaveCSS('rotate', 'none')
  await page.emulateMedia({ reducedMotion: 'no-preference' })
  await expect.poll(() => spinner.evaluate(el => getComputedStyle(el).rotate)).not.toBe('none')
})

test('working row shows Working... and elapsed clock without flickering across phases', async ({ page }) => {
  await page.clock.install()
  await page.goto('/')
  await expect(page.getByText('Interface ready')).toBeVisible()

  await emit(page, { is_streaming: true }, 2)
  const working = page.locator('.working-status')
  await expect(working).toBeVisible()
  await expect(working.locator('.activity-spinner')).toBeVisible()
  await expect(working.locator('.working-label')).toHaveText('Working...')
  await expect(working.locator('.working-elapsed')).toContainText('0s')

  await page.evaluate(() => {
    const el = document.querySelector('.working-status') as HTMLElement & { __marker?: boolean }
    const spin = document.querySelector('.working-status .activity-spinner') as HTMLElement & { __marker?: boolean }
    el.__marker = true
    spin.__marker = true
  })

  // Advance clock across minutes and hours while transitioning through tool and streaming phases.
  await page.clock.runFor(65_000)
  await expect(working.locator('.working-elapsed')).toContainText('1m 05s')
  await emit(page, {
    conversation: [{ id: 't1', kind: { type: 'toolCall', toolCall: { id: 't1', name: 'read_file', arguments: '{"path":"a.ts"}', status: 'running' } } }],
    active_assistant_entry_id: 'a2',
    active_assistant_text: 'Streaming reply...',
  }, 3)
  await page.clock.runFor(3_600_000)
  await expect(working.locator('.working-elapsed')).toContainText('1h 1m 05s')

  const preserved = await page.evaluate(() => {
    const el = document.querySelector('.working-status') as (HTMLElement & { __marker?: boolean }) | null
    const spin = document.querySelector('.working-status .activity-spinner') as (HTMLElement & { __marker?: boolean }) | null
    return Boolean(el?.__marker && spin?.__marker)
  })
  expect(preserved).toBe(true)

  await emit(page, { is_streaming: false, active_assistant_entry_id: null, active_assistant_text: '' }, 4)
  await expect(working).toHaveCount(0)
})
