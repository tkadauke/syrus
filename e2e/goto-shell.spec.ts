import { expect, test, type Page } from "@playwright/test"
import { signInAsDemo } from "./support/auth"

const SEARCH = "**/api/v1/app/navigation/search"

type Held = { query: string; answer: (targets?: object[]) => Promise<void> }

/** Holds every provider request until the test answers it, echoing each request's own scope. */
function holdProviders(page: Page) {
  const held: Held[] = []
  const released = new Set<string>()
  void page.route(SEARCH, (route) => {
    const body = route.request().postDataJSON() as { query: string; scope: string; providers?: string[] }
    const reply = (targets: object[]) => {
      const result = { targets, failed: false }
      const batches = body.providers?.map((id) => [id, result])
      return route.fulfill({ json: { scope: body.scope, ...(batches ? { batches: Object.fromEntries(batches) } : result) } })
    }
    if (released.has(body.query)) return reply([])
    return new Promise<void>((resolve) => {
      held.push({
        query: body.query,
        answer: async (targets = []) => {
          await reply(targets).catch(() => undefined)
          resolve()
        }
      })
    })
  })
  return {
    held,
    /** Answers and removes the held requests for a query so release() does not fulfill them twice. */
    answerQuery: async (query: string, targets: object[]) => {
      const matching = held.filter((entry) => entry.query === query)
      for (const entry of matching) held.splice(held.indexOf(entry), 1)
      for (const entry of matching) await entry.answer(targets)
    },
    forQuery: (query: string) => held.filter((entry) => entry.query === query),
    release: async () => {
      // Later requests for this query may still be waiting for a provider slot.
      for (const entry of held) released.add(entry.query)
      await Promise.all(held.splice(0).map((entry) => entry.answer()))
    }
  }
}

