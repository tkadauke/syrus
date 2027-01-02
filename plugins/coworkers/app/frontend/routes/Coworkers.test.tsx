import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import CoworkersRoute from "./Coworkers"
import type { CoworkerActivityPayload, CoworkerEnvironmentPayload } from "../api/coworkers"

const grantCatalog = [
  "chat.message_owner",
  "chats.read_shared",
  "coworker.message",
  "coworker.spawn_chat",
  "syrus.spawn_chat",
  "schedule.manage_self",
  "workspace.files",
  "workspace.shell",
  "syrus.read_jobs",
  "syrus.propose_job"
].map((name) => ({
  name,
  label: name,
  description: name,
  maximum_policy: "auto" as const,
  tools: [],
  scopeable: false,
  default_enabled: true
}))

const summaryPayload = {
  accent_hexes: ["#E5484D"],
  syrus: {
    name: "Syrus",
    handle: "syrus",
    role_summary: "Engineer",
    state: "active",
    accent_hex: "#FBCFD3",
    avatar_key: null,
    avatar_url: null,
    built_in: true
  },
  coworkers: [
    {
      id: 7,
      name: "Maya",
      handle: "maya",
      role_summary: "Researcher",
      state: "active",
      accent_hex: "#E5484D",
      avatar_key: "comet",
      avatar_url: null,
      path: "/coworkers/7",
      weekly_spend_usd: 0.75
    }
  ],
  model_options: [
    {
      provider: "codex",
      provider_label: "Codex",
      models: [
        { id: "gpt-6.1-sol", label: "GPT-6.1 Sol" },
        { id: "gpt-6.1-terra", label: "GPT-6.1 Terra" }
      ]
    }
  ],
  grant_catalog: grantCatalog,
  provisioning_attempts: []
}

const detailPayload = {
  coworker: {
    ...summaryPayload.coworkers[0],
    chat_provider: "codex",
    chat_model: "gpt-6.1-sol",
    effective_model: "gpt-6.1-sol",
    workspace_repo: "https://github.com/acme/workspace.git",
    spend_usd: 1.25,
    chats: [{ id: 12, role: "main", title: "Maya", path: "/chats/12" }],
    available_chats: [{ id: 22, title: "Planning", rostered: false, implicit: false }],
    grants: [{ capability: "workspace.files", approval_policy: "auto", constraints: {} }],
    grant_catalog: grantCatalog,
    schedules: [
      {
        id: 31,
        name: "Morning briefing",
        prompt: "Prepare it",
        kind: "cron",
        state: "scheduled",
        schedule_input: "Every day at 9:00 AM",
        schedule_explanation: "Every day at 9:00 AM UTC",
        fire_at: null,
        next_fire_at: "2026-10-30T09:00:00Z",
        last_fired_at: null,
        after_run: "wake",
        latest_result: { occurred_at: null, target_date: null, outcome: "never_run", reason: null, job: null, job_needed: null }
      },
      {
        id: 32,
        name: "Completed one-shot",
        prompt: "Prepare it once",
        kind: "one_shot",
        state: "fired",
        schedule_input: null,
        schedule_explanation: null,
        fire_at: "2026-10-29T09:00:00Z",
        next_fire_at: null,
        last_fired_at: "2026-10-29T09:00:00Z",
        after_run: "quiet",
        latest_result: {
          occurred_at: "2026-10-29T09:00:00Z",
          target_date: null,
          outcome: "succeeded",
          reason: null,
          job: { id: 42, slug: "JOB-42", path: "/jobs/42" },
          job_needed: true
        }
      }
    ],
    message_traffic: {
      sent: 4,
      received: 7,
      window_days: 30,
      delivery_events: [{ status: "refused", receiver_handle: "rin", reason: "Three-hop limit reached", occurred_at: "2026-10-29T10:00:00Z" }]
    }
  }
}
// Generic test handlers serve the same fixture for the identity and tab endpoints.
Object.assign(detailPayload, detailPayload.coworker)

const activityPayload = {
  spend: { week_usd: 0.75, total_usd: 1.25 },
  jobs: [],
  side_chats: [],
  next_cursors: { jobs: null, side_chats: null },
  filtered: false,
  message_traffic: detailPayload.coworker.message_traffic
}

afterEach(() => vi.unstubAllGlobals())

function jsonResponse(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } })
}

function renderRoute(path: string) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  const view = render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[path]}>
        <Routes>
          <Route path="/coworkers" element={<CoworkersRoute />} />
          <Route path="/coworkers/new" element={<CoworkersRoute />} />
          <Route path="/coworkers/:id" element={<CoworkersRoute />} />
          <Route path="/coworkers/:id/edit" element={<CoworkersRoute />} />
          <Route path="/chats/:id" element={<div>Chat destination</div>} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  return { ...view, client }
}

function fill(label: string, value: string) {
  fireEvent.change(screen.getByLabelText(label), { target: { value } })
}

it("pins Syrus before custom coworkers and exposes creation", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => jsonResponse(summaryPayload))
  )
  renderRoute("/coworkers")
  const names = await screen.findAllByText(/Syrus|Maya/)
  expect(names.map((node) => node.textContent)).toEqual(["Syrus", "Maya"])
  expect(screen.getByRole("link", { name: /New coworker/i })).toHaveAttribute("href", "/coworkers/new")
})

it("shows overdue journaling with the durable failure reason", async () => {
  const payload = structuredClone(detailPayload)
  payload.coworker.schedules.push({
    id: 33,
    name: "Journaling",
    prompt: null,
    kind: "cron",
    state: "scheduled",
    schedule_input: "30 0 * * *",
    schedule_explanation: "Every day at 12:30 AM UTC",
    fire_at: null,
    next_fire_at: "2026-11-08T00:30:00Z",
    last_fired_at: null,
    after_run: "quiet",
    system_key: "journaling",
    last_journaled_on: "2026-11-05",
    last_system_result: "failed",
    last_system_result_reason: "RuntimeError: workspace locked",
    journaling_overdue: true,
    latest_result: {
      occurred_at: "2026-11-06T00:30:00Z",
      target_date: "2026-11-05",
      outcome: "failed",
      reason: "RuntimeError: workspace locked",
      job: { id: 43, slug: "JOB-43", path: "/jobs/43" },
      job_needed: true
    }
  } as never)
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => jsonResponse(payload))
  )

  renderRoute("/coworkers/7")

  fireEvent.click(await screen.findByRole("button", { name: "Schedule" }))
  expect(await screen.findByRole("status")).toHaveTextContent("Journaling overdue / failed: RuntimeError: workspace locked")
  expect(screen.getByRole("alert")).toHaveTextContent("Latest result: Failed")
  expect(screen.getByRole("alert")).toHaveTextContent("RuntimeError: workspace locked")
  expect(screen.getByRole("link", { name: "JOB-43" })).toHaveAttribute("href", "/jobs/43")
})

const environmentPayload = {
  feature_enabled: false,
  source: { repository: "https://github.com/acme/workspace.git", branch: "coworkers/maya", path: "environment/" },
  environment: {
    environment_id: 9,
    state: "candidate",
    current_source_revision: { id: 4, number: 2, digest: `sha256:${"a".repeat(64)}`, state: "candidate", captured_at: "2026-11-28T12:00:00Z" },
    build_status: { request_id: 8, state: "succeeded", attempts: 1 },
    candidate_revision: { id: 4, number: 2, digest: `sha256:${"a".repeat(64)}`, state: "candidate", captured_at: "2026-11-28T12:00:00Z" },
    candidate_verification_summary: { outcome: "succeeded", layer_count: 4 },
    active_digest: `sha256:${"b".repeat(64)}`,
    retained_rollback_digests: [],
    compatibility: { status: "compatible", current_runtime_abi: 3 },
    error_code: null,
    updated_at: "2026-11-28T12:00:00Z",
    publication_state: "awaiting_publication",
    main_chat_path: "/chats/12",
    verification_state: "candidate",
    current_base_digest: `sha256:${"c".repeat(64)}`,
    latest_safe_findings: { outcome: "succeeded", layer_count: 4 },
    revisions: [
      {
        id: 4,
        number: 2,
        state: "candidate",
        source_digest: `sha256:${"a".repeat(64)}`,
        image_digest: `sha256:${"b".repeat(64)}`,
        build_state: "succeeded",
        rollback_eligible: false,
        created_at: "2026-11-28T12:00:00Z"
      }
    ]
  }
}

