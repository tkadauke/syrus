import { expect, test, type Page } from "@playwright/test"
import { signInAsDemo } from "./support/auth"

const SEARCH = "**/api/v1/app/navigation/search"
const EMPTY = { targets: [], failed: false, scope: "" }

/** Holds every provider request until `release` is called, so the test controls when late answers land. */
function holdProviders(page: Page, body: object = EMPTY) {
  const waiting: Array<() => Promise<void>> = []
  let seen = 0
  void page.route(SEARCH, (route) => {
    seen += 1
    return new Promise<void>((resolve) => {
      waiting.push(async () => {
        await route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(body) }).catch(() => undefined)
        resolve()
      })
    })
  })
  return {
    requests: () => seen,
    release: async () => {
      await Promise.all(waiting.splice(0).map((answer) => answer()))
    }
  }
}

test.describe("Go to… shell", () => {
  test("opens on g, finds pages locally while providers are slow, and opens the selection", async ({ page }) => {
    // Every provider is held open: local navigation matches must not wait for them.
    const providers = holdProviders(page)
    await signInAsDemo(page)
    await page.goto("/dashboard/jobs")

    await page.keyboard.press("g")
    const dialog = page.getByRole("dialog", { name: "Go to" })
    const input = dialog.getByRole("combobox", { name: "Search destinations" })
    await expect(input).toBeFocused()
    await expect(dialog.getByRole("button", { name: "All" })).toHaveAttribute("aria-pressed", "true")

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
    await page.keyboard.press("g")
    const dialog = page.getByRole("dialog", { name: "Go to" })
    const input = dialog.getByRole("combobox")
    await input.fill("job")
    await input.press("Tab")
    await expect(dialog.getByRole("button", { name: "Navigation" })).toHaveAttribute("aria-pressed", "true")
    await expect(input).toHaveValue("job")
    await input.press("Shift+Tab")
    await expect(dialog.getByRole("button", { name: "All" })).toHaveAttribute("aria-pressed", "true")
    // "/" inside the dialog types into the field instead of focusing the sidebar Search.
    await input.press("/")
    await expect(input).toHaveValue("job/")
    await page.keyboard.press("Escape")
    await expect(dialog).toBeHidden()
  })

  test("rapid Enter never opens a row from a superseded query", async ({ page }) => {
    const providers = holdProviders(page, { targets: [], failed: true, scope: "" })
    await signInAsDemo(page)
    await page.goto("/dashboard/jobs")
    await page.keyboard.press("g")
    const input = page.getByRole("dialog", { name: "Go to" }).getByRole("combobox")
    await input.fill("repositories")
    await input.fill("zzzz-no-such-destination")
    await input.press("Enter")
    // Let the held answers for both queries land, then check that nothing stale was opened.
    await expect.poll(providers.requests).toBeGreaterThan(0)
    await providers.release()
    await expect(page.getByTestId("goto-empty")).toBeVisible()
    await expect(page).toHaveURL(/\/dashboard/)
    await expect(page.getByRole("dialog", { name: "Go to" })).toBeVisible()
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
