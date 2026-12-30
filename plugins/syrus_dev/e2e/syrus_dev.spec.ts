import { test, expect, type Locator, type Page } from "@playwright/test"
import { signInAsDemo } from "../../../e2e/support/auth"
import { waitForPluginEnabled } from "../../../e2e/support/plugins"
import { expectNativePluginSurface } from "../../../e2e/support/pluginNativeUi"

// The post-enable assertion below asks for 60s, which the default 30s *test*
// budget made unreachable -- the test died at 30s whatever the assertion said.
test.slow()

const PERFORMANCE_PATH = "/api/v1/app/admin/performance"
const REQUEST_PATH = "/api/v1/app/jobs/4430"
const REQUEST_ID = "request-4430"
const REQUEST_SQL = "SELECT `jobs`.* FROM `jobs` WHERE `jobs`.`state` = ?"
const PHASE_SQL = "SELECT `chat_messages`.* FROM `chat_messages` WHERE `chat_messages`.`chat_session_id` = ?"

// Genuine slow-request/slow-SQL telemetry is inherently nondeterministic (it
// depends on real wall-clock durations crossing a threshold), so this seeds a
// canned "request/run" the same shape PerformanceLogging emits -- a slow
// request event, its nested slow phase, and the SQL fingerprints both
// captured -- via route interception on the one listing endpoint. The SQL
// Explain endpoint underneath it has no such problem (it just runs a real
// EXPLAIN against whatever database is configured, no external service
// required), so that part of the flow is left unmocked and hits the real
// backend below.
function seededPerformancePayload() {
  return {
    enabled: true,
    current_revision: "e2e0000000000000",
    revision_scope: "current",
    filter: {
      and: [
        { field: "since", op: "is", value: "1h" },
        { field: "revision_scope", op: "is", value: "current" }
      ]
    },
    filter_schema: [
      { field: "app_revision", label: "SHA", bucket: "text", operators: ["is"] },
      { field: "since", label: "Since", bucket: "text", operators: ["is"] },
      { field: "until", label: "Until", bucket: "text", operators: ["is"] },
      {
        field: "revision_scope",
        label: "Revision scope",
        bucket: "enum",
        operators: ["is"],
        values: [
          { value: "current", label: "Current SHA" },
          { value: "all", label: "All SHAs" }
        ]
      }
    ],
    thresholds: {
      slow_request_ms: 1000,
      slow_job_ms: 5000,
      slow_sql_ms: 250,
      slow_phase_ms: 250,
      request_sql_count_threshold: 50,
      request_sql_duration_ms: 500,
      top_sql_fingerprint_limit: 8,
      max_sql_fingerprints_per_request: 25
    },
    storage: {
      kind: "performance_log_events",
      max_events: 2000,
      expires_in_seconds: 86400,
      buffered: 0,
      dropped: 0
    },
    baseline: {
      revision: null,
      comparisons: { slow_requests: [], slow_jobs: [], slow_phases: [], browser_traces: [], sql_fingerprints: [] }
    },
    summaries: {
      slow_requests: [
        {
          method: "GET",
          path: REQUEST_PATH,
          controller: "Api::V1::App::JobsController",
          action: "show",
          count: 3,
          total_duration_ms: 3600,
          average_duration_ms: 1200,
          max_duration_ms: 1400,
          average_sql_count: 62,
          average_sql_duration_ms: 540,
          last_seen_at: "2026-09-01T12:00:00Z"
        }
      ],
      slow_jobs: [
        {
          job_class: "PollAllPullRequestsJob",
          queue_name: "polling",
          count: 1,
          total_duration_ms: 6200,
          average_duration_ms: 6200,
          max_duration_ms: 6200,
          average_sql_count: 40,
          average_sql_duration_ms: 900,
          slow_sql_count: 1,
          last_seen_at: "2026-09-01T12:00:05Z",
          recent_active_job_id: "job-230",
          recent_trigger_reasons: ["duration"]
        }
      ],
      slow_phases: [
        {
          phase: "job_payload.dependencies",
          count: 1,
          total_duration_ms: 310,
          average_duration_ms: 310,
          max_duration_ms: 310,
          last_seen_at: "2026-09-01T12:00:01Z",
          recent_metadata: { job_id: 4430 }
        }
      ],
      browser_traces: [
        {
          name: "job_detail.route",
          path: "/jobs/4430",
          count: 1,
          total_duration_ms: 900,
          average_duration_ms: 900,
          max_duration_ms: 900,
          average_api_duration_ms: 700,
          max_api_duration_ms: 700,
          recent_api_request_ids: ["frontend-request-9"],
          last_seen_at: "2026-09-01T12:00:02Z",
          recent_metadata: {}
        }
      ],
      sql_fingerprints: [
        {
          fingerprint: "select_jobs_by_state",
          sample_sql: REQUEST_SQL,
          name: "Job Load",
          count: 50,
          total_duration_ms: 400,
          average_duration_ms: 8,
          max_duration_ms: 30
        }
      ]
    },
    events: [
      {
        event: "syrus.performance.slow_job",
        occurred_at: "2026-09-01T12:00:05Z",
        app_revision: "e2e0000000000000",
        duration_ms: 6200,
        job_class: "PollAllPullRequestsJob",
        active_job_id: "job-230",
        queue_name: "polling",
        sql_count: 40,
        sql_duration_ms: 900,
        trigger_reasons: ["duration"]
      },
      {
        event: "syrus.performance.slow_request",
        occurred_at: "2026-09-01T12:00:00Z",
        app_revision: "e2e0000000000000",
        request_id: REQUEST_ID,
        duration_ms: 1200,
        method: "GET",
        path: REQUEST_PATH,
        controller: "Api::V1::App::JobsController",
        action: "show",
        sql_count: 62,
        sql_duration_ms: 540,
        top_sql_fingerprints: [
          {
            fingerprint: "select_jobs_by_state",
            sample_sql: REQUEST_SQL,
            name: "Job Load",
            count: 20,
            total_duration_ms: 400,
            max_duration_ms: 30
          }
        ]
      },
      {
        event: "syrus.performance.slow_phase",
        occurred_at: "2026-09-01T12:00:01Z",
        app_revision: "e2e0000000000000",
        request_id: REQUEST_ID,
        duration_ms: 310,
        phase: "job_payload.dependencies",
        metadata: { job_id: 4430 },
        sql_count: 5,
        sql_duration_ms: 120,
        top_sql_fingerprints: [
          {
            fingerprint: "select_chat_messages_by_session",
            sample_sql: PHASE_SQL,
            name: "Message Load",
            count: 5,
            total_duration_ms: 120,
            max_duration_ms: 40
          }
        ]
      }
    ]
  }
}