it("shows environment source, distinct build and publication state, safe history, and recovery responsively", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      const path = String(input)
      if (path === "/api/v1/app/coworkers/7") return jsonResponse(detailPayload)
      if (path === "/api/v1/app/coworkers/7/environment") return jsonResponse(environmentPayload)
      throw new Error(`Unexpected fetch ${path}`)
    })
  )

  renderRoute("/coworkers/7?tab=environment")

  expect(await screen.findByRole("heading", { name: "Environment source" })).toBeInTheDocument()
  expect(screen.getByText("Custom environments are disabled")).toBeInTheDocument()
  expect(screen.getAllByRole("definition")).toContainEqual(expect.objectContaining({ textContent: "succeeded" }))
  expect(within(screen.getByRole("table")).getByRole("cell", { name: "succeeded" })).toBeVisible()
  expect(screen.getByText("Build succeeded; awaiting publication")).toBeInTheDocument()
  expect(screen.queryByText("Eligible for rollback")).not.toBeInTheDocument()
  expect(screen.getByRole("table").parentElement).toHaveAttribute("data-data-table-overflow-wrapper", "true")
  expect(screen.getByRole("table").parentElement).toHaveClass("w-full", "overflow-x-auto")
  expect(screen.getByRole("link", { name: "Open source files" })).toHaveAttribute("href", "/coworkers/7?tab=workspace&path_prefix=environment")
  expect(screen.getByRole("link", { name: "Open main chat" })).toHaveAttribute("href", "/chats/12")
})

it("shows the not-configured environment state", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      const path = String(input)
      if (path === "/api/v1/app/coworkers/7") return jsonResponse(detailPayload)
      if (path === "/api/v1/app/coworkers/7/environment") return jsonResponse({ ...environmentPayload, environment: null })
      throw new Error(`Unexpected fetch ${path}`)
    })
  )

  renderRoute("/coworkers/7?tab=environment")

  expect(
    await screen.findByText("No environment revision has been captured. Add an environment/ directory in the coworker workspace to begin.")
  ).toBeInTheDocument()
  expect(screen.getByText("No revisions have been retained.")).toBeInTheDocument()
})

it("shows restricted evidence to administrators and submits an audited action reason", async () => {
  const payload = structuredClone(environmentPayload) as CoworkerEnvironmentPayload
  if (!payload.environment) throw new Error("expected environment fixture")
  payload.environment.administrator = {
    evidence: { "4": { scanner_report: "restricted detail" } },
    actions: ["deny_coworker_environment_publication", "reconcile_coworker_environment"]
  }
  const requests: RequestInit[] = []
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const path = String(input)
      if (path === "/api/v1/app/coworkers/7") return jsonResponse(detailPayload)
      if (path === "/api/v1/app/coworkers/7/environment") return jsonResponse(payload)
      if (path === "/api/v1/app/coworkers/7/environment/actions") {
        requests.push(init || {})
        return jsonResponse({ ok: true, message: "done" })
      }
      throw new Error(`Unexpected fetch ${path}`)
    })
  )

  renderRoute("/coworkers/7?tab=environment")

  expect(await screen.findByRole("heading", { name: "Administrator controls" })).toBeInTheDocument()
  expect(screen.getByText(/restricted detail/)).toBeInTheDocument()
  const confirm = screen.getByRole("button", { name: "Confirm action" })
  expect(confirm).toBeDisabled()
  const reason = screen.getByRole("textbox", { name: "Concise audit reason" })
  expect(reason).toHaveAttribute("maxLength", "500")
  fireEvent.change(reason, { target: { value: "candidate violates policy" } })
  fireEvent.click(confirm)
  await waitFor(() => expect(requests).toHaveLength(1))
  expect(JSON.parse(String(requests[0].body))).toMatchObject({
    action_key: "deny_coworker_environment_publication",
    reason: "candidate violates policy",
    payload: { revision_id: 4 }
  })
})

it("shows an empty retained history for a configured environment", async () => {
  const payload = structuredClone(environmentPayload)
  payload.environment.revisions = []
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      const path = String(input)
      if (path === "/api/v1/app/coworkers/7") return jsonResponse(detailPayload)
      if (path === "/api/v1/app/coworkers/7/environment") return jsonResponse(payload)
      throw new Error(`Unexpected fetch ${path}`)
    })
  )

  renderRoute("/coworkers/7?tab=environment")

  expect(await screen.findByText("No revisions have been retained.")).toBeInTheDocument()
  expect(screen.getByRole("table")).toBeInTheDocument()
})

it("tests the remote and submits appearance, upload, grants, and About", async () => {
  const requests: Array<{ path: string; init?: RequestInit }> = []
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const path = String(input)
      requests.push({ path, init })
      if (path.endsWith("/test_remote")) return jsonResponse({ message: "Push access verified." })
      if (path === "/api/v1/app/coworkers" && init?.method === "POST")
        return jsonResponse({ coworker: detailPayload.coworker, redirect_to: "/coworkers/7" }, 201)
      if (path === "/api/v1/app/coworkers/7") return jsonResponse(detailPayload)
      return jsonResponse(summaryPayload)
    })
  )
  renderRoute("/coworkers/new")
  fill("Name", "Maya")
  fill("Handle", "maya")
  expect(await screen.findByRole("option", { name: "GPT-6.1 Sol" })).toBeInTheDocument()
  fireEvent.change(screen.getByRole("combobox", { name: "Model" }), { target: { value: "codex:gpt-6.1-sol" } })
  fill("Workspace remote", "https://github.com/acme/workspace")
  fireEvent.click(screen.getByRole("button", { name: "Test push access" }))
  expect(await screen.findByText("Push access verified")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("radio", { name: "Comet" }))
  expect(screen.queryByRole("button", { name: "Poppy" })).not.toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: /#0090FF/ }))
  fireEvent.click(screen.getByRole("button", { name: "Poppy" }))
  expect(screen.getByRole("dialog", { name: "Color" })).toBeInTheDocument()
  fireEvent.click(screen.getByRole("checkbox", { name: "workspace.shell" }))
  fill("About (optional)", "Research lead")
  const upload = new File(["avatar"], "maya.png", { type: "image/png" })
  const fileInput = document.querySelector<HTMLInputElement>('input[name="avatar"]')
  fireEvent.change(fileInput!, { target: { files: [upload] } })
  fireEvent.click(screen.getByRole("button", { name: "Create coworker" }))
  expect(await screen.findByRole("heading", { name: "Maya" })).toBeInTheDocument()
  const request = requests.find(({ path, init }) => path === "/api/v1/app/coworkers" && init?.method === "POST")
  const form = request?.init?.body as FormData
  expect(form.get("accent_hex")).toBe("#E5484D")
  expect(form.get("chat_provider")).toBe("codex")
  expect(form.get("chat_model")).toBe("gpt-6.1-sol")
  expect(form.get("avatar_key")).toBe("comet")
  expect(form.get("avatar")).toBeInstanceOf(File)
  expect(form.getAll("grants[]")).not.toContain("workspace.shell")
  expect(form.get("about")).toBe("Research lead")
})

