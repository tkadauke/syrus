import { expect, test, type Page, type TestInfo } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"

const VIEWPORTS = [
  { name: "iphone-15-pro", width: 393, height: 852 },
  { name: "desktop", width: 1440, height: 900 }
] as const

for (const viewport of VIEWPORTS) {
  test(`keeps system cadences compact and calendar content visible at ${viewport.name}`, async ({ page }, testInfo) => {
    await page.setViewportSize(viewport)
    await mockDenseCalendar(page)
    await signInAsDemo(page)
    await page.goto("/calendar")

    const summary = page.getByRole("button", { name: /24 system cadences/ })
    const grid = page.getByTestId("week-time-grid")
    await expect(summary).toBeVisible()
    await expect(grid).toBeVisible()
    await expect(page.getByRole("button", { name: "Meaningful calendar event" })).toBeVisible()
    await expect(page.getByRole("button", { name: "System poller 23" })).toHaveCount(0)

    const [summaryBox, gridBox] = await Promise.all([summary.boundingBox(), grid.boundingBox()])
    expect(summaryBox).not.toBeNull()
    expect(gridBox).not.toBeNull()
    expect(summaryBox!.height).toBeLessThanOrEqual(48)
    expect(gridBox!.y).toBeLessThan(viewport.height)
    expect(Math.min(gridBox!.y + gridBox!.height, viewport.height) - gridBox!.y).toBeGreaterThanOrEqual(100)
    await expectNoPageOverflow(page)

    await retainScreenshot(page, testInfo, `calendar-${viewport.name}.png`)
  })
}

test("keeps expanded cadence details inside a bounded desktop dialog", async ({ page }, testInfo) => {
  await page.setViewportSize(VIEWPORTS[1])
  await mockDenseCalendar(page)
  await signInAsDemo(page)
  await page.goto("/calendar")

  await page.getByRole("button", { name: /24 system cadences/ }).click()
  const dialog = page.getByRole("dialog", { name: "High-frequency cadence bands" })
  await expect(dialog).toBeVisible()
  await expect(dialog.getByRole("button", { name: "System poller 23" })).toBeVisible()

  const box = await dialog.boundingBox()
  expect(box).not.toBeNull()
  expect(box!.y).toBeGreaterThanOrEqual(0)
  expect(box!.y + box!.height).toBeLessThanOrEqual(VIEWPORTS[1].height)
  const scrolling = await dialog.evaluate((element) => ({ clientHeight: element.clientHeight, scrollHeight: element.scrollHeight }))
  expect(scrolling.scrollHeight).toBeGreaterThan(scrolling.clientHeight)
  await expectNoPageOverflow(page)

  await retainScreenshot(page, testInfo, "calendar-cadence-dialog-desktop.png")
})

async function mockDenseCalendar(page: Page) {
  const startsAt = new Date()
  startsAt.setHours(12, 0, 0, 0)
  const bands = Array.from({ length: 24 }, (_, index) => ({
    source_id: "calendar:solid_queue",
    id: `band-${index}`,
    kind: "recurring_maintenance",
    title: `System poller ${index}`,
    starts_at: startsAt.toISOString(),
    destination_path: "/admin/queues",
    state: "healthy",
    cadence: { label: "every minute", band: true },
    metadata: {}
  }))

  await page.route("**/api/v1/app/calendar/events*", (route) => route.fulfill({
    json: {
      events: [
        ...bands,
        {
          source_id: "calendar:test",
          id: "meaningful-event",
          kind: "test",
          title: "Meaningful calendar event",
          starts_at: startsAt.toISOString(),
          destination_path: "/test",
          state: "planned",
          metadata: {}
        }
      ],
      failures: []
    }
  }))
}

async function expectNoPageOverflow(page: Page) {
  const overflow = await page.evaluate(() => ({
    body: document.body.scrollWidth - document.body.clientWidth,
    html: document.documentElement.scrollWidth - document.documentElement.clientWidth
  }))
  expect(overflow.body).toBeLessThanOrEqual(1)
  expect(overflow.html).toBeLessThanOrEqual(1)
}

async function retainScreenshot(page: Page, testInfo: TestInfo, filename: string) {
  await page.screenshot({ path: testInfo.outputPath(filename), fullPage: false })
}
