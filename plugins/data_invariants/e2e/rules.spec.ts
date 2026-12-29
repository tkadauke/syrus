import { expect, test } from "@playwright/test"
import { signIn, signInAsDemo, NON_ADMIN_USER } from "../../../e2e/support/auth"

test("the sidebar follows authorized deep links and drops disabled pages", async ({ page, browser }) => {
  test.setTimeout(120_000)
  const root = "/data_invariants"
  await signInAsDemo(page)
  await page.goto("/admin/plugins/data_invariants")
  const enable = page.getByRole("button", { name: "Enable", exact: true })
  const disable = page.getByRole("button", { name: "Disable", exact: true })
  await expect(enable.or(disable).first()).toBeVisible()
  const initiallyDisabled = await enable.isVisible()
  if (initiallyDisabled) await enable.click()
  await expect(disable).toBeVisible({ timeout: 60000 })
  const reader = await browser.newPage()
  try {
    await page.goto("/admin" + root)
    await expect(page).toHaveURL(/\/data_invariants$/)
    await page.getByRole("link", { name: /Missing owners/ }).click()
    await expect(page).toHaveURL(/\/data_invariants\/rules\/\d+$/)
    const path = new URL(page.url()).pathname
    await expect(page.getByRole("link", { name: "Data Invariants", exact: true })).toHaveClass(/(^| )text-brand( |$)/)
    await signIn(reader, NON_ADMIN_USER)
    await reader.goto("/admin" + path)
    await expect(reader).toHaveURL(new RegExp(path + "$"))
    await expect(reader.getByText("Missing owners", { exact: true }).first()).toBeVisible()
    await expect(reader.getByRole("button", { name: "Save schedule" })).toHaveCount(0)
    expect((await reader.goto(root + "/checks"))?.status()).toBe(404)
    expect((await reader.request.get("/api/v1/app" + root + "/checks")).status()).toBe(404)
    await page.goto("/admin/plugins/data_invariants")
    await disable.click()
    await expect(enable).toBeVisible({ timeout: 60000 })
    expect((await reader.goto(path))?.status()).toBe(404)
    expect((await reader.request.get("/api/v1/app" + path)).status()).toBe(404)
  } finally {
    await reader.close()
    await page.goto("/admin/plugins/data_invariants")
    await expect(enable.or(disable).first()).toBeVisible()
    if (initiallyDisabled && (await disable.isVisible())) await disable.click()
    if (!initiallyDisabled && (await enable.isVisible())) await enable.click()
    await expect(initiallyDisabled ? enable : disable).toBeVisible()
  }
})