it("selects and submits a scope when creating a scoped grant", async () => {
  const scopedGrant = {
    name: "database.read",
    label: "Database",
    description: "Read a database",
    maximum_policy: "confirm" as const,
    tools: ["read_database"],
    scopeable: true,
    scope_options: [
      { value: 11, label: "Primary" },
      { value: 22, label: "Reporting" }
    ],
    default_enabled: false
  }
  const requests: Array<{ path: string; init?: RequestInit }> = []
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const path = String(input)
      requests.push({ path, init })
      if (path === "/api/v1/app/coworkers" && init?.method === "POST")
        return jsonResponse({ coworker: detailPayload.coworker, redirect_to: "/coworkers/7" }, 201)
      if (path === "/api/v1/app/coworkers/7") return jsonResponse(detailPayload)
      return jsonResponse({ ...summaryPayload, grant_catalog: [...grantCatalog, scopedGrant] })
    })
  )
  renderRoute("/coworkers/new")
  fill("Name", "Maya")
  fill("Handle", "maya")
  fill("Workspace remote", "https://github.com/acme/workspace")
  fireEvent.click(await screen.findByRole("checkbox", { name: "Database" }))
  fireEvent.change(screen.getByRole("combobox", { name: "Scope for Database" }), { target: { value: "22" } })
  fireEvent.click(screen.getByRole("button", { name: "Create coworker" }))
  await screen.findByRole("heading", { name: "Maya" })

  const form = requests.find(({ path, init }) => path === "/api/v1/app/coworkers" && init?.method === "POST")?.init?.body as FormData
  expect(form.get("grant_scopes[database.read]")).toBe("22")
})

it("shows remote-test and creation errors without navigating", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      const message = String(input).endsWith("/test_remote") ? "Push denied" : "Handle is unavailable"
      return jsonResponse({ error: { message } }, 422)
    })
  )
  renderRoute("/coworkers/new")
  fill("Name", "Maya")
  fill("Handle", "maya")
  fill("Workspace remote", "https://github.com/acme/workspace")
  fireEvent.click(screen.getByRole("button", { name: "Test push access" }))
  expect(await screen.findByText("Push denied")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Create coworker" }))
  expect(await screen.findByText("Handle is unavailable")).toBeInTheDocument()
  expect(screen.getByRole("heading", { name: "New coworker" })).toBeInTheDocument()
})

it("shows sent and received message traffic on the Activity tab", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      const path = String(input)
      if (path.endsWith("/activity")) return jsonResponse(activityPayload)
      if (path.endsWith("/chats")) {
        return jsonResponse({ chats: detailPayload.coworker.chats, available_chats: detailPayload.coworker.available_chats })
      }
      return jsonResponse(detailPayload)
    })
  )
  renderRoute("/coworkers/7")

  fireEvent.click(await screen.findByRole("button", { name: "Activity" }))

  expect(await screen.findByRole("heading", { name: "Message traffic" })).toBeInTheDocument()
  expect(screen.getByRole("heading", { name: "Delivery issues" })).toBeInTheDocument()
  expect(screen.getByText("$1.25")).toBeInTheDocument()
  expect(screen.getByText("Shown for visibility; not capped.")).toBeInTheDocument()
  expect(screen.getByText("Message to @rin refused")).toBeInTheDocument()
  expect(screen.getByText("Three-hop limit reached")).toBeInTheDocument()
  expect(screen.getByText("Last 30 days")).toBeInTheDocument()
  expect(screen.getByText("4")).toBeInTheDocument()
  expect(screen.getByText("7")).toBeInTheDocument()
})

it("loads older activity through the returned cursors", { timeout: 20_000 }, async () => {
  const fetchSpy = vi.fn(async (input: RequestInfo | URL) => {
    const path = String(input)
    if (path === "/api/v1/app/coworkers/7") return jsonResponse(detailPayload)
    if (path.endsWith("/chats")) {
      return jsonResponse({ chats: detailPayload.coworker.chats, available_chats: detailPayload.coworker.available_chats })
    }
    const cursor = new URL(path, "http://localhost").searchParams.get("jobs_cursor")
    if (cursor === "NTE") {
      return jsonResponse({
        ...activityPayload,
        jobs: [activityJob(26)],
        next_cursors: { jobs: "MjY", side_chats: null }
      })
    }
    if (cursor === "MjY") {
      return jsonResponse({
        ...activityPayload,
        jobs: [activityJob(1)]
      })
    }
    return jsonResponse({
      ...activityPayload,
      jobs: [activityJob(51)],
      next_cursors: { jobs: "NTE", side_chats: null }
    })
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7")

  fireEvent.click(await screen.findByRole("button", { name: "Activity" }))
  fireEvent.click(await screen.findByRole("button", { name: "Load more" }))

  expect(await screen.findByRole("link", { name: /^JOB-26\b/ }, { timeout: 10_000 })).toBeInTheDocument()
  await waitFor(() => expect(screen.getByRole("button", { name: "Load more" })).toBeEnabled())
  fireEvent.click(screen.getByRole("button", { name: "Load more" }))

  expect(await screen.findByRole("link", { name: /^JOB-1\b/ }, { timeout: 10_000 })).toBeInTheDocument()
  expect(screen.getByRole("link", { name: /^JOB-51\b/ })).toBeInTheDocument()
  expect(screen.queryByRole("button", { name: "Load more" })).not.toBeInTheDocument()
})

it("renders Job-centered activity with linked attempts and a bounded failure reason", async () => {
  const job = activityJob(42)
  job.state = "failed"
  job.outcome_reason = "The source service was unavailable"
  job.tool_calls_count = 3
  job.cost_usd = 1.5
  job.attempts = [
    {
      id: 9,
      slug: "WF-9",
      path: "/jobs/42?tab=workflows#workflow-9",
      state: "failed",
      started_at: "2026-10-29T10:00:00Z",
      finished_at: "2026-10-29T10:01:00Z",
      duration_seconds: 60,
      failure_reason: "The source service was unavailable",
      tool_calls_count: 3,
      cost_usd: 1.5,
      runs: [
        {
          id: 11,
          slug: "RUN-11",
          path: "/jobs/42?tab=workflows#workflow-9",
          state: "failed",
          started_at: null,
          finished_at: null,
          duration_seconds: 60,
          tool_calls_count: 3,
          cost_usd: 1.5
        }
      ]
    }
  ]
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) =>
      String(input).endsWith("/activity") ? jsonResponse({ ...activityPayload, jobs: [job] }) : jsonResponse(detailPayload)
    )
  )
  renderRoute("/coworkers/7")

  fireEvent.click(await screen.findByRole("button", { name: "Activity" }))

  const jobLinks = await screen.findAllByRole("link", { name: /JOB-42.*Prepare the report/ })
  expect(jobLinks.some((link) => link.getAttribute("href") === "/jobs/42")).toBe(true)
  expect(screen.getByText("Prepare the report.")).toBeInTheDocument()
  expect(screen.getAllByText(/3 tool calls.*\$1.50/).length).toBeGreaterThan(0)
  expect(screen.getAllByText(/The source service was unavailable/).length).toBeGreaterThan(0)
  fireEvent.click(screen.getByText("1 attempt"))
  expect(screen.getByRole("link", { name: "WF-9" })).toBeInTheDocument()
  const runLink = screen.getByRole("link", { name: "RUN-11" })
  expect(runLink).toBeInTheDocument()
  const attempt = screen.getAllByRole("listitem").find((item) => item.contains(runLink) && item.textContent?.startsWith("RUN-11"))
  expect(attempt).toHaveTextContent("RUN-11 · failed · 1m 0s · 3 tool calls · $1.50")
})