test.describe("Go to… shell", () => {
  test("finds a saved mockup by its full title in All on the first search", async ({ page }) => {
    await signInAsDemo(page)
    await page.goto("/repositories")
    await page.getByTestId("goto-trigger").click()
    const dialog = page.getByRole("dialog", { name: "Go to" })
    const input = dialog.getByRole("combobox")
    await input.fill("Dashboard onboarding sketch")
    const match = dialog.getByRole("option", { name: /Dashboard onboarding sketch.*MOCKUP-/ })
    await expect(match).toHaveAttribute("aria-selected", "true")
    await input.press("Enter")
    await expect(page).toHaveURL(/\/mockups\/MOCKUP-\d+/)
  })

  test("keeps the Blocked Epics folder when switching from Navigation to All", async ({ page }) => {
    await signInAsDemo(page)
    await page.goto("/repositories")
    await page.getByTestId("goto-trigger").click()
    const dialog = page.getByRole("dialog", { name: "Go to" })
    const input = dialog.getByRole("combobox")
    const folder = dialog.getByRole("option").filter({ hasText: "Blocked" }).filter({ hasText: "Dashboard › Epics" })
    await dialog.getByRole("button", { name: "Navigation", exact: true }).click()
    await input.fill("blocked")
    await expect(folder).toBeVisible()
    await dialog.getByRole("button", { name: "All", exact: true }).click()
    await expect(folder).toBeVisible()
    await input.fill("epics blocked")
    await expect(folder).toHaveAttribute("aria-selected", "true")
    await input.press("Enter")
    await expect(page).toHaveURL(/\/dashboard\/epics\?smart_folder_id=\d+/)
  })

  test("fits Go to beside the bug button at default width and beside More actions at minimum width", async ({ page }) => {
    await page.setViewportSize({ width: 1728, height: 917 })
    await signInAsDemo(page)
    const header = page.getByTestId("desktop-sidebar").locator("[data-sidebar-header-mode]")
    const trigger = header.getByRole("button", { name: "Go to…" })
    await expect(header.getByRole("button", { name: "Report a bug" })).toBeVisible()
    await expect(trigger).toBeVisible()
    const bounds = await header.evaluate((row) => {
      const controls = Array.from(row.querySelectorAll("a, button")).filter((item) => item.getClientRects().length)
      return controls.map((item) => {
        const { left, right, top, bottom } = item.getBoundingClientRect()
        return { left, right, top, bottom }
      })
    })
    const row = (await header.boundingBox())!
    for (const [index, box] of bounds.entries()) {
      expect(box.left).toBeGreaterThanOrEqual(bounds[index - 1]?.right ?? row.x)
      expect(box.right).toBeLessThanOrEqual(row.x + row.width)
      expect(box.top).toBeLessThan(row.y + row.height / 2)
      expect(box.bottom).toBeGreaterThan(row.y + row.height / 2)
    }

    await page.evaluate(() => localStorage.setItem("syrus.sidebar.width", "208"))
    await page.reload()
    const more = header.getByRole("button", { name: /More actions/ })
    await expect(more).toBeVisible()
    await trigger.click()
    await expect(page.getByRole("dialog", { name: "Go to" })).toBeVisible()
    await page.keyboard.press("Escape")
    await expect(trigger).toBeFocused()
    await more.click()
    await expect(header.getByRole("menu")).toBeInViewport({ ratio: 1 })
  })

  test("keeps the dashboard actions and Go to independently clickable", async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 800 })
    await signInAsDemo(page)
    await page.goto("/jobs")
    const trigger = page.getByTestId("desktop-sidebar").getByTestId("goto-trigger")
    await trigger.click()
    await expect(page.getByRole("dialog", { name: "Go to" })).toBeVisible()
    await page.keyboard.press("Escape")
    await expect(trigger).toBeFocused()
    await page.getByRole("link", { name: "New Job", exact: true }).click({ trial: true })
  })

  test("keeps Dashboard distinct from its Jobs board after starring and reopening", async ({ page }) => {
    await signInAsDemo(page)
    await page.goto("/repositories")
    const trigger = page.getByTestId("goto-trigger")
    await trigger.click()
    const dialog = page.getByRole("dialog", { name: "Go to" })
    const star = dialog.getByRole("button", { name: "Favorite Dashboard", exact: true })
    await star.click()
    const favorites = dialog.getByRole("group", { name: "Favorites" })
    const remove = favorites.getByRole("button", { name: "Unfavorite Dashboard", exact: true })
    await expect(remove).toBeEnabled()
    await page.keyboard.press("Escape")
    await trigger.click()
    await expect(remove).toBeEnabled()
    await remove.click()
    await expect(star).toBeEnabled()
  })

  test("opens on g, finds pages locally while providers are slow, and opens the selection", async ({ page }) => {
    // Every provider is held open: local navigation matches must not wait for them.
    const providers = holdProviders(page)
    await signInAsDemo(page)
    await page.goto("/dashboard/jobs")

    await expect(page.getByTestId("goto-trigger")).toBeVisible()
    await page.keyboard.press("g")
    const dialog = page.getByRole("dialog", { name: "Go to" })
    const input = dialog.getByRole("combobox", { name: "Search destinations" })
    await expect(input).toBeFocused()
    await expect(dialog.getByRole("button", { name: "All", exact: true })).toHaveAttribute("aria-pressed", "true")

    await input.fill("repositories")
    await expect(dialog.getByRole("option").first()).toContainText(/Repositories/i)
    await input.press("Enter")
    await expect(page).toHaveURL(/\/repositories/)
    await expect(dialog).toBeHidden()
    await providers.release()
  })

  test("keeps the sidebar Search shortcut separate and cycles tabs without clearing the query", async ({ page }) => {
    await signInAsDemo(page)
    await page.goto("/dashboard/jobs")
    await expect(page.getByTestId("goto-trigger")).toBeVisible()
    await page.keyboard.press("g")
    const dialog = page.getByRole("dialog", { name: "Go to" })
    const input = dialog.getByRole("combobox")
    await input.fill("job")
    await input.press("Tab")
    await expect(dialog.getByRole("button", { name: "Navigation" })).toHaveAttribute("aria-pressed", "true")
    await expect(input).toHaveValue("job")
    await input.press("Shift+Tab")
    await expect(dialog.getByRole("button", { name: "All", exact: true })).toHaveAttribute("aria-pressed", "true")
    // "/" inside the dialog types into the field instead of focusing the sidebar Search.
    await input.press("/")
    await expect(input).toHaveValue("job/")
    await page.keyboard.press("Escape")
    await expect(dialog).toBeHidden()
  })

  test("rapid Enter never opens a row from a superseded query", async ({ page }) => {
    const providers = holdProviders(page)
    await signInAsDemo(page)
    await page.goto("/dashboard/jobs")
    await expect(page.getByTestId("goto-trigger")).toBeVisible()
    await page.keyboard.press("g")
    const dialog = page.getByRole("dialog", { name: "Go to" })
    const input = dialog.getByRole("combobox")
    await input.fill("repositories")
    // The first query is genuinely in flight before it is superseded.
    await expect.poll(() => providers.forQuery("repositories").length).toBeGreaterThan(0)
    await input.fill("zzzz-no-such-destination")
    await input.press("Enter")
    // Now the superseded query answers with a valid, in-scope destination.
    // A manifest-owned identity and route: it is valid for a current request, so only staleness can hide it.
    const stale = {
      id: "entity:repository_document:1",
      owner: "core.repository_documents",
      title: "zzzz stale destination",
      url: "/repositories/1/documents/1",
      category: "all"
    }
    await providers.answerQuery("repositories", [stale])
    await expect.poll(() => providers.forQuery("zzzz-no-such-destination").length).toBeGreaterThan(0)
    await providers.release()
    await expect(page.getByTestId("goto-empty")).toBeVisible()
    await expect(dialog.getByText("zzzz stale destination")).toHaveCount(0)
    await expect(page).toHaveURL(/\/dashboard/)
    await expect(dialog).toBeVisible()
    // The same fixture is accepted for a current request, so only staleness hid it above.
    await input.fill("zzzz stale")
    await expect.poll(() => providers.forQuery("zzzz stale").length).toBeGreaterThan(0)
    await providers.answerQuery("zzzz stale", [stale])
    await expect(dialog.getByText("zzzz stale destination")).toBeVisible()
  })

  test.describe("touch", () => {
    test.use({ hasTouch: true, viewport: { width: 390, height: 780 } })
    test("is usable by touch on a narrow viewport with the keyboard-safe layout", async ({ page }) => {
      await signInAsDemo(page)
      await page.goto("/dashboard/jobs")
      await page.getByTestId("goto-trigger-touch").tap()
      const dialog = page.getByRole("dialog", { name: "Go to" })
      await expect(dialog).toBeVisible()
      const box = await dialog.boundingBox()
      expect(box && box.width <= 390).toBe(true)
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true)
      await dialog.getByRole("combobox").fill("repositories")
      await dialog.getByRole("option").first().tap()
      await expect(page).toHaveURL(/\/repositories/)
    })
  })
})

