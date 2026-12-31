import { test, expect } from "@playwright/test"
import { execFileSync } from "node:child_process"
import { DEMO_USER, signIn, signInAsDemo } from "./support/auth"
import { jobsListRow, openJobsListFilteredByTitle } from "./support/dashboard"

test("dashboard shows the seeded epic", async ({ page }) => {
  await signInAsDemo(page)

  await page.goto("/dashboard/epics")

  await expect(page.getByRole("heading", { name: "Dashboard" })).toBeVisible()
  await expect(page.getByText("Preview the operator workflow")).toBeVisible()
})

// Extends the smoke check above with the three Dashboard sub-views (epics,
// jobs, workflows -- each its own route), the readiness panel, and the Jobs
// bulk-action affordances, all against the seeded demo/syrus-preview fixture
// data from db/seeds.rb. Multiple page loads per test -- same headroom
// convention as job-lifecycle.spec.ts and epic-management.spec.ts.
test.slow()

test("switches between the epics, jobs, and workflows dashboard sub-views", async ({ page }) => {
  await signInAsDemo(page)

  await page.goto("/dashboard/epics")
  await expect(page.getByRole("link", { name: "Preview the operator workflow" })).toBeVisible()

  // The Jobs sub-view opens in a smart folder that hides Jobs for being
  // closed or approved, and which folder that is depends on what another
  // spec last selected. Filter by a word both seeded titles share instead,
  // which shows them whatever state they are in.
  await openJobsListFilteredByTitle(page, "preview")
  await expect(page.getByRole("link", { name: "Inspect preview dashboard states", exact: true })).toBeVisible()
  await expect(page.getByRole("link", { name: "Document preview seed guidance", exact: true })).toBeVisible()

  // The "Workflows" sub-view has smart folders too ("Running", "Stuck", "Just
  // failed"), and which one is selected persists per user -- so, exactly like
  // the Jobs sub-view above, pick "All workflows" explicitly instead of
  // inheriting whatever another spec last left selected.
  await page.goto("/dashboard/workflows")
  await page.getByRole("link", { name: "All workflows" }).click()
  // Not `exact` here, unlike the Jobs sub-view above: these rows label their
  // link with the workflow slug followed by the Job title, so the accessible
  // name is "<slug> <title>" and an exact match on the title alone fails.
  await expect(page.getByRole("link", { name: "Inspect preview dashboard states" }).first()).toBeVisible()
  await expect(page.getByRole("link", { name: "Repair seeded background workflow" }).first()).toBeVisible()
})

test("shows the system readiness panel for a user who has not finished setup", async ({ page }) => {
  skipWhenRemote()
  // The demo user's own onboarding is deliberately marked complete by
  // `e2e:seed` (its Epic is force-landed) so its own dashboard renders
  // cleanly for the other specs -- which means its readiness always reads
  // "ok" and never shows this panel. Exercise it with a freshly created,
  // fully isolated user instead: one who has started an onboarding chat
  // (past the /onboarding redirect gate, see App.tsx) but has no landed
  // Epic and no credentials configured, so setup genuinely isn't finished.
  const { email, password } = createReadinessFixtureUser()

  await signIn(page, { email, password })
  await page.goto("/dashboard/jobs")

  // Assert a check scoped to this fixture user: it selects Codex and has no
  // Codex credentials, and no other spec can change that. The instance-wide
  // checks cannot be used here -- Worker/queue looks green whenever
  // admin-panel.spec.ts's fake worker row exists, and those files run in
  // parallel, so asserting it failed roughly half the time.
  const panel = page.getByRole("region", { name: "System readiness" })
  // The readiness checks make live calls (GitHub, providers) before the panel
  // renders; under a loaded full-suite run that took longer than the default
  // five seconds and failed the spec although the panel was correct.
  await expect(panel.getByRole("heading", { name: "System readiness needs attention" })).toBeVisible({ timeout: 30_000 })
  await expect(panel.getByRole("heading", { name: "Agent provider" })).toBeVisible()
  await expect(panel.getByText("Codex is selected but its credentials are missing.")).toBeVisible()

  await panel.getByRole("link", { name: "Open Operator Console" }).click()
  await expect(page).toHaveURL(/\/admin\/console/)
})

test("retries a failed job in bulk from the dashboard and reflects it in the dashboard", async ({ page }) => {
  skipWhenRemote()
  const title = `E2E bulk retry ${Date.now()}`
  const jobId = createFailedFixtureJob(title)

  await signInAsDemo(page)
  const row = await jobsListRow(page, title)
  await expect(row).toContainText("failed")

  await row.getByRole("checkbox", { name: `Select ${title}` }).check()
  await expect(page.getByText("1 selected")).toBeVisible()

  const retryResponsePromise = page.waitForResponse(
    (response) => response.url().includes("/api/v1/app/dashboard/jobs/bulk") && response.request().method() === "POST"
  )
  await page.getByRole("button", { name: "Retry", exact: true }).click()
  const retryResponse = await retryResponsePromise
  expect(retryResponse.ok()).toBe(true)
  expect(await retryResponse.json()).toMatchObject({ action: "retry", affected_job_ids: [jobId], skipped_job_ids: [] })

  await expect(row).toContainText("running")
})

