import { expect, test as base, type Locator, type Page } from "@playwright/test"
import { signIn, signInAsDemo, NON_ADMIN_USER } from "../../../e2e/support/auth"

const root = "/data_invariants"
const test = base.extend<{ enabledPage: Page }>({
  enabledPage: async ({ page }, use) => {
    await signInAsDemo(page)
    await page.goto("/admin/plugins/data_invariants")
    const enable = page.getByRole("button", { name: "Enable", exact: true })
    const disable = page.getByRole("button", { name: "Disable", exact: true })
    await expect(enable.or(disable).first()).toBeVisible()
    const initiallyDisabled = await enable.isVisible()
    if (initiallyDisabled) await enable.click()
    await expect(disable).toBeVisible({ timeout: 60000 })
    try {
      await use(page)
    } finally {
      await page.goto("/admin/plugins/data_invariants")
      await expect(enable.or(disable).first()).toBeVisible()
      if (initiallyDisabled && (await disable.isVisible())) await disable.click()
      if (!initiallyDisabled && (await enable.isVisible())) await enable.click()
      await expect(initiallyDisabled ? enable : disable).toBeVisible()
    }
  }
})

test("the sidebar follows authorized deep links and drops disabled pages", async ({ enabledPage: page, browser }) => {
  test.setTimeout(180_000)
  const enable = page.getByRole("button", { name: "Enable", exact: true })
  const disable = page.getByRole("button", { name: "Disable", exact: true })
  const sidebar = page.getByRole("navigation", { name: "Primary" }).getByRole("link", { name: "Data Invariants", exact: true })
  const reader = await browser.newPage()
  try {
    await page.goto("/admin" + root)
    await expect(page).toHaveURL(/\/data_invariants$/)
    const activeColor = await sidebar.evaluate((link) => getComputedStyle(link).color)
    await page.getByRole("link", { name: /Missing owners/ }).click()
    await expect(page).toHaveURL(/\/data_invariants\/rules\/\d+$/)
    const path = new URL(page.url()).pathname
    await expect(sidebar).toHaveCSS("color", activeColor)
    await page.getByRole("link", { name: "Database targets" }).click()
    await page.getByRole("link", { name: /External inventory/ }).click()
    await expect(page).toHaveURL(/\/data_invariants\/targets\/\d+$/)
    const external = new URL(page.url()).pathname
    // The target list also has a saved connection picker until navigation finishes.
    await expect(page.getByRole("heading", { name: "External inventory", exact: true })).toBeVisible()
    const picker = page.getByRole("combobox", { name: "Saved connection ID" })
    const inventory = picker.getByRole("option", { name: /Inventory reader/ })
    await expect(inventory).toHaveCount(1)
    await picker.selectOption({ label: await inventory.innerText() })
    await expect(picker.getByRole("option", { selected: true, name: /Inventory reader/ })).toHaveCount(1)
    await expect(picker).toHaveAccessibleDescription(/Inventory reader/)

    await signIn(reader, NON_ADMIN_USER)
    await reader.goto("/admin" + path)
    await expect(reader).toHaveURL(new RegExp(path + "$"))
    await expect(reader.getByText("Missing owners", { exact: true }).first()).toBeVisible()
    await expect(reader.getByRole("button", { name: "Save schedule" })).toHaveCount(0)
    await reader.getByRole("link", { name: "Data Invariants", exact: true }).click()
    await expect(reader).toHaveURL(/\/data_invariants$/)
    await reader.getByRole("link", { name: "Database targets" }).click()
    await reader.getByRole("link", { name: /External inventory/ }).click()
    await expect(reader).toHaveURL(new RegExp(external + "$"))
    await reader.goto(external)
    await reader.getByLabel("Read-only SQL query").fill("DELETE FROM accounts")
    await reader.getByRole("button", { name: "Test query" }).click()
    await expect(reader.getByText(/Result · rejected/)).toBeVisible()
    await expect(reader.getByRole("combobox", { name: "Saved connection ID" })).toHaveCount(0)
    await expect(reader.getByRole("button", { name: "Save target" })).toHaveCount(0)
    await expect(reader.getByRole("link", { name: "Manage connections in DB Browser" })).toHaveCount(0)
    expect((await reader.goto(root + "/checks"))?.status()).toBe(404)
    expect((await reader.request.get("/api/v1/app" + root + "/checks")).status()).toBe(404)
    await page.goto("/admin/plugins/data_invariants")
    await expect(sidebar).not.toHaveCSS("color", activeColor)
    await disable.click()
    await expect(enable).toBeVisible({ timeout: 60000 })
    expect((await reader.goto(path))?.status()).toBe(404)
    expect((await reader.request.get("/api/v1/app" + path)).status()).toBe(404)
  } finally {
    await reader.close()
  }
})

async function expectWrappedText(locator: Locator) {
  await expect(locator).toBeVisible()
  const bounds = await locator.evaluate((element) => {
    const range = document.createRange()
    range.selectNodeContents(element)
    const rects = Array.from(range.getClientRects())
    const box = element.getBoundingClientRect()
    return {
      wraps: rects.some((rect) => rect.top >= rects[0].bottom),
      fits: rects.every((rect) => rect.left >= 0 && rect.right <= window.innerWidth && rect.right <= box.right && rect.bottom <= box.bottom)
    }
  })
  expect(bounds).toEqual({ wraps: true, fits: true })
}

test.describe("narrow layout", () => {
  test.use({ serviceWorkers: "block" })

  test("long connection summaries and reason filters fit beside their controls", async ({ enabledPage: page }) => {
    await page.setViewportSize({ width: 390, height: 844 })
    const label = "inventory".repeat(10)
    await page.route("**/api/v1/app/data_invariants/targets", (route) =>
      route.fulfill({ json: { targets: [], connections: [{ id: 45, engine: "postgresql", label }] } })
    )
    await page.goto(root + "/targets")
    const picker = page.getByRole("combobox", { name: "Saved connection ID" })
    await picker.selectOption("45")
    await expectWrappedText(page.getByText(label).and(page.getByRole("paragraph")))

    await page.route("**/api/v1/app/data_invariants/violations", (route) =>
      route.fulfill({
        json: {
          filter: { and: [{ field: "search", op: "contains", value: "import".repeat(25) }] },
          violations: [{ id: 8, identity: 8, generation: 1, detection_count: 2, first_detected_at: "2026-01-01", last_detected_at: "2026-01-03" }]
        }
      })
    )
    await page.goto(root + "/violations")
    const edit = page.getByRole("button", { name: /Identity.*import/ })
    const remove = page.getByRole("button", { name: /Remove Identity.*filter/ })
    await expect(remove).toBeInViewport({ ratio: 1 })
    await expectWrappedText(edit)
    const right = await edit.evaluate((button) => button.getBoundingClientRect().right)
    expect(right).toBeLessThanOrEqual(await remove.evaluate((button) => button.getBoundingClientRect().left))
    await expect(page.getByText("Detections · 2")).toBeVisible()
  })
})
