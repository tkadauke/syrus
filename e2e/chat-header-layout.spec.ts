import { expect, test, type Page } from "@playwright/test"
import { signInAsDemo } from "./support/auth"
import { skipWebKitWhenItCannotLaunch } from "./support/webkit"

skipWebKitWhenItCannotLaunch()
test.slow()
test.use({ deviceScaleFactor: 2, serviceWorkers: "block" })

async function watchHeaders(page: Page) {
  return page.evaluateHandle(async () => {
    await document.fonts.ready
    function measure(selector: string) {
      const row = document.querySelector(selector)
      if (!row) return null
      const { top, height, bottom } = row.getBoundingClientRect()
      const border = parseFloat(getComputedStyle(row).borderBottomWidth)
      return { top, height, border, divider: bottom - border }
    }
    function layout() {
      return {
        sidebar: measure('[data-testid="desktop-sidebar"] div:has(> [data-sidebar-header-mode])'),
        title: measure("header:has(h1)"),
        workspace: measure('nav[aria-label="Chat workspace tabs"]')
      }
    }
    const baseline = layout()
    const changes: ReturnType<typeof layout>[] = []
    const baselineJson = JSON.stringify(baseline)
    function sample() {
      const current = layout()
      if (JSON.stringify(current) !== baselineJson) changes.push(current)
      else requestAnimationFrame(sample)
    }
    requestAnimationFrame(sample)
    return { baseline, changes }
  })
}