function activityJob(id: number): CoworkerActivityPayload["jobs"][number] {
  return {
    id,
    slug: `JOB-${id}`,
    title: "Prepare the report",
    goal_summary: "Prepare the report.",
    path: `/jobs/${id}`,
    state: "succeeded",
    source: "coworker_run",
    schedule_name: null,
    created_at: "2026-10-29T10:00:00Z",
    started_at: "2026-10-29T10:00:00Z",
    finished_at: "2026-10-29T10:01:00Z",
    duration_seconds: 60,
    tool_calls_count: 0,
    cost_usd: 0,
    outcome_reason: null,
    attempts: []
  }
}

it("keeps metadata in Edit, renders capabilities, and creates side chats", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      if (String(input).endsWith("/chats") && init?.method === "POST") return jsonResponse({ chat_path: "/chats/44" }, 201)
      return jsonResponse(detailPayload)
    })
  )
  const { client } = renderRoute("/coworkers/7")
  const invalidateQueries = vi.spyOn(client, "invalidateQueries")
  expect(await screen.findByRole("heading", { name: "Maya" })).toBeInTheDocument()
  expect(screen.getByRole("link", { name: "Main chat" })).toHaveAttribute("href", "/chats/12")
  expect(screen.getByRole("link", { name: "Edit" })).toHaveAttribute("href", "/coworkers/7/edit")
  expect(screen.queryByRole("button", { name: "Profile" })).not.toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Capabilities" }))
  expect(await screen.findByText("This coworker can read and edit workspace files.")).toBeInTheDocument()
  expect(screen.queryByRole("heading", { name: "Permission cutover report" })).not.toBeInTheDocument()
  expect(screen.getByText("Gmail")).toBeInTheDocument()
  expect(screen.getAllByText("Coming later")).toHaveLength(2)
  fireEvent.click(screen.getByRole("button", { name: "Chat" }))
  fireEvent.click(screen.getByRole("button", { name: "New side chat" }))
  expect(await screen.findByText("Chat destination")).toBeInTheDocument()
  expect(invalidateQueries).toHaveBeenCalledWith({ queryKey: ["coworkers", "7", "chats"] })
  expect(invalidateQueries).toHaveBeenCalledWith({ queryKey: ["coworkers", "7", "conversation-index"] })
  expect(invalidateQueries).toHaveBeenCalledWith({ queryKey: ["chats"] })
})

it("renders the pinned conversation index and keeps sorting in the URL", async () => {
  const fetchSpy = vi.fn(async (input: RequestInfo | URL) => {
    const path = String(input)
    if (path.includes("conversation_index")) {
      return jsonResponse({
        main_chat: {
          id: 12,
          title: "Maya",
          path: "/chats/12",
          main: true,
          preview: "Main thread",
          last_activity_at: "2026-11-18T10:00:00Z",
          created_at: "2026-11-01T10:00:00Z",
          archived: false,
          unread: false,
          active_work: false,
          title_match: false,
          match_count: 0,
          match: null
        },
        side_chats: [
          {
            id: 44,
            title: "Release research",
            path: "/chats/44",
            main: false,
            preview: "Compare the release notes",
            last_activity_at: "2026-11-18T11:00:00Z",
            created_at: "2026-11-17T10:00:00Z",
            archived: false,
            unread: true,
            active_work: true,
            title_match: false,
            match_count: 2,
            match: { message_id: 91, snippet: "Compare the <mark>release</mark> notes" }
          }
        ],
        result_count: 1,
        result_count_exact: false,
        next_cursor: null,
        filter: { and: [] },
        filter_schema: [{ field: "search", label: "Search", bucket: "text", operators: ["contains"], values: [], free_text_search: true }],
        sort: path.includes("sort=title") ? "title" : "last_activity"
      })
    }
    if (path.endsWith("/chats")) return jsonResponse({ chats: detailPayload.coworker.chats, available_chats: detailPayload.coworker.available_chats })
    return jsonResponse(detailPayload)
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7?tab=chat")

  expect(await screen.findByRole("link", { name: /Release research/ })).toHaveAttribute("href", "/chats/44#message-91")
  expect(screen.getByText("Unread")).toBeInTheDocument()
  expect(screen.getByText("Active work")).toBeInTheDocument()
  expect(screen.getByText("2 matches")).toBeInTheDocument()
  expect(screen.getByText("First 1 matching side chats")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: /Add filter/ })).toBeInTheDocument()
  expect(screen.getByText("release", { selector: "mark" })).toBeInTheDocument()
  expect(screen.getByLabelText("Actions for Release research")).toBeInTheDocument()

  const sort = screen.getByRole("combobox", { name: "Sort" })
  expect(sort).toHaveClass("mt-1", "max-w-full", "sm:ml-2", "sm:mt-0")
  expect(sort.parentElement).toHaveClass("w-full", "sm:w-auto")
  expect(sort.parentElement?.parentElement).toHaveClass("flex-col", "items-stretch", "sm:flex-row", "sm:items-end")

  fireEvent.change(sort, { target: { value: "title" } })
  await waitFor(() => expect(fetchSpy.mock.calls.some(([input]) => String(input).includes("conversation_index?sort=title"))).toBe(true))
})

it("prevents duplicate side-chat submissions and shows API failures", async () => {
  let rejectRequest!: (reason: Error) => void
  const sideChatRequest = new Promise<Response>((_resolve, reject) => {
    rejectRequest = reject
  })
  const fetchSpy = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    if (String(input).endsWith("/chats") && init?.method === "POST") return sideChatRequest
    return jsonResponse(detailPayload)
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7")

  const button = await screen.findByRole("button", { name: "New side chat" })
  fireEvent.click(button)
  expect(await screen.findByRole("button", { name: "Creating side chat…" })).toBeDisabled()
  fireEvent.click(button)
  expect(fetchSpy.mock.calls.filter(([input, init]) => String(input).endsWith("/chats") && init?.method === "POST")).toHaveLength(1)
  rejectRequest(new Error("Side chat unavailable"))
  expect(await screen.findByText("Side chat unavailable")).toBeInTheDocument()
})

it("edits ordinary profile fields while keeping the workspace remote read-only", async () => {
  const fetchSpy = vi.fn(async (_input: RequestInfo | URL, init?: RequestInit) => jsonResponse(detailPayload, init?.method === "PATCH" ? 200 : 200))
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7/edit")

  expect(await screen.findByRole("heading", { name: "Edit coworker" })).toBeInTheDocument()
  expect(screen.getByDisplayValue("https://github.com/acme/workspace.git")).toBeDisabled()
  fireEvent.change(screen.getByRole("textbox", { name: "Name" }), { target: { value: "Maya Updated" } })
  fireEvent.click(screen.getByRole("button", { name: "Save changes" }))
  await waitFor(() => expect(fetchSpy.mock.calls.some(([, init]) => init?.method === "PATCH" && String(init.body).includes("Maya Updated"))).toBe(true))
})

