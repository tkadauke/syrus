import { expect, test } from "@playwright/test"
import { signInAsDemo } from "./support/auth"
import { openJobsListFilteredByTitle } from "./support/dashboard"

test("mobile progress follows the title column across viewport changes and expansion", async ({ page }) => {
  test.slow()
  await signInAsDemo(page)
  const seedTitle = "Inspect preview dashboard states"
  const title = "Check a long title with an unbroken revision " + "abcdef0123456789".repeat(4)

  // Keep the seeded permissions, controls and shell. Give the matching Job
  // deterministic running progress without starting a real worker.
  await page.route("**/api/v1/app/dashboard?*", async (route) => {
    if (new URL(route.request().url()).searchParams.get("section") !== "rows") return route.continue()
    const response = await route.fetch()
    const json = await response.json()
    for (const job of json.items ?? []) {
      if (job.title !== seedTitle) continue
      Object.assign(job, {
        title,
        latest_workflow_id: 1,
        latest_workflow_state: "running",
        latest_workflow_progress: { step: "implement", completed: 1, total: 3 },
        epic: null,
        pr_number: null,
        source_chat: null,
        total_cost_usd: null
      })
    }
    await route.fulfill({ response, json })
  })
  await openJobsListFilteredByTitle(page, seedTitle)
  await expect(page.getByRole("table").getByRole("link", { name: title })).toBeVisible()

  const row = page.getByRole("article", { name: title })
  for (const width of [402, 360]) {
    await page.setViewportSize({ width, height: 812 })
    await expect(row).toBeVisible()
    const details = row.getByRole("button", { name: /Details for JOB-/ })
    for (const expanded of [false, true]) {
      await expect(details).toHaveAttribute("aria-expanded", String(expanded))
      const link = await row.getByRole("link", { name: title }).boundingBox()
      const track = await row.getByRole("progressbar").boundingBox()
      expect(track!.x).toBeCloseTo(link!.x)
      expect(track!.y).toBeGreaterThan(link!.y + link!.height)
      expect(await row.evaluate((node) => node.scrollWidth)).toBeLessThanOrEqual(width)
      await details.click()
    }
    await expect(row.getByRole("checkbox")).not.toBeChecked()
  }
})
