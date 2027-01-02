import { test, expect } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"

test("signed-in user can open the Schedules page", async ({ page }) => {
  await signInAsDemo(page)

  await page.goto("/scheduled_tasks")

  await expect(page.getByRole("heading", { name: "Scheduled tasks" })).toBeVisible()
})

for (const [path, title] of [
  ["scheduled_tasks", "Preview upcoming runs"],
  ["cron_templates", "Preview template"]
]) {
  test(`${title} keeps a long unbroken name inside the dialog on desktop and mobile`, async ({ page }) => {
    await signInAsDemo(page)
    const name = "production_europe_weekly_repository_maintenance_dependency_review"
    const timezone = "America/New_York"
    await page.route("**/api/v1/app/scheduled_tasks/actions", (route) => route.fulfill({ json: { name, timezone, runs: ["2030-01-07T14:00:00Z"] } }))
    await page.goto(`/${path}/1?preview=1&account=1&revision=v1`)
    const dialog = page.getByRole("dialog", { name: title })
    const description = dialog.getByText(`${name} · ${timezone}`, { exact: true })
    await expect(description).toBeVisible()
    for (const viewport of [
      { width: 1280, height: 800 },
      { width: 393, height: 852 }
    ]) {
      await page.setViewportSize(viewport)
      await expect(dialog).toBeInViewport({ ratio: 1 })
      const overflow = await description.evaluate((element) => element.scrollWidth - element.clientWidth)
      expect(overflow, `Preview text overflows at ${viewport.width}px`).toBeLessThanOrEqual(1)
      await expect(dialog.getByRole("button", { name: "Close" })).toBeInViewport()
    }
  })
}