it("confirms grant escalation and refreshes the live tool surface", async () => {
  const confirm = vi.fn(() => true)
  vi.stubGlobal("confirm", confirm)
  let updated = false
  const fetchSpy = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    if (init?.method === "PATCH") updated = true
    if (updated && String(input).endsWith("/capabilities")) {
      return jsonResponse({ grants: [...detailPayload.coworker.grants, { capability: "workspace.shell", approval_policy: "confirm", constraints: {} }] })
    }
    return jsonResponse(detailPayload)
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  fireEvent.click(screen.getByRole("button", { name: "Capabilities" }))
  const policy = await screen.findByRole("combobox", { name: "Approval policy for workspace.shell" })
  expect(policy).toHaveValue("off")
  fireEvent.change(policy, { target: { value: "confirm" } })

  expect(confirm).toHaveBeenCalledOnce()
  await waitFor(() =>
    expect(fetchSpy).toHaveBeenCalledWith(
      "/api/v1/app/coworkers/7/grants",
      expect.objectContaining({ method: "PATCH", body: expect.stringContaining('"confirmed":true') })
    )
  )
  await waitFor(() => expect(screen.getByRole("combobox", { name: "Approval policy for workspace.shell" })).toHaveValue("confirm"))
})

it("preserves a scoped grant when changing its policy and allows disabling it", async () => {
  const descriptor = {
    name: "database.read",
    label: "Database",
    description: "Read a database",
    maximum_policy: "confirm" as const,
    tools: ["read_database"],
    scopeable: true,
    scope_options: [
      { value: 11, label: "Primary" },
      { value: 22, label: "Reporting" }
    ],
    default_enabled: false
  }
  const payload = {
    coworker: {
      ...detailPayload.coworker,
      grants: [{ capability: "database.read", approval_policy: "confirm", constraints: {}, scope: 22 }],
      grant_catalog: [...grantCatalog, descriptor]
    }
  }
  const requestBodies: Record<string, unknown>[] = []
  vi.stubGlobal(
    "fetch",
    vi.fn(async (_input: RequestInfo | URL, init?: RequestInit) => {
      if (init?.method === "PATCH") requestBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>)
      return jsonResponse(payload)
    })
  )

  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  fireEvent.click(screen.getByRole("button", { name: "Capabilities" }))
  expect(await screen.findByRole("combobox", { name: "Scope for Database" })).toHaveValue("22")
  expect(screen.getByText("Unlocks: read_database")).toBeInTheDocument()

  fireEvent.change(screen.getByRole("combobox", { name: "Approval policy for database.read" }), { target: { value: "queue" } })
  await waitFor(() => expect(requestBodies).toContainEqual(expect.objectContaining({ capability: "database.read", approval_policy: "queue", scope: 22 })))

  fireEvent.change(screen.getByRole("combobox", { name: "Approval policy for database.read" }), { target: { value: "off" } })
  await waitFor(() => expect(requestBodies).toContainEqual(expect.objectContaining({ capability: "database.read", approval_policy: "off", scope: 22 })))
})

it("offers every policy for a database grant without a worker-confinement warning", async () => {
  const descriptor = {
    name: "database.read",
    label: "Database",
    description: "Read a database",
    maximum_policy: "confirm" as const,
    tools: ["read_database"],
    scopeable: false,
    default_enabled: false
  }
  const payload = {
    coworker: {
      ...detailPayload.coworker,
      grants: [{ capability: "database.read", approval_policy: "confirm" as const, scope: null }],
      grant_catalog: [...grantCatalog, descriptor]
    }
  }
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => jsonResponse(payload))
  )

  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  fireEvent.click(screen.getByRole("button", { name: "Capabilities" }))

  const policy = await screen.findByRole("combobox", { name: "Approval policy for database.read" })
  expect(within(policy).getByRole("option", { name: "Confirm" })).toBeEnabled()
  expect(within(policy).getByRole("option", { name: "Queue" })).toBeEnabled()
  expect(screen.queryByText(/confined coworker execution/)).not.toBeInTheDocument()
})

it("sends the displayed default scope when enabling a scoped grant", async () => {
  const descriptor = {
    name: "database.read",
    label: "Database",
    description: "Read a database",
    maximum_policy: "confirm" as const,
    tools: ["read_database"],
    scopeable: true,
    scope_options: [
      { value: 11, label: "Primary" },
      { value: 22, label: "Reporting" }
    ],
    default_enabled: false
  }
  const payload = { coworker: { ...detailPayload.coworker, grants: [], grant_catalog: [...grantCatalog, descriptor] } }
  const requestBodies: Record<string, unknown>[] = []
  vi.stubGlobal(
    "confirm",
    vi.fn(() => true)
  )
  vi.stubGlobal(
    "fetch",
    vi.fn(async (_input: RequestInfo | URL, init?: RequestInit) => {
      if (init?.method === "PATCH") requestBodies.push(JSON.parse(String(init.body)) as Record<string, unknown>)
      return jsonResponse(payload)
    })
  )

  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  fireEvent.click(screen.getByRole("button", { name: "Capabilities" }))
  expect(await screen.findByRole("combobox", { name: "Scope for Database" })).toHaveValue("11")

  fireEvent.change(screen.getByRole("combobox", { name: "Approval policy for database.read" }), { target: { value: "confirm" } })

  await waitFor(() =>
    expect(requestBodies).toContainEqual(
      expect.objectContaining({
        capability: "database.read",
        approval_policy: "confirm",
        confirmed: true,
        scope: 11
      })
    )
  )
})