// The page reads summaries from PERFORMANCE_PATH and, since summaries and raw
// events were split apart, the events behind a summary row from
// PERFORMANCE_EVENTS_PATH. Without the second mock the drill-down dialog asked
// the real (empty) server and showed no matching request.
const PERFORMANCE_EVENTS_PATH = `${PERFORMANCE_PATH}/events`
const EVENT_FILTERS = ["method", "path", "controller", "action", "name"] as const

async function mockPerformanceEvents(page: Page) {
  await page.route(
    (url) => url.pathname === PERFORMANCE_PATH,
    async (route) => {
      await route.fulfill({ json: seededPerformancePayload() })
    }
  )
  await page.route(
    (url) => url.pathname === PERFORMANCE_EVENTS_PATH,
    async (route) => {
      const params = new URL(route.request().url()).searchParams
      const eventName = params.get("event_name")
      const seeded = seededPerformancePayload().events as Array<Record<string, unknown>>
      const matched = seeded.filter(
        (event) =>
          (!eventName || event.event === eventName) &&
          EVENT_FILTERS.every((key) => !params.has(key) || event[key] === params.get(key))
      )
      // Like SyrusDev::PerformancePayload#events_json: the matched events plus
      // every event sharing their request id (the request's slow phases).
      const requestIds = new Set(matched.map((event) => event.request_id).filter(Boolean))
      const events = seeded.filter((event) => matched.includes(event) || requestIds.has(event.request_id))
      await route.fulfill({ json: { events, event_count: events.length } })
    }
  )
}

test.beforeEach(async ({ page }) => {
  await signInAsDemo(page)

  await page.goto("/admin/plugins")
  // By heading, not by any text in the card: a plugin's card lists the
  // plugins that depend on it ("Required by: tailscale, git_mirror"), so a
  // loose text match now resolves to two cards.
  const pluginCard = page
    .getByRole("region", { name: "Registered plugins" })
    .getByRole("article")
    .filter({ has: page.getByRole("heading", { name: "Syrus Dev", exact: true }) })
  await expect(pluginCard).toBeVisible()
  const enableButton = pluginCard.getByRole("button", { name: "Enable" })
  if (await enableButton.isVisible()) {
    await enableButton.click()
    // Enabling navigates to the plugin's own page (/admin/plugins/<name>); it
    // does not reload the list. So the card locator above cannot resolve any
    // more -- assert on the page we actually land on. `pluginCard` is not used
    // past this block.
    await waitForPluginEnabled(page, "syrus_dev")
  }
})

