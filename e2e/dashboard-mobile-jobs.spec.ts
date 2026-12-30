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

test.describe("mobile dashboard tour", () => {
  test.use({ hasTouch: true, viewport: { width: 402, height: 812 } })

  test("the creation beacon leaves New and both view switches tappable", async ({ page }) => {
    test.slow()
    await signInAsDemo(page)
    // A readiness warning would push the view switches away from the beacon.
    await page.route("**/api/v1/app/setup", async (route) => {
      const response = await route.fetch()
      await route.fulfill({ response, json: { ...(await response.json()), readiness: { status: "ok", checks: [] } } })
    })
    // Keep view changes local to this browser.
    await page.route("**/api/v1/app/dashboard/preferences", (route) => route.fulfill({ json: { v: 1 } }))
    for (const width of [402, 360]) {
      await page.setViewportSize({ width, height: 812 })
      await page.goto("/dashboard/jobs?view=list")
      const beacon = page.getByRole("button", { name: "Open the dialog" })
      await expect(beacon).toBeVisible()
      const create = page.getByRole("button", { name: "+ New", exact: true })
      const list = page.getByRole("link", { name: "List", exact: true })
      const kanban = page.getByRole("link", { name: "Kanban", exact: true })
      await expect(list).toHaveAttribute("aria-current", "page")
      await kanban.tap()
      await expect(kanban).toHaveAttribute("aria-current", "page")
      await list.tap()
      await expect(list).toHaveAttribute("aria-current", "page")
      await create.tap()
      await expect(page.getByRole("dialog", { name: "Create" })).toBeVisible()
    }
  })
})