it("confirms before removing a protected workspace path", async () => {
  const payload = {
    coworker: {
      ...detailPayload.coworker,
      grants: [{ capability: "workspace.files", approval_policy: "confirm", constraints: { confirm_paths: ["SOUL.md", "AGENTS.md"] } }]
    }
  }
  const confirm = vi.fn(() => true)
  vi.stubGlobal("confirm", confirm)
  const fetchSpy = vi.fn(async (_input: RequestInfo | URL, init?: RequestInit) => {
    if (init?.method === "PATCH") return jsonResponse(payload)
    return jsonResponse(payload)
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  fireEvent.click(screen.getByRole("button", { name: "Capabilities" }))
  fireEvent.change(await screen.findByPlaceholderText("SOUL.md, AGENTS.md"), { target: { value: "SOUL.md" } })
  fireEvent.click(screen.getByRole("button", { name: "Save constraints" }))

  expect(confirm).toHaveBeenCalledOnce()
  await waitFor(() =>
    expect(fetchSpy).toHaveBeenCalledWith(
      "/api/v1/app/coworkers/7/grants",
      expect.objectContaining({ method: "PATCH", body: expect.stringContaining('"confirmed":true') })
    )
  )
})

it("surfaces and saves per-run and per-day Syrus chat spawn limits", async () => {
  const payload = {
    coworker: {
      ...detailPayload.coworker,
      grants: [
        {
          capability: "syrus.spawn_chat",
          approval_policy: "confirm",
          constraints: { max_spawns_per_run: 2, max_spawns_per_day: 8 },
          scope: [11]
        }
      ]
    }
  }
  const fetchSpy = vi.fn(async (_input: RequestInfo | URL, init?: RequestInit) => {
    if (init?.method === "PATCH") return jsonResponse(payload)
    return jsonResponse(payload)
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  fireEvent.click(screen.getByRole("button", { name: "Capabilities" }))

  const runInput = (await screen.findAllByRole("spinbutton", { name: "Maximum per run" })).find((input) => input.getAttribute("value") === "2")
  const dayInput = screen.getAllByRole("spinbutton", { name: "Maximum per day" }).find((input) => input.getAttribute("value") === "8")
  const save = screen.getAllByRole("button", { name: "Save spawn limits" }).find((button) => !button.hasAttribute("disabled"))
  expect(runInput).toBeDefined()
  expect(dayInput).toBeDefined()
  expect(save).toBeDefined()
  fireEvent.change(runInput!, { target: { value: "1" } })
  fireEvent.change(dayInput!, { target: { value: "6" } })
  fireEvent.click(save!)

  await waitFor(() =>
    expect(fetchSpy).toHaveBeenCalledWith(
      "/api/v1/app/coworkers/7/grants",
      expect.objectContaining({
        method: "PATCH",
        body: expect.stringContaining('"max_spawns_per_run":1,"max_spawns_per_day":6')
      })
    )
  )
})

it("surfaces and saves Job autonomy budgets and the sensitive-change carve-out", async () => {
  const payload = {
    coworker: {
      ...detailPayload.coworker,
      grants: [
        {
          capability: "coworker.jobs.approve",
          approval_policy: "auto",
          constraints: {
            max_open_jobs: 2,
            max_self_approvals_per_day: 4,
            max_feedback_rounds_per_job: 3,
            allow_sensitive_changes: false,
            mode: "shadow"
          },
          scope: [11]
        }
      ],
      job_autonomy_comparison: {
        actions: { approve_job: { shadow_decisions: 3, paired: 2, agreed: 1, disagreed: 1, agreement_rate: 0.5 } },
        disagreements: [
          { id: 9, action: "approve_job", job_id: 44, predicted_decision: "act", operator_decision: "abstain", created_at: "2026-11-28T10:00:00Z" }
        ]
      },
      grant_catalog: [
        ...detailPayload.coworker.grant_catalog,
        {
          name: "coworker.jobs.approve",
          label: "Approve own Jobs",
          description: "Approve Jobs",
          default_policy: "confirm",
          maximum_policy: "auto",
          tools: ["approve_job"],
          scopeable: true,
          scope_options: [{ value: 11, label: "widgets" }],
          default_enabled: false
        }
      ]
    }
  }
  const confirm = vi.fn(() => true)
  vi.stubGlobal("confirm", confirm)
  const fetchSpy = vi.fn(async () => jsonResponse(payload))
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  fireEvent.click(screen.getByRole("button", { name: "Capabilities" }))

  fireEvent.change(await screen.findByRole("spinbutton", { name: "Maximum self-approvals per day" }), { target: { value: "5" } })
  expect(screen.getByText("1 of 2 agreed (50%)")).toBeInTheDocument()
  expect(screen.getByText(/Approve on Job 44/)).toBeInTheDocument()
  fireEvent.change(screen.getByRole("combobox", { name: "Autonomy mode" }), { target: { value: "enabled" } })
  fireEvent.click(screen.getByRole("checkbox", { name: "Allow self-approval of sensitive changes" }))
  fireEvent.click(screen.getByRole("button", { name: "Save autonomy limits" }))

  expect(confirm).toHaveBeenCalledOnce()
  await waitFor(() =>
    expect(fetchSpy).toHaveBeenCalledWith(
      "/api/v1/app/coworkers/7/grants",
      expect.objectContaining({
        method: "PATCH",
        body: expect.stringContaining('"allow_sensitive_changes":true')
      })
    )
  )
})

it("shows pending approvals with the originating run and tool input and allows rejection", async () => {
  const invalidateQueries = vi.spyOn(QueryClient.prototype, "invalidateQueries")
  const fetchSpy = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    const path = String(input)
    if (path.endsWith("/approvals") && !init?.method) {
      return jsonResponse({
        approvals: [
          {
            id: 91,
            tool_name: "propose_job",
            tool_input: { title: "Investigate" },
            run_id: 44,
            chat_id: 12,
            created_at: "2026-10-29T10:00:00Z",
            state: "pending",
            actor: { name: "Maya", handle: "maya", avatar_key: "comet", avatar_url: null, accent_hex: "#E5484D" }
          }
        ]
      })
    }
    if (path.endsWith("/reject")) return jsonResponse({ approval: { id: 91, state: "rejected" } })
    return jsonResponse(detailPayload)
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })

  fireEvent.click(screen.getByRole("button", { name: "Approvals" }))
  expect(await screen.findByText("Propose job")).toBeInTheDocument()
  const approval = within(screen.getByRole("article"))
  expect(approval.getByText("Maya")).toBeVisible()
  expect(approval.getByText("Originating run 44")).toBeVisible()
  expect(approval.getByRole("definition")).toHaveTextContent("Investigate")
  expect(approval.getAllByText(/Investigate/).some((item) => !approval.getByRole("definition").contains(item))).toBe(true)
  fireEvent.click(screen.getByRole("button", { name: "Reject" }))

  await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/coworkers/7/approvals/91/reject", expect.objectContaining({ method: "POST" })))
  await waitFor(() => expect(invalidateQueries).toHaveBeenCalledWith({ queryKey: ["sidebar_badge", "coworkers.index"] }))
})

it("redirects old profile and memory links into scoped Workspace views", async () => {
  const requests: string[] = []
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      requests.push(String(input))
      if (String(input).includes("/workspace"))
        return jsonResponse({
          remote: "remote",
          branch: "coworkers/maya",
          files: [],
          results: [],
          total: 0,
          next_cursor: null,
          incomplete_reasons: [],
          partial: false,
          selected_file: null,
          conflicts: [],
          branch_counts: { home: 1, chat: 0, run: 0 }
        })
      return jsonResponse(detailPayload)
    })
  )
  const profile = renderRoute("/coworkers/7?tab=profile")
  expect(await screen.findByRole("tree", { name: "Workspace files" })).toBeVisible()
  await waitFor(() => expect(requests.some((path) => path.includes("path=SOUL.md"))).toBe(true))
  profile.unmount()

  renderRoute("/coworkers/7?tab=memory")
  expect(await screen.findByRole("tree", { name: "Workspace files" })).toBeVisible()
  await waitFor(() => expect(requests.some((path) => path.includes("path_prefix=memory"))).toBe(true))
  expect(screen.queryByRole("button", { name: "Profile" })).not.toBeInTheDocument()
})

it("navigates the accessible workspace tree, scopes paths, and renders breadcrumbs", async () => {
  const requests: string[] = []
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      const path = String(input)
      requests.push(path)
      if (path.includes("/workspace")) {
        const selected = new URL(path, "http://example.test").searchParams.get("path")
        return jsonResponse({
          remote: "https://github.com/acme/workspace.git",
          branch: "coworkers/maya",
          files: [
            { path: "memory/today.md", type: "file", size: 5, extension: "md", area: "memory" },
            { path: "projects/deep/note.md", type: "file", size: 6, extension: "md", area: "projects" }
          ],
          results: [],
          total: 0,
          page_start: 0,
          page_end: 0,
          previous_cursor: null,
          next_cursor: null,
          incomplete_reasons: [],
          partial: false,
          selected_file: selected ? { path: selected, content: "# Nested", truncated: false, binary: false } : null,
          conflicts: [],
          branch_counts: { home: 1, chat: 0, run: 0 }
        })
      }
      return jsonResponse(detailPayload)
    })
  )
  renderRoute("/coworkers/7?tab=workspace")

  const projects = await screen.findByRole("treeitem", { name: "▸ projects" })
  expect(screen.getAllByRole("treeitem").filter((item) => item.tabIndex === 0)).toHaveLength(1)
  expect(projects).toHaveAttribute("aria-expanded", "false")
  fireEvent.keyDown(projects, { key: "ArrowRight" })
  expect(projects).toHaveAttribute("aria-expanded", "true")
  const deep = within(screen.getByRole("tree")).getByRole("treeitem", { name: "▸ deep" })
  fireEvent.keyDown(projects, { key: "ArrowRight" })
  expect(deep).toHaveFocus()
  fireEvent.keyDown(deep, { key: "ArrowLeft" })
  expect(projects).toHaveFocus()
  fireEvent.click(deep)
  const note = screen.getByRole("treeitem", { name: "note.md" })
  fireEvent.keyDown(deep, { key: "ArrowRight" })
  expect(note).toHaveFocus()
  fireEvent.click(note)
  expect(await screen.findByRole("navigation", { name: "Selected file path" })).toHaveTextContent("projects / deep / note.md")
  expect(requests.some((request) => request.includes("path=projects%2Fdeep%2Fnote.md"))).toBe(true)

  fireEvent.click(screen.getByRole("button", { name: "Memory" }))
  await waitFor(() => expect(requests.some((request) => request.includes("path_prefix=memory"))).toBe(true))
  fireEvent.click(await screen.findByRole("button", { name: "All files" }))
  await waitFor(() => expect(requests.at(-1)).not.toContain("path_prefix=memory"))
})

