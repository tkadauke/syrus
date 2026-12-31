import { expect, test } from "@playwright/test"
import { signInAsDemo } from "./support/auth"

test("long API token names fit inside rotate and revoke confirmations", async ({ page }) => {
  test.slow()
  const name = "a".repeat(99) + "Z"
  await signInAsDemo(page)
  await page.route("**/api/v1/app/credentials", async (route) => {
    const response = await route.fetch()
    const json = await response.json()
    json.credential_status.api_tokens = [{ id: 42, name }]
    await route.fulfill({ response, json })
  })
  await page.goto("/credentials")
  const row = page.getByRole("region", { name: "API tokens" }).getByRole("listitem").filter({ hasText: name })
  for (const viewport of [
    { width: 393, height: 852 },
    { width: 1280, height: 800 }
  ]) {
    await page.setViewportSize(viewport)
    for (const action of ["Rotate token", "Revoke"]) {
      await row.getByRole("button", { name: action }).click()
      const dialog = page.getByRole("dialog", { name: new RegExp(name) })
      await expect(dialog.getByText(name, { exact: false })).toBeVisible()
      const overflow = await dialog.evaluate((element) => element.scrollWidth - element.clientWidth)
      expect.soft(overflow, `${action} must keep the token name inside the dialog at ${viewport.width}px`).toBeLessThanOrEqual(0)
      await dialog.getByRole("button", { name: "Cancel" }).click()
    }
  }
})
