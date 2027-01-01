import { expect, test, type Page } from "@playwright/test"
import { signInAsDemo, waitForSpaBoot } from "./support/auth"
import { skipWebKitWhenItCannotLaunch } from "./support/webkit"

skipWebKitWhenItCannotLaunch()
test.use({ serviceWorkers: "block" })
test.beforeEach(async ({ page }) => {
  test.setTimeout(90_000)
  await signInAsDemo(page)
  await page.goto("/repositories")
  await waitForSpaBoot(page)
})

async function open(page: Page) {
  const trigger = page.getByTestId("goto-trigger")
  await trigger.focus()
  await page.keyboard.press("g")
  const dialog = page.getByRole("dialog", { name: "Go to" })
  const input = dialog.getByRole("combobox", { name: "Search destinations" })
  await expect(input).toBeFocused()
  const list = dialog.getByRole("listbox")
  await expect(input).toHaveAttribute("aria-controls", (await list.getAttribute("id"))!)
  return { dialog, list, input, trigger }
}

for (const dark of [false, true]) {
  test(`keeps the active folder visible and qualified in ${dark ? "dark" : "light"} mode`, async ({ page }) => {
    await page.evaluate((value) => document.documentElement.classList.toggle("dark", value), dark)
    const dashboard: string[] = []
    const requests: string[][] = []
    page.on("request", (request) => {
      const path = new URL(request.url()).pathname
      if (path.startsWith("/api/v1/app/dashboard")) dashboard.push(request.url())
      if (path !== "/api/v1/app/navigation/search") return
      const body = request.postDataJSON()
      if (body.query === "blocked" && body.category === "all") requests.push(body.providers ?? [body.provider])
    })
    const { dialog, input, list, trigger } = await open(page)
    // Check the cold local result first, then measure a distinct query once
    // the initial provider discovery and page metadata have settled.
    await input.fill("dashboard")
    await expect(list.getByRole("option", { selected: true })).toContainText("Dashboard")
    await expect(list).toHaveAttribute("aria-busy", "false")
    await input.fill("blocked")
    const folders = list.getByRole("option").filter({ hasText: "Blocked" })
    for (const parent of ["Jobs", "Epics"]) await expect(folders.filter({ hasText: "Dashboard › " + parent })).toBeVisible()
    await expect(list).toHaveAttribute("aria-busy", "false")
    await expect(dialog.getByRole("status")).toContainText(/\d+ destinations/)
    // Allow two extra batches beyond the three title workers and dedicated folder/context lookups.
    expect(requests.length).toBeGreaterThan(0)
    expect(requests.length).toBeLessThanOrEqual(7)
    expect(requests.every((batch) => batch.length <= 5)).toBe(true)
    expect(new Set(requests.flat()).size).toBe(requests.flat().length)
    expect(dashboard).toEqual([])

    await input.press("Tab")
    await expect(dialog.getByRole("button", { name: "Navigation" })).toHaveAttribute("aria-pressed", "true")
    for (const width of [1280, 390]) {
      await page.setViewportSize({ width, height: 720 })
      await expect(dialog).toBeInViewport()
      for (const parent of ["Epics", "Jobs"]) {
        await input.fill(parent + " blocked")
        const selected = list.getByRole("option", { selected: true })
        await expect(selected).toContainText("Dashboard › " + parent)
        await expect(input).toHaveAttribute("aria-activedescendant", (await selected.getAttribute("id"))!)
        await expect(selected).toBeInViewport()
        expect(await dialog.evaluate((el) => el.scrollWidth <= el.clientWidth && el.getBoundingClientRect().width <= innerWidth)).toBe(true)
      }
    }
    await page.setViewportSize({ width: 1280, height: 720 })
    await input.dispatchEvent("keydown", { key: "Enter", isComposing: true })
    await input.press("Control+k")
    await expect(input).toBeFocused()
    await input.press("Escape")
    await expect(trigger).toBeFocused()
  })
}