it("does not list result files beside the tree when no file is selected and no filter is active", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      if (String(input).includes("/workspace"))
        return jsonResponse({
          remote: "https://github.com/acme/workspace.git",
          branch: "coworkers/maya",
          files: [{ path: "memory/today.md", type: "file", size: 5, extension: "md", area: "memory" }],
          results: [{ path: "memory/today.md", snippet: null, highlights: [] }],
          total: 1,
          page_start: 1,
          page_end: 1,
          previous_cursor: null,
          next_cursor: null,
          incomplete_reasons: [],
          partial: false,
          selected_file: null,
          commits: [],
          conflicts: [],
          branch_counts: { home: 1, chat: 0, run: 0 }
        })
      return jsonResponse(detailPayload)
    })
  )
  renderRoute("/coworkers/7?tab=workspace")

  expect(await screen.findByText("Choose a file to preview.")).toBeInTheDocument()
  expect(screen.queryByRole("button", { name: /memory\/today\.md/ })).not.toBeInTheDocument()
  expect(screen.queryByText(/Showing/)).not.toBeInTheDocument()
})

it("highlights workspace matches, paginates, and warns about bounded results", async () => {
  const requests: string[] = []
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      const path = String(input)
      requests.push(path)
      if (path.includes("/workspace"))
        return jsonResponse({
          remote: "remote",
          branch: "coworkers/maya",
          files: [],
          results: [
            {
              path: "notes.md",
              type: "file",
              size: 20,
              extension: "md",
              area: "notes.md",
              binary: false,
              truncated: false,
              snippet: "before needle after",
              highlights: [{ start: 7, length: 6 }],
              last_modified_at: null
            }
          ],
          total: 101,
          page_start: path.includes("cursor=") ? 101 : 1,
          page_end: path.includes("cursor=") ? 101 : 100,
          previous_cursor: path.includes("cursor=") ? "MA" : null,
          next_cursor: path.includes("cursor=") ? null : "MTAw",
          incomplete_reasons: ["search_limit"],
          partial: true,
          selected_file: null,
          conflicts: [],
          branch_counts: { home: 1, chat: 0, run: 0 }
        })
      return jsonResponse(detailPayload)
    })
  )
  renderRoute("/coworkers/7?tab=workspace&search=needle")

  expect(await screen.findByText("Some results may be missing because repository content or history exceeded a safe search bound.")).toBeInTheDocument()
  expect(screen.getByRole("mark")).toHaveTextContent("needle")
  expect(screen.getByText("Showing 1–100 of 101")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Next" }))
  await waitFor(() => expect(requests.some((request) => request.includes("cursor=MTAw"))).toBe(true))
  expect(await screen.findByText("Showing 101–101 of 101")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Previous" })).toBeEnabled()
})

it("warns when the workspace tree and selected file are truncated", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      const path = String(input)
      if (path.includes("/workspace"))
        return jsonResponse({
          remote: "https://github.com/acme/workspace.git",
          branch: "coworkers/maya",
          files: [{ path: "README.md", type: "file", size: 10, extension: "md", area: "README.md" }],
          results: [],
          total: 0,
          page_start: 0,
          page_end: 0,
          previous_cursor: null,
          next_cursor: null,
          incomplete_reasons: [],
          partial: true,
          selected_file: path.includes("path=") ? { path: "README.md", content: "# Partial", truncated: true, binary: false } : null,
          conflicts: [],
          branch_counts: { home: 1, chat: 4, run: 2 }
        })
      return jsonResponse(detailPayload)
    })
  )
  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  fireEvent.click(screen.getByRole("button", { name: "Workspace" }))

  expect(await screen.findByText("This workspace tree is incomplete. Only the available files are shown.")).toBeInTheDocument()
  expect(screen.getByText("Branches: 1 home · 4 chat · 2 run")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("treeitem", { name: "README.md" }))
  expect(await screen.findByText("This large file is shown in part.")).toBeInTheDocument()
  expect(screen.queryByRole("button", { name: /edit|save/i })).not.toBeInTheDocument()
})

it("hides branch counts when the remote count is unavailable", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      if (String(input).includes("/workspace"))
        return jsonResponse({
          remote: "https://github.com/acme/workspace.git",
          branch: "coworkers/maya",
          files: [],
          partial: false,
          selected_file: null,
          conflicts: [],
          branch_counts: { home: null, chat: null, run: null }
        })
      return jsonResponse(detailPayload)
    })
  )
  renderRoute("/coworkers/7?tab=workspace")

  await screen.findByText("coworkers/maya")
  expect(screen.queryByText(/Branches:/)).not.toBeInTheDocument()
})

it("keeps unsaved recovery visible when the remote workspace is unavailable", async () => {
  const detail = {
    coworker: {
      ...detailPayload.coworker,
      chats: [
        {
          id: 12,
          link_id: 44,
          role: "main",
          title: "Maya",
          path: "/chats/12",
          unsaved_workspace: {
            branch: "coworkers/chat/7-12",
            path: "/data/chats/12/repo",
            last_error: "remote: Internal Server Error",
            failure_kind: "transient",
            operation: "chat_branch",
            first_failed_at: "2026-11-04T09:37:00Z",
            last_failed_at: "2026-11-04T09:40:00Z",
            attempt_count: 3,
            retry_exhausted: false
          }
        }
      ]
    }
  }
  const fetchSpy = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    if (init?.method === "POST") return jsonResponse({ unsaved_workspace: detail.coworker.chats[0].unsaved_workspace })
    if (String(input).includes("/workspace")) return jsonResponse({ error: "remote_unavailable" }, 503)
    if (String(input).endsWith("/chats")) return jsonResponse({ chats: detail.coworker.chats, available_chats: [] })
    return jsonResponse(detail)
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7?tab=workspace")
  expect(await screen.findByText("Unsaved workspace changes")).toBeInTheDocument()
  expect(await screen.findByText("This coworker's workspace cannot be reached right now.")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Retry save now" }))
  await waitFor(() =>
    expect(fetchSpy).toHaveBeenCalledWith(
      "/api/v1/app/coworkers/7/workspace/retry",
      expect.objectContaining({ method: "POST", body: JSON.stringify({ chat_id: 44 }) })
    )
  )
})

it("does not render a commit history section in the workspace tab", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async (input: RequestInfo | URL) => {
      if (String(input).includes("/workspace"))
        return jsonResponse({
          remote: "https://github.com/acme/workspace.git",
          branch: "coworkers/maya",
          files: [],
          partial: false,
          selected_file: null,
          conflicts: [],
          branch_counts: { home: 1, chat: 1, run: 0 }
        })
      return jsonResponse(detailPayload)
    })
  )
  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  fireEvent.click(screen.getByRole("button", { name: "Workspace" }))

  await screen.findByText("coworkers/maya")
  expect(screen.queryByText("Commit history")).not.toBeInTheDocument()
  expect(screen.queryByText("Chat change")).not.toBeInTheDocument()
  expect(screen.queryByText("Chat 91")).not.toBeInTheDocument()
})