test("Syrus Dev Performance UI drills into a seeded request/run and runs a real SQL explain", async ({ page }) => {
  await mockPerformanceEvents(page)
  await page.goto("/admin/performance")
  await expect(page.getByRole("heading", { name: "Performance" })).toBeVisible()
  await expectNativePluginSurface(page, "Performance")

  // Overview tab surfaces the seeded request/run across every summary table.
  await expect(page.getByText(REQUEST_PATH, { exact: false }).first()).toBeVisible()
  await expect(page.getByText("PollAllPullRequestsJob")).toBeVisible()
  await expect(page.getByText("job_payload.dependencies")).toBeVisible()
  await expect(page.getByText("Job Load")).toBeVisible()
  await expectDataTableWithOverflow(page.getByRole("table").first())
  await expect(page.getByRole("columnheader", { name: "Request" }).first()).toBeVisible()

  // Requests tab: drill into the seeded request to see its phase + SQL breakdown.
  await page.getByRole("button", { name: "Requests", exact: true }).click()
  await expectDataTableWithOverflow(page.getByRole("table").first())
  await expect(page.getByRole("columnheader", { name: "Actions" })).toBeVisible()
  await page.getByRole("button", { name: "Details" }).click()
  const requestDialog = page.getByRole("dialog", { name: "Slow request SQL details" })
  await expect(requestDialog).toBeVisible()
  await expect(requestDialog.getByText(REQUEST_ID)).toBeVisible()
  await expect(requestDialog.getByText("Slow phases")).toBeVisible()
  await expect(requestDialog.getByText("job_payload.dependencies")).toBeVisible()
  await expect(requestDialog.getByText("Message Load")).toBeVisible()
  await expect(requestDialog.getByText("Job Load")).toBeVisible()

  // Explain the request-level SQL fingerprint. This hits the real backend --
  // there is no external dependency to fake here, unlike the MySQL/K8s
  // sibling plugins -- so it exercises the actual EXPLAIN QUERY PLAN path
  // against whichever database this preview is configured with.
  await requestDialog.getByRole("row", { name: /Job Load/ }).getByRole("button", { name: "Explain" }).click()
  const explainDialog = page.getByRole("dialog", { name: "SQL explain result" })
  await expect(explainDialog).toBeVisible()
  await expect(explainDialog.getByRole("button", { name: "Run EXPLAIN ANALYZE" })).toBeDisabled()

  await explainDialog.getByRole("button", { name: "Run EXPLAIN", exact: true }).click()
  await expect(explainDialog.getByText("Question-mark bind placeholders were substituted with NULL for EXPLAIN.")).toBeVisible()
  // EXPLAIN ANALYZE stays disabled after a real run too -- this repo's local/CI
  // preview database is SQLite, and the plugin only allows ANALYZE on MySQL.
  await expect(explainDialog.getByRole("button", { name: "Run EXPLAIN ANALYZE" })).toBeDisabled()

  await explainDialog.getByRole("button", { name: "SQL", exact: true }).click()
  await expect(explainDialog.getByText("SELECT `jobs`.* FROM `jobs` WHERE `jobs`.`state` = NULL")).toBeVisible()

  // Opening Explain closes the request drilldown modal underneath it (only one
  // modal renders at a time in AdminPerformance -- see openExplain's
  // setRequestDetail(null)), so closing Explain leaves no modal on screen at
  // all rather than reopening the request dialog.
  await explainDialog.getByRole("button", { name: "Close" }).click()
  await expect(page.getByRole("dialog")).toHaveCount(0)

  // Phases tab shows the same seeded phase outside of the request drilldown.
  await page.getByRole("button", { name: "Phases", exact: true }).click()
  await expect(page.getByRole("cell", { name: "job_payload.dependencies" })).toBeVisible()

  // SQL tab shows the seeded fingerprint and can explain it directly too.
  await page.getByRole("button", { name: "SQL", exact: true }).click()
  await expectDataTableWithOverflow(page.getByRole("table").first())
  await expect(page.getByText(REQUEST_SQL)).toBeVisible()
})

test("long phase metadata is clipped with an ellipsis and available in full on hover", async ({ page }) => {
  const metadata = { job_id: 4430, detail: "long metadata ".repeat(20) }
  await page.route((url) => url.pathname === PERFORMANCE_PATH, async (route) => {
    const payload = seededPerformancePayload()
    Object.assign(payload.summaries.slow_phases[0].recent_metadata, metadata)
    await route.fulfill({ json: payload })
  })
  await page.goto("/admin/performance")
  await page.getByRole("button", { name: "Phases", exact: true }).click()
  const value = page.getByTitle(JSON.stringify(metadata))
  await expect(value).toBeVisible()
  await expect(value).toHaveCSS("text-overflow", "ellipsis")
  await expect(value).toHaveCSS("overflow-x", "hidden")
  await expect.poll(() => value.evaluate((element) => element.scrollWidth > element.clientWidth)).toBe(true)
})

