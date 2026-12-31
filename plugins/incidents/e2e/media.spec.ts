import { expect, test } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"
import { waitForPluginEnabled } from "../../../e2e/support/plugins"

test("incident media fits a narrow phone and jumps to the original comment", async ({ page }) => {
  test.slow()
  await signInAsDemo(page)
  await page.goto("/admin/plugins")
  const card = page
    .getByRole("region", { name: "Registered plugins" })
    .locator("article")
    .filter({ has: page.getByRole("heading", { name: "Incidents", exact: true }) })
  await expect(card).toBeVisible()
  const enable = card.getByRole("button", { name: "Enable" })
  if (await enable.isVisible()) {
    await enable.click()
    await waitForPluginEnabled(page, "incidents")
  }

  await page.setViewportSize({ width: 360, height: 800 })
  const file = { id: 5, filename: "trace".repeat(32) + ".log", byte_size: 200, content_type: "text/plain" }
  const item = { entry_id: 12, user_id: 4, recorded_at: "2026-01-01T12:00:00Z", actor_kind: "human" }
  const caption = "Error-" + "a".repeat(150)
  const incident = { display_id: "INC-7", title: "Outage", level: "L2", impact: "Slow requests\n".repeat(45), repositories: [] }
  await page.route("**/api/v1/app/incidents/INC-7**", (route) => {
    const path = new URL(route.request().url()).pathname
    if (path.endsWith("/media")) return route.fulfill({ json: { readers: 3, items: [{ ...item, ...file, caption }] } })
    if (path.endsWith("/timeline"))
      return route.fulfill({ json: { readers: 3, items: [{ ...item, media: file, body: caption, operation: "comment", occurred_at: item.recorded_at }] } })
    return route.fulfill({ json: { incident } })
  })
  await page.goto("/incidents/INC-7?media=1")
  const panel = page.locator("#timeline")
  await expect(panel.getByRole("link", { name: /Download/ })).toHaveCount(1)
  await panel.locator("input[type=file]").setInputFiles({ name: file.filename, mimeType: file.content_type, buffer: Buffer.from("trace") })
  await expect(panel.getByRole("button", { name: "Remove file" })).toBeVisible()
  expect(await panel.evaluate((node) => node.scrollWidth <= node.clientWidth && node.getBoundingClientRect().right <= innerWidth)).toBe(true)
  await panel.getByRole("link", { name: "View source entry" }).click()
  await expect(page).toHaveURL(/entry=12#timeline$/)
  await expect(panel.getByRole("button", { name: "Reply" })).toBeVisible()
  await expect(panel.getByText(caption)).toBeInViewport()

  await page.setViewportSize({ width: 1280, height: 720 })
  await page.goto("/incidents/INC-7?media=1")
  await panel.getByRole("link", { name: "View source entry" }).click()
  await expect(page).toHaveURL(/entry=12#timeline$/)
  await expect(panel.getByText(caption)).toBeInViewport()
})
