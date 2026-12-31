import { expect, test } from "@playwright/test"
import { signInAsDemo } from "./support/auth"

const SEARCH = "**/api/v1/app/navigation/search"

test.describe("Go to… shell", () => {
  test("opens on g, finds pages locally while providers are slow, and opens the selection", async ({ page }) => {
    // Every provider answers late: local navigation matches must not wait for them.
    await page.route(SEARCH, async (route) => {
      await new Promise((resolve) => setTimeout(resolve, 1200))
      await route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify({ targets: [], failed: false, scope: "" }) })
    })
    await signInAsDemo(page)
    await page.goto("/dashboard/jobs")

    await page.keyboard.press("g")
    const dialog = page.getByRole("dialog", { name: "Go to" })
    const input = dialog.getByRole("combobox", { name: "Search destinations" })
    await expect(input).toBeFocused()
    await expect(dialog.getByRole("button", { name: "All" })).toHaveAttribute("aria-pressed", "true")

    await input.fill("repositories")
    await expect(dialog.getByRole("option").first()).toContainText(/Repositories/i, { timeout: 500 })
    await input.press("Enter")
    await expect(page).toHaveURL(/\/repositories/)
    await expect(dialog).toBeHidden()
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
    await page.route(SEARCH, async (route) => {
      await new Promise((resolve) => setTimeout(resolve, 800))
      await route.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify({ targets: [], failed: true, scope: "" }) })
    })
    await signInAsDemo(page)
    await page.goto("/dashboard/jobs")
    await page.keyboard.press("g")
    const input = page.getByRole("dialog", { name: "Go to" }).getByRole("combobox")
    await input.fill("repositories")
    await input.fill("zzzz-no-such-destination")
    await input.press("Enter")
    // Nothing matches the final query, so nothing opens and the dialog stays.
    await expect(page).toHaveURL(/\/dashboard/)
    await expect(page.getByRole("dialog", { name: "Go to" })).toBeVisible()
  })

  test("is usable by touch on a narrow viewport with the keyboard-safe layout", async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 780 })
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