test("keyboard edits persist across reload and quick-open keeps its slot across scopes", async ({ page }) => {
  const titles = ["Dashboard", "Preview the operator workflow"]
  const { dialog, input, list } = await open(page)
  const favorites = dialog.getByRole("group", { name: "Favorites" })
  const added: string[] = []
  try {
    for (const title of titles) {
      await input.fill(title)
      const star = dialog.getByRole("button", { name: "Favorite " + title, exact: true })
      await expect(star).toBeEnabled()
      await input.press("F6")
      await expect(star).toBeFocused()
      await page.keyboard.press("Enter")
      await expect(dialog.getByRole("button", { name: "Unfavorite " + title, exact: true })).toBeEnabled()
      added.push(title)
      await expect(input).toBeFocused()
    }
    await input.fill("")
    await expect(favorites.getByRole("option").first()).toContainText(titles[0])
    await input.press("F6")
    await page.keyboard.press("F6")
    await expect(favorites.getByRole("button", { name: "Edit" })).toBeFocused()
    await page.keyboard.press("Enter")
    await expect(input).toBeFocused()
    await input.press("Shift+ArrowDown")
    await expect(dialog.getByText("Moved Dashboard to position 2.")).toBeAttached()
    await input.press("Escape")
    await expect(favorites.getByRole("button", { name: "Edit" })).toBeVisible()
    await page.reload()
    await waitForSpaBoot(page)
    await open(page)
    const epic = favorites.getByRole("option", { name: /Preview the operator workflow/ })
    await expect(epic).toHaveAttribute("aria-keyshortcuts", "Control+Shift+1")
    // Simulate losing access between display and activation. The following
    // slot must neither move up nor open in place of the missing Epic.
    await page.route(
      "**/api/v1/app/navigation/favorites",
      async (route) => {
        const response = await route.fetch()
        const snapshot = await response.json()
        snapshot.targets = snapshot.targets.filter((row: { position: number }) => row.position !== 1)
        await route.fulfill({ response, json: snapshot })
      },
      { times: 1 }
    )
    await input.press("Control+Shift+Digit1")
    await expect(epic).toHaveCount(0)
    await expect(page).toHaveURL(/\/repositories$/)
    await expect(dialog).toBeVisible()
    await input.press("Escape")
    await open(page)
    await expect(epic).toHaveAttribute("aria-keyshortcuts", "Control+Shift+1")
    const slug = (await epic.innerText()).match(/EPIC-\d+/)![0]
    await input.press("Tab")
    await expect(list).toHaveAttribute("aria-busy", "false")
    await expect(epic).toHaveCount(0)
    await expect(favorites.getByRole("option", { name: /Dashboard/ })).toHaveAttribute("aria-keyshortcuts", "Control+Shift+2")
    await page.setViewportSize({ width: 390, height: 720 })
    await input.press("Control+Shift+Digit1")
    // Epic detail replaces the incoming slug with its numeric route after loading.
    await expect(page).toHaveURL(/\/epics\/\d+$/)
    const heading = page.getByRole("heading", { level: 1 })
    await expect(heading).toContainText(slug)
    await expect(heading).toContainText(titles[1])
  } finally {
    await page.setViewportSize({ width: 1280, height: 720 })
    await page.goto("/repositories")
    await waitForSpaBoot(page)
    await open(page)
    for (const title of added) {
      const remove = favorites.getByRole("button", { name: "Unfavorite " + title, exact: true })
      await remove.click()
      await expect(remove).toHaveCount(0)
    }
  }
})

test("a late failed batch announces partial results without moving the keyboard selection", async ({ page }) => {
  let release!: () => void
  const pending = new Promise<void>((resolve) => {
    release = resolve
  })
  let held = false
  await page.route("**/api/v1/app/navigation/search", async (route) => {
    const { query, providers, provider } = route.request().postDataJSON()
    const sources: string[] = providers ?? [provider]
    if (query !== "dashboard" || !sources.includes("core.jobs")) return route.continue()
    held = true
    await pending
    await route.fulfill({ status: 503 })
  })
  const { input, list, dialog } = await open(page)
  await input.fill("dashboard")
  await expect.poll(() => held).toBe(true)
  await expect(list).toHaveAttribute("aria-busy", "true")
  await expect(list.getByRole("option").nth(1)).toBeVisible()
  await input.press("ArrowDown")
  const selected = list.getByRole("option", { selected: true })
  const identity = await selected.getAttribute("data-target-id")
  release()
  await expect(dialog.getByRole("status")).toContainText("some results could not be loaded")
  await expect(selected).toHaveAttribute("data-target-id", identity!)
  await input.press("Enter")
  await expect(dialog).toBeHidden()
})

test("a rejected scope clears visible live hits before the next bootstrap", async ({ page }) => {
  await page.goto("/admin/users")
  await waitForSpaBoot(page)
  const { input, list, dialog } = await open(page)
  const title = "Preview walkthrough"
  await input.fill(title)
  const chat = list.getByRole("option", { name: /Preview walkthrough.*CHAT-/ })
  await expect(chat).toBeVisible()
  await expect(list).toHaveAttribute("aria-busy", "false")
  // As on returning from a different window, access is rechecked. Hold the
  // next bootstrap so it cannot hide a stale result by completing quickly.
  let resume!: () => void
  const pending = new Promise<void>((resolve) => {
    resume = resolve
  })
  await page.route("**/api/v1/app/bootstrap", async (route) => {
    await pending
    await route.continue()
  })
  await page.route("**/api/v1/app/navigation/favorites", (route) => route.fulfill({ status: 409 }))
  try {
    const reload = page.waitForRequest("**/api/v1/app/bootstrap")
    await page.evaluate(() => window.dispatchEvent(new Event("focus")))
    await reload
    await expect(chat).toHaveCount(0)
    await input.press("Enter")
    await expect(dialog).toBeVisible()
    await expect(page).toHaveURL(/\/admin\/users$/)
  } finally {
    resume()
  }
})
