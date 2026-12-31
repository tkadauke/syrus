import { test, expect } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"

// This dev sandbox seeds a demo repository and demo Jobs (db/seeds.rb) but
// deliberately has no GitHub App registration and no user github_token (see
// .syrus.yml's visual_review.seed_notes). Repository settings should report
// that state while the issue browser still renders its local cache.
test("signed-in user sees connection settings and the empty local GitHub Issues cache", async ({ page }) => {
  await signInAsDemo(page)

  await page.goto("/repositories")
  await page.getByRole("link", { name: "demo/syrus-preview" }).click()
  await expect(page).toHaveURL(/\/repositories\/\d+$/)
  await expect(page.getByRole("heading", { name: "demo/syrus-preview", level: 1 })).toBeVisible()

  // GitHub App connection settings on the repository overview: no App is
  // registered for this instance and the repo has no active installation,
  // so it falls back to PAT mode and offers to register the App.
  await expect(page.getByText("PAT fallback because this repository has no active App installation.")).toBeVisible()
  await expect(page.getByRole("link", { name: "Register Syrus App" })).toBeVisible()

  // GitHub Issues reads the poll-synchronized local cache, so browsing remains
  // available without making a live GitHub request or requiring credentials.
  await page.getByRole("link", { name: "GitHub Issues", exact: true }).click()
  await expect(page).toHaveURL(/\/repositories\/\d+\/plugin\/issues$/)
  await expect(page.getByRole("heading", { name: "No issues in Open" })).toBeVisible()
  await expect(page.getByText("0 issues", { exact: true })).toBeVisible()

  // Reload to prove the cached empty state is derived server-side on every
  // load, not just an artifact of client-side tab navigation.
  await page.reload()
  await expect(page.getByRole("heading", { name: "No issues in Open" })).toBeVisible()
  await expect(page.getByText("0 issues", { exact: true })).toBeVisible()
})

test("signed-in user browses the fixture-backed source on a Job's Source tab", async ({ page }) => {
  await signInAsDemo(page)

  await page.goto("/repositories")
  await page.getByRole("link", { name: "demo/syrus-preview" }).click()
  await page.getByRole("link", { name: "Inspect preview dashboard states" }).click()
  await expect(page).toHaveURL(/\/jobs\/(\d+)$/)

  // The seeded demo Job carries a development-only diff fixture that also
  // backs the Source tab, so the repository (which has no GitHub token or
  // installation) still renders the source browser instead of the
  // "not configured" empty state.
  await page.getByRole("button", { name: "Source", exact: true }).click()
  // The Source tab is its own route (App.tsx: "/jobs/:id/source"), not a
  // ?tab= query parameter.
  await expect(page).toHaveURL(/\/jobs\/\d+\/source$/)
  await expect(page.getByText("Viewing")).toBeVisible()
  await expect(page.getByText("GitHub token not configured. Add one in Settings to browse source.")).toHaveCount(0)

  await page.reload()
  await expect(page.getByText("Viewing")).toBeVisible()
  await expect(page.getByText("GitHub token not configured. Add one in Settings to browse source.")).toHaveCount(0)
})

test("issue cards, pagination and desktop controls fit at their responsive breakpoints", async ({ page }) => {
  await signInAsDemo(page)
  await page.goto("/repositories")
  await page.getByRole("link", { name: "demo/syrus-preview" }).click()
  let title = "Issue " + "x".repeat(90)
  let label = "unbroken".repeat(8)
  await page.route(/\/api\/v1\/app\/repositories\/\d+\/issues\?/, async (route) => {
    const response = await route.fetch()
    const payload = await response.json()
    await route.fulfill({ response, json: {
      ...payload, issue_count: 120, page: 1, per_page: 50, total_pages: 3,
      issues: [{
        number: 7, title, state: "open", html_url: "https://github.com/demo/syrus-preview/issues/7",
        labels: [{ name: label, color: "0075ca" }], delegated: false
      }]
    } })
  })
  await page.getByRole("link", { name: "GitHub Issues", exact: true }).click()
  const issue = page.getByRole("link", { name: title })
  const badge = page.getByText(label, { exact: true })
  for (const width of [320, 375, 402]) {
    await page.setViewportSize({ width, height: 800 })
    await expect(page.getByRole("article").filter({ has: issue })).toBeVisible()
    for (const element of [issue, badge, page.getByText("Previous", { exact: true }), page.getByRole("button", { name: "Next" })]) {
      await expect(element).toBeVisible()
      const box = await element.evaluate((node) => ({
        left: node.getBoundingClientRect().left, right: node.getBoundingClientRect().right,
        overflow: node.scrollWidth - node.clientWidth
      }))
      expect(box.left).toBeGreaterThanOrEqual(0)
      expect(box.right).toBeLessThanOrEqual(width)
      expect(box.overflow).toBeLessThanOrEqual(1)
    }
    const status = await page.getByText("Showing 1–50 of 120").boundingBox()
    const next = await page.getByRole("button", { name: "Next" }).boundingBox()
    expect(next!.y).toBeGreaterThanOrEqual(status!.y + status!.height)
  }

  await page.setViewportSize({ width: 768, height: 900 })
  // Short content leaves the column free to collapse if its minimum is lost.
  title = "Fix typo"
  label = "bug"
  await page.reload()
  const cell = page.getByRole("cell").filter({ has: page.getByRole("link", { name: title }) })
  await expect(cell).toBeVisible()
  expect(await cell.evaluate((node) => node.getBoundingClientRect().width / parseFloat(getComputedStyle(document.documentElement).fontSize))).toBeGreaterThanOrEqual(20)
  expect(await cell.getByText(label, { exact: true }).evaluate((node) => getComputedStyle(node).wordBreak)).not.toBe("break-all")

  await page.setViewportSize({ width: 1440, height: 900 })
  const columns = await page.getByRole("button", { name: "Columns" }).boundingBox()
  for (const element of [page.getByRole("heading", { name: "Open", exact: true }), page.getByText("120 issues", { exact: true })]) {
    const box = await element.boundingBox()
    expect(box!.y).toBeLessThan(columns!.y + columns!.height)
    expect(box!.y + box!.height).toBeGreaterThan(columns!.y)
  }
})

test("highlights the GitHub Issues tab and follows the active issue folder", async ({ page }) => {
  await signInAsDemo(page)
  await page.goto("/repositories")
  await page.getByRole("link", { name: "demo/syrus-preview" }).click()
  const tab = page.getByRole("link", { name: "GitHub Issues", exact: true })
  const inactiveBorder = await tab.evaluate((node) => getComputedStyle(node).borderBottomColor)
  await tab.click()
  await page.mouse.move(0, 0)
  await expect(page.getByRole("heading", { name: "No issues in Open" })).toBeVisible()
  await expect(tab).not.toHaveCSS("border-bottom-color", inactiveBorder)

  const folders = page.getByRole("navigation", { name: "Issue folders" })
  const inbox = folders.getByRole("link", { name: /Inbox/ })
  const delegated = folders.getByRole("link", { name: /Delegated/ })
  const inactiveBackground = await inbox.evaluate((node) => getComputedStyle(node).backgroundColor)
  await inbox.click()
  await page.mouse.move(0, 0)
  await expect(page.getByRole("heading", { name: "Inbox", exact: true })).toBeVisible()
  await expect(inbox).not.toHaveCSS("background-color", inactiveBackground)
  await expect(delegated).toHaveCSS("background-color", inactiveBackground)
})
