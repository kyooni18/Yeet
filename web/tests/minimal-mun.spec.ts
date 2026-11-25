import { test, expect } from '@playwright/test'
import { installMockRemote } from './mockRemote'

for (const appearance of ['light', 'dark'] as const) {
  test(`minimal conversation · ${appearance}`, async ({ page }, testInfo) => {
    const errors: string[] = []
    page.on("pageerror", error => errors.push(error.message))
    await page.route("https://static.cloudflareinsights.com/**", route => route.fulfill({ body: "", contentType: "text/javascript" }))
    await installMockRemote(page)
    await page.emulateMedia({ colorScheme: appearance, reducedMotion: 'reduce' })
    await page.goto('/')
    await expect(page.getByText('Interface ready')).toBeVisible()
    const narration = page.locator('.activity-group__narration')
    await expect(narration).toContainText('Checked state and responsive layout')
    await expect(narration).not.toContainText('I checked the semantic state')
    await expect(narration.locator('.activity-group__events')).toHaveCount(0)
    const editor = page.getByRole('textbox', { name: 'Message', exact: true })
    await expect(editor).toBeVisible()
    const geometry = await page.evaluate(() => {
      const content = document.querySelector('.conversation-content')!
      const editor = document.querySelector('textarea')!.getBoundingClientRect()
      return {
        width: innerWidth, scroll: document.documentElement.scrollWidth,
        alignment: Math.abs(editor.left - content.getBoundingClientRect().left - parseFloat(getComputedStyle(content).paddingLeft)),
      }
    })
    expect(geometry.scroll).toBeLessThanOrEqual(geometry.width)
    expect(geometry.alignment).toBeLessThanOrEqual(2) // Surface border, not a wandering reading column.
    await page.screenshot({ path: testInfo.outputPath(`conversation-${appearance}.png`) })
    const header = page.locator('button.trace-disclosure__row').first()
    await header.click()
    await expect(header).toHaveAttribute('aria-expanded', 'true')
    await expect(page.locator('.activity-group__events').first()).toBeVisible()
    for (const view of ['Files', 'Diff', 'Agents']) {
      if (!await page.locator('#sidebar').isVisible()) await page.getByRole('button', { name: 'Toggle sidebar' }).click()
      await page.locator('#sidebar').getByRole('button', { name: new RegExp(`^${view}(?:\\s|$)`) }).click()
      await expect(editor).toHaveCount(0)
      if (view === 'Files') await expect(page.locator('#main')).toContainText('Files')
      if (view === 'Diff') await expect(page.locator('#main')).toContainText('Review changes')
      if (view === 'Agents') await expect(page.getByRole('button', { name: 'Create group', exact: true })).toBeVisible()
      await page.screenshot({ path: testInfo.outputPath(`${view.toLowerCase()}-${appearance}.png`) })
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true)
    }
    expect(errors).toEqual([])
  })
}
