import { test, expect, type Page } from "@playwright/test"
import { execFileSync } from "node:child_process"
import { NON_ADMIN_USER, openAccountMenu, signIn, signInAsDemo, waitForSpaBoot } from "./support/auth"

test.slow()

type AdminPanelFixture = {
  processCommand: string
  processHost: string
  queueClass: string
  stuckKind: string
  stuckRunLabel: string
}

// This spec registers a SolidQueue worker process. Left behind, the system
// readiness check "No Solid Queue worker processes are registered" starts
// passing, and e2e/dashboard.spec.ts -- which asserts that panel for a user
// who has not finished setup -- fails depending on which file ran first.
let createdFixture: (AdminPanelFixture & { stuckDetail: string }) | null = null

test.afterAll(() => {
  if (!createdFixture) return

  runRailsScript(adminPanelCleanupScript(createdFixture))
  createdFixture = null
})

test("admin renders queue, stuck jobs, plugin registry, and process inventory", async ({ page }) => {
  skipWhenRemote()
  const fixture = createAdminPanelFixtures()

  await signInAsDemo(page)

  await openAdminNav(page, "Queue")
  // Page titles by level and exact name: admin pages' smart-folder rails have
  // group headings of their own ("Queues", "Processes") that a loose match
  // also resolves to.
  await expect(page.getByRole("heading", { level: 1, name: "Queue", exact: true })).toBeVisible()
  await expect(page.getByRole("navigation", { name: "Queue tabs" }).getByRole("link", { name: "Active" })).toBeVisible()
  await expect(page.getByRole("navigation", { name: "Admin queue smart folders" })).toBeVisible()
  await expect(page.getByRole("row").filter({ hasText: fixture.queueClass })).toContainText("runs")

  await openAdminNav(page, "Stuck")
  await expect(page.getByRole("heading", { level: 1, name: "Stuck Things", exact: true })).toBeVisible()
  const refreshStuck = page.getByRole("button", { name: "Refresh" })
  await expect(refreshStuck).toBeEnabled()
  await refreshStuck.click()
  const stuckRow = page.getByRole("row")
    .filter({ hasText: fixture.stuckRunLabel })
    .filter({ hasText: fixture.stuckKind })
  // "Auto repairable", not "Operator needed": the fixture's run is stale with
  // no live worker and is safely fail-able, so the reconciler can repair it on
  // its own. The detail says "no automatic retry path", which is a different
  // thing -- the work will not be retried, but failing the Run is automatic.
  await expect(stuckRow).toContainText("Auto repairable")
  await expect(stuckRow).toContainText(fixture.stuckKind)
  await expect(stuckRow).toContainText("without enough evidence of a live worker")

  await openAdminNav(page, "Plugins")
  await expect(page.getByRole("heading", { name: "Plugins", exact: true })).toBeVisible()
  const registry = page.getByRole("region", { name: "Registered plugins" })
  await expect(registry.getByRole("heading", { name: "Design Docs" })).toBeVisible()
  await expect(pluginCard(page, "Design Docs")).toContainText("Enabled")
  await expect(pluginCard(page, "Agent Insights")).toContainText("Disabled")

  await openAdminNav(page, "Processes")
  await expect(page.getByRole("heading", { level: 1, name: "Processes", exact: true })).toBeVisible()
  const processRow = page.getByRole("row").filter({ hasText: fixture.processCommand })
  await expect(processRow).toContainText("agent")
  await expect(processRow).toContainText(fixture.processHost)
  await expect(processRow).toContainText("running")
})

test("admin surfaces are hidden and inaccessible for a non-admin user", async ({ page }) => {
  await signIn(page, NON_ADMIN_USER)

  await openAccountMenu(page)
  await expect(page.getByRole("link", { name: "Admin", exact: true })).toHaveCount(0)

  for (const path of ["/admin/queue", "/admin/stuck", "/admin/plugins", "/admin/processes"]) {
    await page.goto(path)
    await waitForSpaBoot(page)
    await expect(page.getByText("Admin access required.")).toBeVisible()
    await expect(page.getByRole("navigation", { name: "Admin" })).toHaveCount(0)
  }
})

async function openAdminNav(page: Page, name: "Queue" | "Stuck" | "Plugins" | "Processes") {
  await page.goto("/admin")
  await page.getByRole("navigation", { name: "Admin" }).getByRole("link", { name, exact: true }).click()
}

function pluginCard(page: Page, heading: string) {
  return page.getByRole("article").filter({ has: page.getByRole("heading", { name: heading, exact: true }) })
}

function skipWhenRemote() {
  test.skip(!!process.env.E2E_BASE_URL, "Admin panel E2E creates local preview fixture data.")
}

