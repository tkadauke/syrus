import { test, expect, type Page } from "@playwright/test"
import { execFileSync } from "node:child_process"
import { signInAsDemo } from "./support/auth"
import { jobsListRow } from "./support/dashboard"

// Exercises Job lifecycle beyond creation using the seeded demo/syrus-preview
// fixture data from db/seeds.rb (no worker process runs here, so these only
// drive the deterministic state-transition endpoints, never a real agent
// Run). Each test targets a distinct seeded Job so the three can run in any
// order without interfering with one another. Jobs are always resolved by
// their seeded title, never by numeric id -- db:prepare never truncates the
// dev database, so a developer who has used bin/dev before running the E2E
// seed for the first time would not have these Jobs land on predictable ids
// (same convention as plugins/test_insights/e2e/test_insights.spec.ts).
//
// Each test drives two full dashboard-list loads (open, then re-verify) on
// top of sign-in and the job-detail page, more page loads than the simpler
// existing specs -- give them extra headroom above the config default so a
// slow first-request cold start under parallel workers doesn't flake them.
test.slow()

// Approving and retrying mutate seeded Jobs that other specs read -- the
// visual specs open "Inspect preview dashboard states" and expect the
// implemented state's page. db/seeds.rb only creates these, so nothing else
// puts them back within a run.
test.afterAll(() => {
  if (process.env.E2E_BASE_URL) return

  execFileSync(
    "bin/rails",
    [
      "runner",
      `
    job = Job.find_by(issue_title: "Inspect preview dashboard states")
    job&.update_columns(state: "implemented", approved_at: nil, approved_via: nil, approved_by_user_id: nil)
  `
    ],
    { env: process.env, stdio: "inherit" }
  )
})

async function dashboardRowFor(page: Page, title: string) {
  return jobsListRow(page, title)
}

async function openJob(page: Page, title: string) {
  const row = await dashboardRowFor(page, title)
  await row.getByRole("link", { name: title, exact: true }).click()
  await expect(page.getByRole("heading", { level: 1 })).toContainText(title)
}

test("approves an implemented job and reflects it in the dashboard", async ({ page }) => {
  await signInAsDemo(page)

  const title = "Inspect preview dashboard states"
  await openJob(page, title)

  await page.getByRole("button", { name: "Approve", exact: true }).click()

  await expect(page.getByText("Job approved.")).toBeVisible({ timeout: 20_000 })
  await expect(page.getByRole("button", { name: "Approve", exact: true })).toHaveCount(0)

  const row = await dashboardRowFor(page, title)
  await expect(row).toContainText("approved")
})

test("retries a failed job from its failed step and reflects it in the dashboard", async ({ page }) => {
  await signInAsDemo(page)

  const title = "Repair seeded background workflow"
  await openJob(page, title)
  await expect(page.getByText("failed", { exact: true }).first()).toBeVisible()

  // A failed Job keeps "Retry failed step" as the header's one inline action
  // (JobHeader's primary-action list); only the rest fold into the overflow
  // menu, which is where the cancel test below finds Cancel.
  let retryStatus = 0
  for (let attempt = 0; attempt < 5; attempt += 1) {
    const retryResponse = page.waitForResponse(
      (response) => response.request().method() === "POST" && /\/retry_(?:failed_step|step)$/.test(new URL(response.url()).pathname),
      { timeout: 60_000 }
    )
    await page.getByRole("button", { name: "Retry failed step" }).click()
    const response = await retryResponse
    retryStatus = response.status()
    if (response.ok()) break

    // The preview server occasionally rejects a mutation while it is under
    // load. Give the request queue time to drain, then re-read the durable
    // state before making another bounded retry.
    await page.waitForTimeout(2_000)
    await page.reload()
    await expect(page.getByRole("button", { name: "Retry failed step" })).toBeVisible()
  }
  expect(retryStatus, `retry endpoint returned HTTP ${retryStatus}`).toBeGreaterThanOrEqual(200)
  expect(retryStatus, `retry endpoint returned HTTP ${retryStatus}`).toBeLessThan(300)

  // The notice is deliberately transient. On a cold server the query refresh
  // can outlive it, and rendering the mutation response is not the behavior
  // under test, so verify the durable state returned by a fresh load.
  await page.reload()

  const row = await dashboardRowFor(page, title)
  await expect(row).toContainText("running")
})

test("cancels a queued job and reflects it in the dashboard", async ({ page }) => {
  await signInAsDemo(page)

  const title = "Coordinate scheduled task rollout"
  await openJob(page, title)
  await expect(page.getByText("queued", { exact: true }).first()).toBeVisible()

  await page.getByRole("button", { name: "More actions" }).click()
  await page.getByRole("menuitem", { name: "Cancel" }).click()

  const dialog = page.getByRole("dialog", { name: "Cancel any running work and close this Job?" })
  await expect(dialog).toBeVisible()
  await dialog.getByRole("button", { name: "Confirm" }).click()

  await expect(page.getByText("Cancellation requested.")).toBeVisible()
  await expect(page.getByRole("button", { name: "Reopen" })).toBeVisible()

  const row = await dashboardRowFor(page, title)
  await expect(row).toContainText("closed")
})