test("long operational log messages allow wrapping inside the log table", async ({ page }) => {
  const message = "unbroken".repeat(60)
  // The demo instance has no indexed repository, so expose the page alongside its seeded log response.
  const path = "/admin/operational_logs"
  await page.route("**/api/v1/app/admin/plugin_pages", async (route) => {
    const response = await route.fetch()
    const { pages } = await response.json()
    const logs = { id: "syrus_dev.operational_logs", label: "Operational Logs", path, paths: [path], component: "syrus_dev/AdminOperationalLogs" }
    await route.fulfill({ response, json: { pages: [...pages, logs] } })
  })
  await page.route((url) => url.pathname === "/api/v1/app/admin/operational_logs", (route) => route.fulfill({
    json: {
      enabled: true, filter_schema: [], retention_seconds: 21600, current_revision: "current", revision_scope: "current", filters: {},
      pagination: { page: 1, per_page: 50, has_next_page: false, has_previous_page: false },
      logs: [{ id: 1, occurred_at: "2026-09-01T12:00:00Z", level: "error", role: "worker", hostname: "worker-a", source: "spec", message }]
    }
  }))
  await page.goto(path)
  const log = page.getByRole("table").getByText(message)
  await expect(log).toBeVisible()
  await expect(log).toHaveCSS("overflow-wrap", /break-word|anywhere/)
})

test("Permission Model previews a whole-instance reset and repeated application converges", async ({ page }) => {
  let applications = 0
  await page.route("**/api/v1/app/admin/permission_factory_resets/preview", async (route) => {
    await route.fulfill({
      json: {
        scope_type: "instance",
        scope_id: null,
        default_version: "permissions-factory@v1",
        counts:
          applications === 0
            ? {
                rules: 3,
                leases: 2,
                authorized_invocations: 1,
                pending_requests: 1,
                resumptions: 1,
                profile_selections: 2,
                factory_rules_to_create: 4,
                factory_presets_to_create: 0
              }
            : {
                rules: 0,
                leases: 0,
                authorized_invocations: 0,
                pending_requests: 0,
                resumptions: 0,
                profile_selections: 0,
                factory_rules_to_create: 0,
                factory_presets_to_create: 0
              },
        confirmation_digest: `digest-${applications}`,
        retained_data: ["audit_history", "users", "repositories", "jobs", "workflows", "permission_reset_audits"],
        instance_confirmation: "RESET INSTANCE"
      }
    })
  })
  await page.route("**/api/v1/app/admin/permission_factory_resets", async (route) => {
    applications += 1
    await route.fulfill({
      json: {
        outcome: "succeeded",
        changed: applications === 1,
        counts: {},
        audit: { id: 100 + applications, completed_at: "2026-11-04T12:00:00Z", default_version: "permissions-factory@v1" }
      }
    })
  })

  await page.goto("/admin/permission_model")
  await expect(page.getByRole("heading", { name: "Permission Model" })).toBeVisible()
  await page.getByRole("combobox", { name: "Scope", exact: true }).selectOption("instance")
  await page.getByRole("button", { name: "Preview reset" }).click()
  await expect(page.getByLabel("Exact reset counts")).toContainText("Active rules to revoke3")
  await expect(page.getByText("Permission rule and lease audit history")).toBeVisible()

  const apply = page.getByRole("button", { name: "Apply factory reset" })
  await expect(apply).toBeDisabled()
  await page.getByLabel("Type RESET INSTANCE to enable the instance-wide reset").fill("RESET INSTANCE")
  await apply.click()
  await expect(page.getByRole("status")).toContainText("Factory reset completed. Audit record #101.")

  await page.getByRole("button", { name: "Preview reset" }).click()
  await expect(page.getByLabel("Exact reset counts")).toContainText("Active rules to revoke0")
  await page.getByLabel("Type RESET INSTANCE to enable the instance-wide reset").fill("RESET INSTANCE")
  await page.getByRole("button", { name: "Apply factory reset" }).click()
  await expect(page.getByRole("status")).toContainText("Factory defaults were already effective. Audit record #102.")
})

async function expectDataTableWithOverflow(table: Locator) {
  await expect(table).toBeVisible()
  await expect(table.locator("xpath=..")).toHaveAttribute("data-data-table-overflow-wrapper", "true")
  await expect(table.locator("xpath=..")).toHaveCSS("overflow-x", "auto")
}