function createAdminPanelFixtures(): AdminPanelFixture {
  if (process.env.E2E_BASE_URL) {
    throw new Error("The admin panel E2E fixtures can only be created against the local test database.")
  }

  const suffix = Date.now()
  const fixture = {
    processCommand: `codex exec e2e-admin-panel-${suffix}`,
    processHost: `e2e-admin-worker-${suffix}`,
    queueClass: `E2EAdminPanelJob${suffix}`,
    stuckDetail: `E2E stale run fixture ${suffix}`,
    stuckKind: "running_run_without_live_worker_evidence"
  }

  const output = runRailsScript(adminPanelFixtureScript(fixture))
  const metadata = JSON.parse(output.trim().split(/\r?\n/).at(-1) || "{}") as { stuckRunId: number }

  const created = { ...fixture, stuckRunLabel: `Run #${metadata.stuckRunId}` }
  createdFixture = created
  return created
}

function runRailsScript(script: string): string {
  return execFileSync("bin/rails", ["runner", script], {
    encoding: "utf8",
    env: {
      ...process.env,
      BUNDLE_PATH: `${process.cwd()}/vendor/bundle`,
      BUNDLE_APP_CONFIG: `${process.cwd()}/.bundle`
    },
    stdio: ["ignore", "pipe", "inherit"]
  })
}

function adminPanelCleanupScript(fixture: AdminPanelFixture & { stuckDetail: string }): string {
  return `
    SolidQueue::Process.where(hostname: ${JSON.stringify(fixture.processHost)}).find_each(&:destroy)
    SolidQueue::Job.where(class_name: ${JSON.stringify(fixture.queueClass)}).find_each(&:destroy)
    SpawnedProcess.where(hostname: ${JSON.stringify(fixture.processHost)}).find_each(&:destroy)
    Job.where(issue_title: ${JSON.stringify(fixture.stuckDetail)}).find_each(&:destroy)
  `
}

function adminPanelFixtureScript(fixture: Omit<AdminPanelFixture, "stuckRunLabel"> & { stuckDetail: string }): string {
  return `
    require "rspec/core"
    require Rails.root.join("spec/support/factories")
    user = User.find_by!(email_address: "demo@syrus.local")
    repository = Repository.find_by!(owner: "demo", name: "syrus-preview")

    process = SolidQueue::Process.create!(
      kind: "Worker",
      name: "e2e-admin-worker-${Date.now()}",
      hostname: ${JSON.stringify(fixture.processHost)},
      pid: 4242,
      last_heartbeat_at: Time.current,
      created_at: Time.current,
      metadata: { "queues" => "runs", "thread_pool_size" => 1 }
    )
    job = SolidQueue::Job.create!(
      class_name: ${JSON.stringify(fixture.queueClass)},
      queue_name: "runs",
      priority: 0,
      arguments: { "arguments" => [ "e2e-admin-panel" ] },
      created_at: Time.current,
      updated_at: Time.current
    )
    SolidQueue::ClaimedExecution.create!(job: job, process: process, created_at: Time.current)

    stale_job = Factories.job(
      issue_number: nil,
      user: user,
      owner_user: user,
      repository: repository,
      kind: "direct",
      issue_title: ${JSON.stringify(fixture.stuckDetail)},
      issue_body: "Created by e2e/admin-panel.spec.ts",
      priority: "medium",
      agent_provider: "codex",
      credential_mode: "app"
    )
    stale_run = stale_job.runs.first
    raise "expected stale fixture run" unless stale_run

    stale_workflow = stale_run.step.workflow
    stale_step = stale_run.step
    stale_workflow.start! if stale_workflow.may_start?
    stale_step.start! if stale_step.may_start?
    stale_run.start! if stale_run.may_start?
    # Backdate the real execution to simulate a worker that stopped reporting.
    stale_time = 10.minutes.ago
    stale_job.update_columns(started_at: stale_time, updated_at: stale_time)
    stale_workflow.update_columns(started_at: stale_time, updated_at: stale_time)
    stale_step.update_columns(started_at: stale_time, updated_at: stale_time)
    stale_run.update_columns(started_at: stale_time, last_heartbeat_at: stale_time, updated_at: stale_time)

    SpawnedProcess.create!(
      kind: "agent",
      command: ${JSON.stringify(fixture.processCommand)},
      hostname: ${JSON.stringify(fixture.processHost)},
      pid: 4243,
      started_at: 2.minutes.ago,
      last_chunk_at: Time.current
    )

    PluginRecord.find_by!(name: "design_docs").update!(enabled: true)
    PluginRecord.find_by!(name: "agent_insights").update!(enabled: false)

    puts JSON.generate({ stuckRunId: stale_run.id })
  `
}