test("Actions switches modes without navigating on desktop and touch layouts", async ({ page }) => {
  await signInAsDemo(page)
  const start = page.url()
  await page.getByRole("button", { name: "Open Actions", exact: true }).focus()
  await page.keyboard.press("Shift+Period")
  await expect(page.getByRole("combobox", { name: "Type an action…" })).toBeFocused()
  await page.keyboard.press("Backspace")
  await expect(page.getByRole("combobox", { name: "Search destinations" })).toBeFocused()
  await page.keyboard.press("Escape")
  for (const width of [1280, 390, 320]) {
    await page.setViewportSize({ width, height: 800 })
    const trigger = page.getByRole("button", { name: "Open Actions", exact: true })
    await expect(trigger).toBeInViewport({ ratio: 1 })
    await trigger.click()
    const dialog = page.getByRole("dialog", { name: "Actions", exact: true })
    await expect(dialog.getByRole("combobox")).toBeFocused()
    await dialog.getByRole("combobox").fill("quick navigation")
    await expect(dialog.getByRole("option", { name: /Switch to Go to/ })).toHaveAttribute("aria-selected", "true")
    expect(await dialog.evaluate((node) => node.scrollWidth <= node.clientWidth)).toBe(true)
    await page.keyboard.press("Enter")
    const destinations = page.getByRole("combobox", { name: "Search destinations" })
    await expect(destinations).toBeFocused()
    await destinations.fill(">command palette")
    await dialog.getByRole("option", { name: /Open Actions/ }).click()
    await expect(dialog.getByRole("combobox")).toHaveValue("")
    await page.keyboard.press("Escape")
    await expect(trigger).toBeFocused()
    await expect(page).toHaveURL(start)
  }
})