it("lists and manages schedules on the coworker page", async () => {
  const fetchSpy = vi.fn(async (_input: RequestInfo | URL, init?: RequestInit) => {
    if (init?.method === "POST") return jsonResponse({ schedule: detailPayload.coworker.schedules[0] })
    return jsonResponse(detailPayload)
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  fireEvent.click(screen.getByRole("button", { name: "Schedule" }))

  expect(await screen.findByText("Morning briefing")).toBeInTheDocument()
  expect(screen.getByText(/Every day at 9:00 AM UTC/)).toBeInTheDocument()
  expect(screen.getByRole("combobox", { name: "After each run" })).toHaveValue("wake")
  expect(screen.getByRole("link", { name: "JOB-42" })).toHaveAttribute("href", "/jobs/42")
  const historyLink = screen.getAllByRole("link", { name: "View all runs" })[0]
  const encoded = new URL(historyLink.getAttribute("href")!, "https://example.test").searchParams.get("q")!
  const standard = encoded.replace(/-/g, "+").replace(/_/g, "/")
  const decoded = JSON.parse(decodeURIComponent(escape(atob(standard.padEnd(Math.ceil(standard.length / 4) * 4, "=")))))
  expect(decoded).toEqual({ and: [{ field: "scheduled_task_id", op: "is", value: "31" }] })
  const firedRow = screen.getAllByRole("listitem").find((item) => within(item).queryByText("Completed one-shot"))
  expect(firedRow).toBeDefined()
  expect(within(firedRow!).queryByRole("button", { name: "Resume" })).not.toBeInTheDocument()
  expect(within(firedRow!).queryByRole("button", { name: "Run now" })).not.toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Run now" }))
  await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/coworkers/7/schedules/31/fire_now", expect.objectContaining({ method: "POST" })))
})

it("shows autonomous evidence and holds a self-approved Job with one click", async () => {
  const autonomy = {
    actions: [
      {
        id: 91,
        action: "approve_job",
        occurred_at: "2026-11-28T09:00:00Z",
        rule_id: 17,
        evidence: { implementation_head: "abc123" },
        guardrail_outcomes: { required_reviews: { passed: true } },
        job: { id: 42, slug: "JOB-42", title: "Repair the release", path: "/jobs/42", state: "approved", held: false },
        hold_available: true
      }
    ],
    digest: { approve_job: 1 },
    autonomy_enabled: true
  }
  const fetchSpy = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    if (init?.method === "POST") return jsonResponse({ message: "Paused" })
    if (String(input).endsWith("/autonomy")) return jsonResponse(autonomy)
    return jsonResponse(detailPayload)
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  fireEvent.click(screen.getByRole("button", { name: "Autonomy inbox" }))

  expect(await screen.findByText("Approve on JOB-42 under rule 17")).toBeInTheDocument()
  expect(screen.getByText(/abc123/)).toBeInTheDocument()
  expect(screen.getByText("Required reviews")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Hold Job" }))
  await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/42/pause", expect.objectContaining({ method: "POST" })))
})

it("redirects /coworkers/syrus to the Coworkers index without fetching a detail", async () => {
  const fetchSpy = vi.fn(async () => jsonResponse(summaryPayload))
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/syrus")
  expect(await screen.findByText("Maya")).toBeInTheDocument()
  expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/coworkers/syrus", expect.anything())
  expect(fetchSpy.mock.calls.map((call) => String((call as unknown[])[0]))).toEqual(["/api/v1/app/coworkers"])
})

it("redirects /app-shell/coworkers/syrus to the prefixed Coworkers index", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => jsonResponse(summaryPayload))
  )
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/coworkers/syrus"]}>
        <Routes>
          <Route path="/app-shell/coworkers" element={<CoworkersRoute />} />
          <Route path="/app-shell/coworkers/:id" element={<CoworkersRoute />} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByText("Maya")).toBeInTheDocument()
  expect(screen.getByRole("link", { name: /Maya/ })).toHaveAttribute("href", "/app-shell/coworkers/7")
})

it("renders the built-in Syrus card as informational with a Start a chat action", async () => {
  const fetchSpy = vi.fn(async (url: string, init?: RequestInit) => {
    if (url === "/api/v1/app/chats" && init?.method === "POST") return jsonResponse({ chat: { id: 99 }, redirect_to: "/chats/99" })
    return jsonResponse(summaryPayload)
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers")
  const card = await screen.findByTestId("built-in-syrus-card")
  expect(screen.queryByRole("link", { name: /@syrus/i })).not.toBeInTheDocument()
  expect(within(card).queryByRole("link")).toBeNull()
  expect(within(card).getByText("Syrus")).toBeInTheDocument()
  expect(within(card).getByText("@syrus")).toBeInTheDocument()
  expect(within(card).getByText("Engineer")).toBeInTheDocument()
  expect(within(card).getByText("Built-in · engineer")).toBeInTheDocument()
  fireEvent.click(within(card).getByRole("button", { name: "Start a chat" }))
  expect(await screen.findByText("Chat destination")).toBeInTheDocument()
  expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/chats", expect.objectContaining({ method: "POST" }))
})

it("keeps custom coworker cards linked to their detail routes", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => jsonResponse(summaryPayload))
  )
  renderRoute("/coworkers")
  expect(await screen.findByRole("link", { name: /Maya/ })).toHaveAttribute("href", "/coworkers/7")
})

it("shows running blockers and navigates after archiving a coworker", async () => {
  let attempts = 0
  const fetchSpy = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    if (init?.method === "DELETE") {
      attempts += 1
      if (attempts === 1)
        return jsonResponse(
          { error: { code: "coworker_busy", message: "coworker has active work", blockers: [{ kind: "chat_turn", id: 12, path: "/chats/12" }] } },
          409
        )
      return jsonResponse({ coworker: { ...detailPayload.coworker, state: "archived" } })
    }
    if (String(input).endsWith("/api/v1/app/coworkers")) return jsonResponse({ ...summaryPayload, coworkers: [] })
    return jsonResponse(detailPayload)
  })
  vi.stubGlobal("fetch", fetchSpy)
  renderRoute("/coworkers/7")
  await screen.findByRole("heading", { name: "Maya" })
  expect(screen.queryByRole("button", { name: "Archive coworker" })).not.toBeInTheDocument()
  cleanup()
  renderRoute("/coworkers/7/edit")
  await screen.findByRole("heading", { name: "Edit coworker" })
  expect(screen.getByRole("heading", { name: "Danger zone" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Archive coworker" })).toHaveClass("bg-danger")
  fireEvent.click(screen.getByRole("button", { name: "Archive coworker" }))
  const confirm = screen.getAllByRole("button", { name: "Archive coworker" })[1]
  expect(confirm).toBeEnabled()
  fireEvent.click(confirm)
  expect(await screen.findByText("Chat 12 has a turn in progress")).toBeInTheDocument()
  fireEvent.click(confirm)
  expect(await screen.findByRole("heading", { name: "Coworkers" })).toBeInTheDocument()
  expect(screen.queryByText("@maya")).not.toBeInTheDocument()
})

it("edits only the selected schedule and never substitutes another when it disappears", async () => {
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => jsonResponse(detailPayload))
  )
  const view = renderRoute("/coworkers/7?tab=schedule&command=update_schedule&action_target=7:31")
  expect(await screen.findByDisplayValue("Morning briefing")).toBeVisible()
  expect(screen.getByDisplayValue("Prepare it")).toBeVisible()
  expect(screen.queryByText("Completed one-shot")).toBeNull()
  view.unmount()
  renderRoute("/coworkers/7?tab=schedule&command=update_schedule&action_target=7:99")
  expect(await screen.findByText("This selection is no longer available.")).toBeVisible()
  expect(screen.queryByRole("button", { name: "Save changes" })).toBeNull()
})