function skipWhenRemote() {
  test.skip(!!process.env.E2E_BASE_URL, "Dashboard E2E creates local preview fixture data.")
}

// Creates a brand-new user who has started (but not finished) onboarding:
// an onboarding chat exists (past the App.tsx redirect gate) but no Epic has
// landed and no credentials are configured, so the dashboard's readiness
// panel has genuine failing checks to show.
function createReadinessFixtureUser(): { email: string; password: string } {
  if (process.env.E2E_BASE_URL) {
    throw new Error("The dashboard readiness E2E fixture can only be created against the local test database.")
  }

  const email = `e2e-readiness-${Date.now()}@syrus.local`
  const password = "password"

  execFileSync("bin/rails", ["runner", readinessFixtureUserScript(email, password)], {
    env: process.env,
    stdio: "inherit"
  })

  return { email, password }
}

function readinessFixtureUserScript(email: string, password: string): string {
  return `
    require "rspec/core"
    require Rails.root.join("spec/support/factories")
    user = Factories.user(
      email_address: ${JSON.stringify(email)},
      password: ${JSON.stringify(password)},
      name: "E2E Readiness",
      first_name: "E2E",
      last_name: "Readiness",
      global_role: "admin",
      agent_provider: "codex",
      chat_provider: "codex"
    )

    user.chat_sessions.create!(
      title: "Onboarding",
      mode: "planning",
      pinned: true,
      last_message_at: Time.current,
      onboarding: true
    )
  `
}

// Only clean up the target created by this test. Other workers may have
// their own bulk retries in progress.
let bulkRetryJobId: number | undefined
test.afterAll(() => {
  if (!bulkRetryJobId || process.env.E2E_BASE_URL) return

  execFileSync("bin/rails", ["runner", `
    Job.find_by(id: ${bulkRetryJobId})&.destroy!
  `], { env: process.env, stdio: "inherit" })
})

function createFailedFixtureJob(title: string) {
  if (process.env.E2E_BASE_URL) {
    throw new Error("The dashboard bulk-retry E2E fixture can only be created against the local test database.")
  }

  const output = execFileSync("bin/rails", ["runner", failedFixtureJobScript(title)], { env: process.env, encoding: "utf8" })
  bulkRetryJobId = Number(output.trim().split(/\r?\n/).at(-1))
  expect(bulkRetryJobId, "bulk retry fixture id").toBeGreaterThan(0)
  return bulkRetryJobId
}

function failedFixtureJobScript(title: string): string {
  return `
    require "rspec/core"
    require Rails.root.join("spec/support/factories")
    user = User.find_by!(email_address: ${JSON.stringify(DEMO_USER.email)})
    repository = Repository.find_by!(owner: "demo", name: "syrus-preview")

    job = Factories.job_with_run(
      issue_number: nil,
      repository: repository,
      kind: "direct",
      issue_title: ${JSON.stringify(title)},
      issue_body: "E2E fixture: a failed job for the dashboard bulk-retry test.",
      user: user,
      owner_user: user,
      state: "failed",
      agent_provider: "codex",
      credential_mode: "pat",
      priority: "medium",
      job_provider_setting: "default",
      stack_base: "auto",
      validity: "valid",
      triaging_reason: "classifier_pending",
      workflow_attrs: { state: "failed", started_at: 10.minutes.ago, finished_at: 5.minutes.ago, failure_reason: "grader_failed" },
      step_attrs: { kind: "prepare", state: "succeeded", iteration: 1, started_at: 10.minutes.ago, finished_at: 9.minutes.ago },
      run_attrs: { user: user, state: "succeeded", iteration: 1, started_at: 10.minutes.ago, finished_at: 9.minutes.ago }
    )

    prepare_step = job.runs.first.step
    implement_step = prepare_step.workflow.steps.create!(kind: "implement", position: 1, iteration: 1, state: "failed", started_at: 8.minutes.ago, finished_at: 5.minutes.ago)
    prepare_step.update!(next_step_id: implement_step.id)
    Factories.run(job: job, user: user, step: implement_step, agent_provider: "codex", state: "failed", iteration: 1, started_at: implement_step.started_at, finished_at: implement_step.finished_at, prompt: "E2E fixture retry target.")
    puts job.id
  `
}
