import { expect, test, type Page } from "@playwright/test"
import { signInAsDemo, waitForSpaBoot } from "./support/auth"

// page.goto resolves on the load event, but the SPA boots later: main.tsx
// awaits the current route's lazy chunk before its first render, and only then
// reads the server-rendered bootstrap and issues the page's queries. Anything
// a spec does to the page before that races the boot. Rewriting the bootstrap
// then replaces the payload the app has not read yet (no user, no sidebar, no
// "Epics" link to click), and a route installed then also answers the page's
// own boot requests rather than only the ones the navigation under test makes.
// Wait for the first commit and the dashboard chrome before instrumenting.
async function openSettledDashboard(page: Page) {
  await page.goto("/dashboard/jobs")
  await waitForSpaBoot(page)
  await expect(page.getByRole("link", { name: "Epics", exact: true })).toBeVisible()
}

// The next in-app link becomes a full document load of its target. The link is
// the sidebar's Repositories entry: a lazily loaded route whose chunk this
// page has not fetched (warm-up is off under automation), so the navigation is
// also the one that would have hit a stale chunk. On desktop the sidebar's
// Notifications control is a popover button, not a link.
async function expectNextNavigationToFullLoad(page: Page) {
  let documentNavigation = false
  page.on("request", (request) => {
    if (request.isNavigationRequest() && new URL(request.url()).pathname === "/repositories") documentNavigation = true
  })
  await page.getByRole("navigation", { name: "Primary" }).getByRole("link", { name: "Repositories", exact: true }).click()

  await expect(page).toHaveURL(/\/repositories$/)
  expect(documentNavigation).toBe(true)
}

test("announces a revision change and full-loads the next navigation", async ({ page }) => {
  await signInAsDemo(page)
  await openSettledDashboard(page)

  // Pose as a page an older revision served: only the embedded revision
  // changes, the rest of the bootstrap stays what the app booted from.
  await page.evaluate(() => {
    const bootstrap = document.getElementById("syrus-bootstrap-data")
    if (!bootstrap?.textContent) throw new Error("missing bootstrap payload")
    const payload = JSON.parse(bootstrap.textContent) as { app?: Record<string, unknown> }
    bootstrap.textContent = JSON.stringify({ ...payload, app: { ...payload.app, revision: "old-revision" } })
  })
  await page.route("**/api/v1/app/dashboard**", async (route) => {
    const response = await route.fetch()
    await route.fulfill({ response, headers: { ...response.headers(), "X-Syrus-Revision": "new-revision" } })
  })

  await page.getByRole("link", { name: "Epics", exact: true }).click()
  await expect(page).toHaveURL(/\/dashboard\/epics$/)
  await expect(page.getByText("A new version of Syrus is available.")).toBeVisible()
  await expect(page.getByRole("button", { name: "Reload" })).toBeVisible()

  await expectNextNavigationToFullLoad(page)
})

test("saves drafts and defers a breaking API update reload until navigation", async ({ page }) => {
  await signInAsDemo(page)
  await openSettledDashboard(page)
  await page.evaluate(() => {
    ;(window as typeof window & { __draftSaveRequests?: number }).__draftSaveRequests = 0
    window.addEventListener("syrus:save-drafts", () => {
      const instrumentedWindow = window as typeof window & { __draftSaveRequests?: number }
      instrumentedWindow.__draftSaveRequests = (instrumentedWindow.__draftSaveRequests ?? 0) + 1
    })
  })
  await page.route("**/api/v1/app/dashboard**", async (route) => {
    const response = await route.fetch()
    const payload = await response.json()
    await route.fulfill({ response, json: { ...payload, v: 2 } })
  })

  await page.getByRole("link", { name: "Epics", exact: true }).click()

  await expect(page.getByText(/Syrus must reload because the API changed/)).toBeVisible()
  await expect(page.getByRole("button", { name: "Reload now" })).toBeVisible()
  await expect(page.getByRole("button", { name: "Dismiss notification" })).toHaveCount(0)
  expect(await page.evaluate(() => (window as typeof window & { __draftSaveRequests?: number }).__draftSaveRequests)).toBe(1)

  await expectNextNavigationToFullLoad(page)
})