for (const width of [1728, 1280]) {
  test(`desktop chat dividers stay aligned at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 918 })
    await page.addInitScript(() => {
      localStorage.setItem("syrus.sidebar.width", "360")
      localStorage.setItem("syrus.chat.workspace.collapsed", "false")
    })
    await signInAsDemo(page)
    const chatLink = page.getByRole("link", { name: "Preview walkthrough" })
    const chatPath = await chatLink.getAttribute("href")
    const response = await page.request.get(`/api/v1/app${chatPath}`)
    expect(response.ok()).toBe(true)
    const seededChat = await response.json()
    let pending = true
    let title = "Short"
    let tabCount = 1
    let goal = false
    let unread = 0
    await page.route("**/api/v1/app/notifications?pagination=false", (route) => route.fulfill({ json: { v: 1, unread_count: unread, notifications: [] } }))
    await page.route(`**/api/v1/app${chatPath}`, async (route) => {
      const data = structuredClone(seededChat)
      Object.assign(data.chat, { title, title_pending: pending })
      data.preview_panels = []
      data.workspace_tabs = Array.from({ length: tabCount }, (_, i) => ({
        id: `panel-${i}`,
        label: `Workspace panel ${i}`,
        component: "fixture",
        closable: true,
        order: i
      }))
      data.active_goal = goal ? { id: 1, prompt: "Inspect the layout", status: "active", approval_policy: "manual", iteration_count: 0 } : null
      await route.fulfill({ json: data })
    })
    // A reconnect refetches the stale chat query without remounting the page.
    const refresh = () =>
      page.evaluate(() => {
        window.dispatchEvent(new Event("offline"))
        window.dispatchEvent(new Event("online"))
      })
    await chatLink.click()
    await expect(page.getByTestId("chat-message-stream")).toContainText("Show me what is happening")
    const tabs = page.getByRole("navigation", { name: "Chat workspace tabs" })
    const heading = page.locator("header h1 span[title]")
    const bell = page.getByTestId("desktop-sidebar").getByRole("button", { name: /^Notifications/ })
    await expect(tabs).toBeVisible()
    const strip = tabs.locator("div[aria-label]")
    expect(await strip.evaluate((el) => el.scrollWidth <= el.clientWidth)).toBe(true)
    await expect(heading).toHaveText("Naming chat...")
    await expect(bell).toHaveText("")
    const watcher = await watchHeaders(page)
    const row = { top: 0, height: 52, border: 1, divider: 51 }
    expect(await watcher.evaluate((w) => w.baseline)).toEqual({ sidebar: row, title: row, workspace: row })
    const titleRow = page.locator("header").filter({ has: page.locator("h1") })
    await expect(titleRow.getByTestId("goto-trigger")).toHaveCount(0)
    await expect(page.getByTestId("desktop-sidebar").getByTestId("goto-trigger")).toBeVisible()
    const bounds = await titleRow.evaluate((el) => {
      const { left, right } = el.getBoundingClientRect()
      return { left, right }
    })
    expect(bounds.left).toBe(await page.getByTestId("desktop-sidebar").evaluate((el) => el.getBoundingClientRect().right))
    expect(bounds.right).toBe(await tabs.evaluate((el) => el.closest("aside")!.getBoundingClientRect().left))
    const list = page.locator('[data-tour="chat-message-list"]')
    const listTop = () => list.evaluate((el) => el.getBoundingClientRect().top)
    expect(await listTop()).toBe(52)
    await expect(list).toHaveCSS("border-top-width", "0px")

    pending = false
    await refresh()
    await expect(heading).toHaveText(title)
    title = "A long chat title ".repeat(30).trim()
    await refresh()
    await expect(heading).toHaveText(title)
    await expect(heading).toHaveCSS("text-overflow", "ellipsis")
    expect(await heading.evaluate((el) => el.scrollWidth > el.clientWidth)).toBe(true)

    tabCount = 5
    await refresh()
    const panel = (i: number) => tabs.getByRole("button", { name: `Workspace panel ${i}`, exact: true })
    await expect(panel(4)).toBeVisible()
    await expect(panel(4).locator("..").getByTestId("workspace-tab-badge")).toHaveCSS("position", "absolute")
    expect(await strip.evaluate((el) => el.scrollWidth > el.clientWidth)).toBe(true)
    for (const i of [4, 0, 4]) {
      await panel(i).click()
      await expect(panel(i).locator("..")).toHaveClass(/border-brand/)
      await expect(panel(i).locator("..")).toHaveCSS("border-bottom-width", "2px")
    }
    expect(await strip.evaluate((el) => el.scrollLeft)).toBeGreaterThan(0)
    for (let i = 4; i > 0; i--) {
      await tabs.getByRole("button", { name: `Close workspace tab: Workspace panel ${i}` }).click()
      await expect(panel(i)).toHaveCount(0)
    }
    expect(await strip.evaluate((el) => el.scrollWidth <= el.clientWidth)).toBe(true)

    let now = Date.now()
    for (unread of [1, 12, 0]) {
      // Expire the notifications query before reopening the real bell popover.
      now += 31_000
      await page.clock.setFixedTime(now)
      await bell.click()
      await expect(bell).toHaveText(unread > 9 ? "9+" : unread ? String(unread) : "")
      if (unread) await expect(bell.locator("span")).toHaveCSS("position", "absolute")
      await bell.click()
    }
    expect(await listTop()).toBe(52)

    goal = true
    await refresh()
    const goalStrip = page.getByTestId("active-goal-strip")
    await expect(goalStrip).toContainText("Inspect the layout")
    const goalLayout = await goalStrip.evaluate(async (el) => {
      await Promise.all(el.parentElement!.getAnimations().map((animation) => animation.finished))
      const { top, bottom } = el.getBoundingClientRect()
      const messages = document.querySelector('[data-tour="chat-message-list"]')!.getBoundingClientRect()
      return { top, bottom, messagesTop: messages.top }
    })
    expect(goalLayout.top).toBeGreaterThanOrEqual(52)
    expect(goalLayout.messagesTop).toBeGreaterThanOrEqual(goalLayout.bottom)
    expect(goalLayout.messagesTop).toBeGreaterThan(52)
    goal = false
    await refresh()
    await expect(goalStrip).toHaveCount(0)
    await expect.poll(listTop).toBe(52)
    await page.evaluate(() => new Promise<void>((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve()))))
    expect(await watcher.evaluate((w) => w.changes)).toEqual([])
    await page.unrouteAll({ behavior: "wait" })
  })
}
