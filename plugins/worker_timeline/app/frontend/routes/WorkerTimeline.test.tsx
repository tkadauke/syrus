import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { I18nextProvider } from "react-i18next"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import i18n from "@app/i18n"
import { WorkerTimelineRoute } from "./WorkerTimeline"
import type { WorkerTimelineLivePayload, WorkerTimelineMacroPayload } from "../api/workerTimeline"

function filterSchema() {
  return [
    { field: "repository_id", label: "Repository", bucket: "fk", operators: ["is"], typeahead: true },
    { field: "epic_id", label: "Epic", bucket: "fk", operators: ["is"], typeahead: true },
    { field: "hostname", label: "Hostname", bucket: "fk", operators: ["is"], typeahead: true },
    {
      field: "job_type",
      label: "Job type",
      bucket: "enum",
      operators: ["is_one_of"],
      values: [
        { value: "user", label: "User" },
        { value: "system", label: "Infrastructure" }
      ]
    },
    {
      field: "status",
      label: "Status",
      bucket: "enum",
      operators: ["is_one_of"],
      values: [
        { value: "queued", label: "Queued" },
        { value: "running", label: "Running" },
        { value: "succeeded", label: "Succeeded" },
        { value: "failed", label: "Failed" },
        { value: "cancelled", label: "Cancelled" }
      ]
    },
    { field: "window", label: "Time window", bucket: "date", operators: ["within_last", "between"] }
  ]
}

function decodeQ(url: string) {
  const q = new URL(url, "http://example.test").searchParams.get("q")
  if (!q) return null

  const normalized = q.replace(/-/g, "+").replace(/_/g, "/")
  const base64 = normalized.padEnd(Math.ceil(normalized.length / 4) * 4, "=")
  const bytes = Uint8Array.from(atob(base64), (character) => character.charCodeAt(0))
  return JSON.parse(new TextDecoder().decode(bytes))
}

// Adding then selecting a filter value fires two macro requests (the
// just-added chip's default empty value, then the selected value) --
// always assert against the most recent one, not the first "q=" match.
function latestMacroFilter(calls: string[]) {
  const macroCalls = calls.filter((url) => url.startsWith("/api/v1/app/admin/worker_timeline/macro") && url.includes("q="))
  const last = macroCalls.at(-1)
  return last ? decodeQ(last) : null
}

function macroPayload(overrides: Record<string, unknown> = {}) {
  return {
    range: { from: "2026-01-01T00:00:00Z", to: "2026-01-01T01:00:00Z" },
    filter: { and: [] },
    filter_schema: filterSchema(),
    active_smart_folder_id: null,
    smart_folders: [],
    lanes: [
      {
        key: "durable:storage-a:runs",
        worker_storage_key: "storage-a",
        queue_role: "runs",
        hostname: "worker-a",
        pid: 123,
        instance: { id: 1, hostname: "worker-a", started_at: "2026-01-01T00:00:00Z", last_heartbeat_at: "2026-01-01T00:50:00Z", finished_at: null },
        spans: [
          {
            worker_storage_key: "storage-a",
            queue_role: "runs",
            hostname: "worker-a",
            pid: 123,
            workflow_id: 501,
            job_id: 42,
            started_at: "2026-01-01T00:10:00Z",
            finished_at: "2026-01-01T00:20:00Z",
            status: "succeeded",
            label: "JOB-42 · initial",
            job_title: "Fix the aqueducts",
            blocked: { blocked_reason: null, blocked_since: null, blocked_details: {}, next_check_at: null, available: false, historical: true }
          }
        ]
      },
      {
        key: "durable:storage-b:merges",
        worker_storage_key: "storage-b",
        queue_role: "merges",
        hostname: "worker-b",
        pid: 456,
        instance: null,
        spans: [
          {
            worker_storage_key: "storage-b",
            queue_role: "merges",
            hostname: "worker-b",
            pid: 456,
            workflow_id: 502,
            job_id: 43,
            started_at: "2026-01-01T00:15:00Z",
            finished_at: null,
            status: "running",
            label: "JOB-43 · pr_comment",
            job_title: "Investigate flaky CI",
            blocked: {
              blocked_reason: "provider_availability",
              blocked_since: "2026-01-01T00:14:00Z",
              blocked_details: { provider: "codex" },
              next_check_at: "2026-01-01T00:16:00Z",
              available: true,
              historical: false
            }
          }
        ]
      }
    ],
    pending: [],
    ...overrides
  }
}

function livePayload(overrides: Partial<WorkerTimelineLivePayload> = {}): WorkerTimelineLivePayload {
  return {
    generated_at: "2026-01-01T01:00:00Z",
    range: { from: "2026-01-01T00:00:00Z", to: "2026-01-01T01:00:00Z" },
    filter: { and: [] },
    filter_schema: [
      { field: "hostname", label: "Hostname", bucket: "fk", operators: ["is"], typeahead: true },
      {
        field: "status",
        label: "Status",
        bucket: "enum",
        operators: ["is_one_of"],
        values: [
          { value: "idle", label: "Idle" },
          { value: "busy", label: "Busy" },
          { value: "degraded", label: "Degraded" },
          { value: "overloaded", label: "Overloaded" }
        ]
      },
      { field: "window", label: "Health window", bucket: "date", operators: ["within_last", "between"] }
    ],
    attribution: {
      exact_thread_ownership: false,
      strategy: "Slots are inferred from running spawned processes, claimed worker capacity, and active Run/Workflow state."
    },
    summary: { total_workers: 2, idle: 1, busy: 1, degraded: 0, overloaded: 0, capacity_exceeded: 0, health_critical: 0, used_slots: 2, total_slots: 3 },
    workers: [
      {
        key: "storage-a",
        hostname: "worker-a",
        worker_storage_key: "storage-a",
        status: "busy",
        critical_dimensions: [],
        capacity_exceeded: false,
        status_reasons: ["2/2 inferred slots occupied"],
        occupancy: { used: 2, total: 2 },
        health: { level: "ok", reasons: [], observed_at: "2026-01-01T00:59:00Z", cpu_used_percent: 42, memory_used_percent: 64, io_pressure_some: 5 },
        sparklines: {
          cpu: [{ observed_at: "2026-01-01T00:59:00Z", value: 42 }],
          memory: [{ observed_at: "2026-01-01T00:59:00Z", value: 64 }],
          io: [{ observed_at: "2026-01-01T00:59:00Z", value: 5 }]
        },
        pools: [
          {
            key: "worker-a:101",
            hostname: "worker-a",
            pid: 101,
            queues: ["runs", "maintenance"],
            capacity: 2,
            used: 2,
            status: "busy",
            last_heartbeat_at: "2026-01-01T00:59:00Z",
            slots: [
              {
                id: "process-1",
                attribution: "spawned_process",
                confidence: "inferred",
                hostname: "worker-a",
                worker_storage_key: "storage-a",
                queue_role: "runs",
                job_id: 42,
                job_slug: "JOB-42",
                job_title: "Fix the aqueducts",
                workflow_id: 501,
                workflow_slug: "WF-501",
                workflow_type: "issue",
                trigger_kind: "initial",
                step_id: 901,
                step_slug: "STEP-901",
                step_kind: "implement",
                run_id: 9001,
                run_slug: "RUN-9001",
                spawned_process_id: 1,
                pid: 901,
                process_kind: "agent",
                started_at: "2026-01-01T00:45:00Z",
                elapsed_seconds: 900,
                command: "codex exec --model gpt-5",
                command_excerpt: "codex exec --model gpt-5"
              },
              {
                id: "run-2",
                attribution: "run",
                confidence: "inferred",
                hostname: "worker-a",
                worker_storage_key: "storage-a",
                queue_role: "runs",
                job_id: 43,
                job_slug: "JOB-43",
                job_title: "Investigate flaky CI",
                workflow_id: 502,
                workflow_slug: "WF-502",
                workflow_type: "issue",
                trigger_kind: "retry",
                step_id: 902,
                step_slug: "STEP-902",
                step_kind: "grader",
                run_id: 9002,
                run_slug: "RUN-9002",
                spawned_process_id: null,
                pid: null,
                process_kind: null,
                started_at: "2026-01-01T00:50:00Z",
                elapsed_seconds: 600,
                command: null,
                command_excerpt: null
              }
            ]
          }
        ]
      },
      {
        key: "storage-idle",
        hostname: "worker-idle",
        worker_storage_key: "storage-idle",
        status: "idle",
        critical_dimensions: [],
        capacity_exceeded: false,
        status_reasons: ["0/1 inferred slots occupied"],
        occupancy: { used: 0, total: 1 },
        health: { level: "ok", reasons: [], observed_at: "2026-01-01T00:59:00Z", cpu_used_percent: 5, memory_used_percent: 12, io_pressure_some: 0 },
        sparklines: { cpu: [], memory: [], io: [] },
        pools: [
          {
            key: "worker-idle:102",
            hostname: "worker-idle",
            pid: 102,
            queues: ["runs"],
            capacity: 1,
            used: 0,
            status: "idle",
            last_heartbeat_at: "2026-01-01T00:59:00Z",
            slots: []
          }
        ]
      }
    ],
    ...overrides
  }
}

function waterfallPayload(overrides: Record<string, unknown> = {}) {
  return {
    workflow: {
      id: 501,
      slug: "WF-501",
      job_id: 42,
      job_slug: "JOB-42",
      job_path: "/jobs/42",
      workflow_path: "/jobs/42?tab=workflows#workflow-501",
      trigger_kind: "initial",
      status: "running",
      started_at: "2026-01-01T00:10:00Z",
      finished_at: null,
      worker_storage_key: "storage-a",
      queue_role: "runs",
      hostname: "worker-a",
      pid: 123,
      blocked: { blocked_reason: null, blocked_since: null, blocked_details: {}, next_check_at: null, available: false, historical: false }
    },
    steps: [
      {
        id: 901,
        kind: "prepare",
        status: "succeeded",
        position: 0,
        iteration: 1,
        started_at: "2026-01-01T00:10:00Z",
        finished_at: "2026-01-01T00:12:00Z",
        worker_storage_key: "storage-a",
        queue_role: "runs",
        hostname: "worker-a",
        pid: 123,
        runs: [
          { id: 9001, status: "succeeded", iteration: 1, started_at: "2026-01-01T00:10:00Z", finished_at: "2026-01-01T00:12:00Z", last_heartbeat_at: null }
        ]
      },
      {
        id: 902,
        kind: "implement",
        status: "queued",
        position: 1,
        iteration: 1,
        started_at: null,
        finished_at: null,
        worker_storage_key: "storage-a",
        queue_role: "runs",
        hostname: "worker-a",
        pid: 123,
        runs: [],
        blocked: {
          blocked_reason: "provider_availability",
          blocked_since: "2026-01-01T00:09:00Z",
          blocked_details: { provider: "codex" },
          next_check_at: "2026-01-01T00:20:00Z",
          available: true,
          historical: false
        }
      }
    ],
    ...overrides
  }
}

function setupFetchMock(
  macroOverrides: Record<string, unknown> = {},
  waterfallOverrides: Record<string, unknown> = {},
  liveOverrides: Partial<WorkerTimelineLivePayload> = {}
) {
  const calls: string[] = []
  const fetch = window.fetch.bind(window)

  vi.spyOn(window, "fetch").mockImplementation(((input: RequestInfo | URL, init?: RequestInit) => {
    const url = input instanceof Request ? input.url : String(input)
    calls.push(url)

    if (url.startsWith("/api/v1/app/admin/worker_timeline/macro")) {
      return Promise.resolve(jsonResponse(macroPayload({ filter: decodeQ(url) || { and: [] }, ...macroOverrides })))
    }
    if (url.startsWith("/api/v1/app/admin/worker_timeline/live")) {
      return Promise.resolve(jsonResponse(livePayload({ filter: decodeQ(url) || { and: [] }, ...liveOverrides })))
    }
    if (url.startsWith("/api/v1/app/admin/worker_timeline/workflow")) {
      return Promise.resolve(jsonResponse(waterfallPayload(waterfallOverrides)))
    }
    if (url.startsWith("/api/v1/app/filters/fk_options")) {
      const field = new URL(url, "http://example.test").searchParams.get("field")
      if (field === "repository_id") return Promise.resolve(jsonResponse({ options: [{ value: 1, label: "acme/widgets" }] }))
      if (field === "hostname") return Promise.resolve(jsonResponse({ options: [{ value: "worker-b", label: "worker-b" }] }))
      return Promise.resolve(jsonResponse({ options: [] }))
    }
    if (url.startsWith("/api/v1/app/filters/suggestions")) {
      return Promise.resolve(
        jsonResponse({
          suggestions: [
            {
              id: "value-repository",
              label: "Repository is tkadauke/syrus",
              filter: { field: "repository_id", op: "is", value: 2 },
              source: "value"
            }
          ]
        })
      )
    }
    if (url === "/api/v1/app/filters/usage") {
      return Promise.resolve(jsonResponse({ recorded: true }))
    }
    if (url === "/api/v1/app/smart_folders") {
      return Promise.resolve(
        jsonResponse({
          redirect_to: "/worker_timeline?smart_folder_id=42",
          smart_folder: { id: 42, name: "Worker failures", position: 0, filter: { and: [] } },
          smart_folders: []
        })
      )
    }

    return fetch(input, init)
  }) as typeof window.fetch)

  return calls
}

function renderTimeline(initialPath = "/worker_timeline") {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <I18nextProvider i18n={i18n}>
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={[initialPath]}>
          <WorkerTimelineRoute />
        </MemoryRouter>
      </QueryClientProvider>
    </I18nextProvider>
  )
}

describe("WorkerTimeline macro view", () => {
  afterEach(() => {
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
  })

  it("renders one lane per durable queue role with storage key secondary labels", async () => {
    setupFetchMock()
    renderTimeline()

    expect(await screen.findByText("runs")).toBeInTheDocument()
    expect(screen.getByText("storage-a")).toBeInTheDocument()
    expect(screen.getByText("merges")).toBeInTheDocument()
    expect(screen.getByText("storage-b")).toBeInTheDocument()
    expect(screen.queryByText("worker-a:123")).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "JOB-42 · initial" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "JOB-43 · pr_comment" })).toBeInTheDocument()
  })

  it("shows the empty state when there are no lanes", async () => {
    setupFetchMock({ lanes: [] })
    renderTimeline()

    expect(await screen.findByText("No worker activity in this time range.")).toBeInTheDocument()
  })

  it("uses the shared FilterBar and refetches with the selected repository filter", async () => {
    const calls = setupFetchMock()
    renderTimeline()

    await screen.findByText("runs")

    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    fireEvent.click(screen.getByRole("button", { name: "Repository reference" }))
    fireEvent.change(screen.getByPlaceholderText("Search by name..."), { target: { value: "acme" } })
    fireEvent.click(await screen.findByRole("button", { name: "acme/widgets" }))

    await waitFor(() => {
      expect(latestMacroFilter(calls)).toEqual({ and: [{ field: "repository_id", op: "is", value: "1" }] })
    })
  })

  it("leaves saved-folder navigation to the application sidebar", async () => {
    setupFetchMock({
      active_smart_folder_id: 7,
      smart_folders: [
        {
          id: 7,
          name: "Running here",
          i18n_key: null,
          position: 0,
          kind: "user_defined",
          subject_type: "worker_timeline",
          visibility: "always",
          count: 1,
          active: true,
          filter: { and: [{ field: "status", op: "is_one_of", value: ["running"] }] },
          path: "/worker_timeline?smart_folder_id=7"
        }
      ]
    })
    renderTimeline("/worker_timeline?smart_folder_id=7")

    expect(await screen.findByText("runs")).toBeInTheDocument()
    expect(screen.queryByRole("navigation", { name: "Worker Timeline smart folders" })).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: /Running here/ })).not.toBeInTheDocument()
  })

  it("offers top-level suggested filters from worker timeline deep search", async () => {
    const calls = setupFetchMock()
    renderTimeline()

    await screen.findByText("runs")

    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    fireEvent.change(screen.getByPlaceholderText("Search filters..."), { target: { value: "sy" } })

    const suggestion = await screen.findByRole("button", { name: "Repository is tkadauke/syrus" })
    const searches = calls
      .map((url) => new URL(url, window.location.origin))
      .filter((url) => url.pathname === "/api/v1/app/filters/suggestions")
      .map((url) => Object.fromEntries(url.searchParams))
    expect(searches).toContainEqual(expect.objectContaining({ surface: "worker_timeline", subject: "worker_timeline", q: "sy" }))

    fireEvent.click(suggestion)

    await waitFor(() => {
      expect(latestMacroFilter(calls)).toEqual({ and: [{ field: "repository_id", op: "is", value: 2 }] })
    })
    await waitFor(() => {
      expect(calls).toContain("/api/v1/app/filters/usage")
    })
  })

  it("refetches with the selected status filter", async () => {
    const calls = setupFetchMock()
    renderTimeline()

    await screen.findByText("runs")

    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    fireEvent.click(screen.getByRole("button", { name: "Status list" }))
    fireEvent.click(screen.getByRole("button", { name: "Running" }))

    await waitFor(() => {
      expect(latestMacroFilter(calls)).toEqual({ and: [{ field: "status", op: "is_one_of", value: ["running"] }] })
    })
  })

  it("refetches with the selected job type filter", async () => {
    const calls = setupFetchMock()
    renderTimeline()

    await screen.findByText("runs")

    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    fireEvent.click(screen.getByRole("button", { name: "Job type list" }))
    fireEvent.click(screen.getByRole("button", { name: "Infrastructure" }))

    await waitFor(() => {
      expect(latestMacroFilter(calls)).toEqual({ and: [{ field: "job_type", op: "is_one_of", value: ["system"] }] })
    })
  })

  it("refetches with the selected worker hostname filter", async () => {
    const calls = setupFetchMock()
    renderTimeline()

    await screen.findByText("runs")

    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    fireEvent.click(screen.getByRole("button", { name: "Hostname reference" }))
    fireEvent.change(screen.getByPlaceholderText("Search by name..."), { target: { value: "worker-b" } })
    fireEvent.click(await screen.findByRole("button", { name: "worker-b" }))

    await waitFor(() => {
      expect(latestMacroFilter(calls)).toEqual({ and: [{ field: "hostname", op: "is", value: "worker-b" }] })
    })
  })

  it("requests the default time window without filters", async () => {
    const calls = setupFetchMock()
    renderTimeline()

    await screen.findByText("runs")

    expect(latestMacroFilter(calls) ?? { and: [] }).toEqual({ and: [] })
    expect(screen.queryByRole("button", { name: /Repository is/ })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: /Status is/ })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "+ Add filter" })).toBeInTheDocument()
  })

  it("renders pending job slugs as copyable controls and trigger kinds as separate workflow links", async () => {
    setupFetchMock({
      pending: [
        {
          workflow_id: 577,
          job_id: 77,
          label: "JOB-77 · initial",
          job_title: "Queue the aqueduct repair",
          created_at: "2026-01-01T00:00:00Z",
          blocked: {
            blocked_reason: "main_branch_health",
            blocked_since: "2026-01-01T00:00:00Z",
            blocked_details: {},
            next_check_at: null,
            available: true,
            historical: false
          }
        }
      ]
    })
    renderTimeline()

    await screen.findByRole("heading", { name: "Waiting to start" })

    const copyButton = screen.getByRole("button", { name: "Copy JOB-77 to clipboard" })
    expect(copyButton).toHaveTextContent("JOB-77")
    expect(screen.queryByRole("button", { name: "JOB-77 · initial" })).not.toBeInTheDocument()

    const writeText = vi.fn().mockResolvedValue(undefined)
    vi.stubGlobal("navigator", Object.create(navigator, { clipboard: { value: { writeText } } }))
    fireEvent.click(copyButton)
    expect(writeText).toHaveBeenCalledWith("JOB-77")

    const workflowLink = screen.getByRole("link", { name: "initial" })
    expect(workflowLink).toHaveAttribute("href", "/worker_timeline/workflow?id=577")
    fireEvent.click(workflowLink)

    expect(await screen.findByText("prepare · iteration 1")).toBeInTheDocument()
  })

  it("shows a tooltip with the job/workflow id, duration, and blocked reason on hover", async () => {
    setupFetchMock()
    renderTimeline()

    const span = await screen.findByRole("button", { name: "JOB-43 · pr_comment" })
    fireEvent.mouseEnter(span)

    const tooltip = await screen.findByRole("tooltip")
    expect(tooltip).toHaveTextContent("JOB-43 · pr_comment")
    expect(tooltip).toHaveTextContent("Investigate flaky CI")
    expect(tooltip).toHaveTextContent("WF-502")
    expect(tooltip).toHaveTextContent("ran on host worker-b from 2026-01-01T00:15:00Z–now")
    expect(tooltip).toHaveTextContent("+ (running)")
    expect(tooltip).toHaveTextContent("Blocked: provider_availability")
  })

  it("keeps the hover tooltip within the viewport when hovering a span near the right edge", async () => {
    vi.stubGlobal("innerWidth", 1024)
    vi.stubGlobal("innerHeight", 768)
    vi.spyOn(HTMLDivElement.prototype, "getBoundingClientRect").mockReturnValue({
      width: 320,
      height: 120,
      top: 0,
      left: 0,
      right: 320,
      bottom: 120,
      x: 0,
      y: 0,
      toJSON: () => ({})
    })
    setupFetchMock()
    renderTimeline()

    const span = await screen.findByRole("button", { name: "JOB-43 · pr_comment" })
    fireEvent.mouseEnter(span, { clientX: 1010, clientY: 100 })

    const tooltip = await screen.findByRole("tooltip")
    const left = Number.parseFloat(tooltip.style.left)
    expect(left + 320).toBeLessThanOrEqual(1024)
  })

  it("keeps the default cursor-offset placement for a tooltip hovered away from any edge", async () => {
    vi.stubGlobal("innerWidth", 1024)
    vi.stubGlobal("innerHeight", 768)
    vi.spyOn(HTMLDivElement.prototype, "getBoundingClientRect").mockReturnValue({
      width: 320,
      height: 120,
      top: 0,
      left: 0,
      right: 320,
      bottom: 120,
      x: 0,
      y: 0,
      toJSON: () => ({})
    })
    setupFetchMock()
    renderTimeline()

    const span = await screen.findByRole("button", { name: "JOB-43 · pr_comment" })
    fireEvent.mouseEnter(span, { clientX: 200, clientY: 200 })

    const tooltip = await screen.findByRole("tooltip")
    expect(tooltip.style.left).toBe("212px")
    expect(tooltip.style.top).toBe("212px")
  })

  it("shows restart dividers when the pid changes within a durable lane", async () => {
    const payload = macroPayload()
    const firstLane = payload.lanes[0] as Record<string, unknown>
    firstLane.spans = [
      {
        worker_storage_key: "storage-a",
        queue_role: "runs",
        hostname: "worker-a",
        pid: 123,
        workflow_id: 501,
        job_id: 42,
        started_at: "2026-01-01T00:10:00Z",
        finished_at: "2026-01-01T00:20:00Z",
        status: "succeeded",
        label: "JOB-42 · initial",
        job_title: "Fix the aqueducts",
        blocked: { blocked_reason: null, blocked_since: null, blocked_details: {}, next_check_at: null, available: false, historical: true }
      },
      {
        worker_storage_key: "storage-a",
        queue_role: "runs",
        hostname: "worker-c",
        pid: 789,
        workflow_id: 503,
        job_id: 44,
        started_at: "2026-01-01T00:25:00Z",
        finished_at: "2026-01-01T00:35:00Z",
        status: "succeeded",
        label: "JOB-44 · retry",
        job_title: "Retry after restart",
        blocked: { blocked_reason: null, blocked_since: null, blocked_details: {}, next_check_at: null, available: false, historical: true }
      }
    ]
    setupFetchMock({ lanes: payload.lanes })
    renderTimeline()

    await screen.findByText("runs")
    const marker = screen.getByRole("img", { name: "worker process restarted here (pid 123 → 789)" })
    fireEvent.mouseEnter(marker)

    expect(await screen.findByRole("tooltip")).toHaveTextContent("worker process restarted here (pid 123 → 789)")
  })

  it("packs genuinely overlapping spans into greedy concurrency sub-rows", async () => {
    const payload = macroPayload({ lanes: [] }) as WorkerTimelineMacroPayload
    payload.lanes = [
      {
        key: "durable:storage-a:runs",
        worker_storage_key: "storage-a",
        queue_role: "runs",
        hostname: "worker-a",
        pid: 123,
        instance: null,
        spans: [
          {
            worker_storage_key: "storage-a",
            queue_role: "runs",
            hostname: "worker-a",
            pid: 123,
            workflow_id: 601,
            job_id: 61,
            started_at: "2026-01-01T00:00:00Z",
            finished_at: "2026-01-01T00:30:00Z",
            status: "running",
            label: "JOB-61 · initial",
            job_title: "",
            blocked: { blocked_reason: null, blocked_since: null, blocked_details: {}, next_check_at: null, available: false, historical: false }
          },
          {
            worker_storage_key: "storage-a",
            queue_role: "runs",
            hostname: "worker-a",
            pid: 123,
            workflow_id: 602,
            job_id: 62,
            started_at: "2026-01-01T00:05:00Z",
            finished_at: "2026-01-01T00:35:00Z",
            status: "running",
            label: "JOB-62 · initial",
            job_title: "",
            blocked: { blocked_reason: null, blocked_since: null, blocked_details: {}, next_check_at: null, available: false, historical: false }
          },
          {
            worker_storage_key: "storage-a",
            queue_role: "runs",
            hostname: "worker-a",
            pid: 123,
            workflow_id: 603,
            job_id: 63,
            started_at: "2026-01-01T00:10:00Z",
            finished_at: "2026-01-01T00:40:00Z",
            status: "running",
            label: "JOB-63 · initial",
            job_title: "",
            blocked: { blocked_reason: null, blocked_since: null, blocked_details: {}, next_check_at: null, available: false, historical: false }
          },
          {
            worker_storage_key: "storage-a",
            queue_role: "runs",
            hostname: "worker-a",
            pid: 123,
            workflow_id: 604,
            job_id: 64,
            started_at: "2026-01-01T00:35:00Z",
            finished_at: "2026-01-01T00:45:00Z",
            status: "succeeded",
            label: "JOB-64 · initial",
            job_title: "",
            blocked: { blocked_reason: null, blocked_since: null, blocked_details: {}, next_check_at: null, available: false, historical: false }
          }
        ]
      }
    ]
    setupFetchMock({ lanes: payload.lanes })
    renderTimeline()

    expect(await screen.findByText("runs")).toBeInTheDocument()
    // Three spans overlap, and the fourth reuses an available row.
    expect(screen.getAllByText("runs ·")).toHaveLength(2)
    expect(screen.getByText("2/3")).toBeInTheDocument()
    expect(screen.getByText("3/3")).toBeInTheDocument()
    for (const span of payload.lanes[0].spans) {
      expect(screen.getByRole("button", { name: span.label })).toBeInTheDocument()
    }
  })

  it("activates a span with the keyboard, not just a mouse click", async () => {
    setupFetchMock()
    renderTimeline()

    const span = await screen.findByRole("button", { name: "JOB-42 · initial" })
    span.focus()
    fireEvent.keyDown(span, { key: "Enter" })

    expect(await screen.findByText("prepare · iteration 1")).toBeInTheDocument()
  })

  it("plainly says when no historical blocker data is available for a finished span", async () => {
    setupFetchMock()
    renderTimeline()

    const span = await screen.findByRole("button", { name: "JOB-42 · initial" })
    fireEvent.mouseEnter(span)

    const tooltip = await screen.findByRole("tooltip")
    expect(tooltip).toHaveTextContent("Fix the aqueducts")
    expect(tooltip).toHaveTextContent("10m 0s")
    expect(tooltip).toHaveTextContent("No historical blocker data is available for this span.")
  })

  it("navigates to the per-workflow waterfall when a workflow span is clicked", async () => {
    const calls = setupFetchMock()
    renderTimeline()

    const span = await screen.findByRole("button", { name: "JOB-42 · initial" })
    fireEvent.click(span)

    expect(await screen.findByText("prepare · iteration 1")).toBeInTheDocument()
    expect(screen.getByText("implement · iteration 1")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "← Back to Worker Timeline" })).toBeInTheDocument()
    expect(
      calls.some((url) => {
        const request = new URL(url, window.location.origin)
        return request.pathname === "/api/v1/app/admin/worker_timeline/workflow" && request.searchParams.get("id") === "501"
      })
    ).toBe(true)
  })

  it("renders every lane up front, even with many lanes", async () => {
    const lanes = Array.from({ length: 20 }, (_, index) => ({
      key: `durable:storage-${index}:runs`,
      worker_storage_key: `storage-${index}`,
      queue_role: `runs-${index}`,
      hostname: `worker-${index}`,
      pid: 100 + index,
      instance: null,
      spans: [
        {
          worker_storage_key: `storage-${index}`,
          queue_role: `runs-${index}`,
          hostname: `worker-${index}`,
          pid: 100 + index,
          workflow_id: 700 + index,
          job_id: 70 + index,
          started_at: "2026-01-01T00:10:00Z",
          finished_at: "2026-01-01T00:20:00Z",
          status: "succeeded",
          label: `JOB-${70 + index} · initial`,
          job_title: null,
          blocked: { blocked_reason: null, blocked_since: null, blocked_details: {}, next_check_at: null, available: false, historical: true }
        }
      ]
    }))
    setupFetchMock({ lanes })
    renderTimeline()

    const chart = within(await screen.findByLabelText("Worker lanes"))
    for (const lane of lanes) {
      expect(chart.getByText(lane.queue_role)).toBeInTheDocument()
      expect(chart.getByRole("button", { name: lane.spans[0].label })).toBeInTheDocument()
    }
  })

  it("switches to the scoped Live Workers tab", async () => {
    const calls = setupFetchMock()
    renderTimeline()

    await screen.findByText("runs")
    fireEvent.click(screen.getByRole("tab", { name: "Live Workers" }))

    expect(await screen.findByRole("heading", { name: "worker-a" })).toBeInTheDocument()
    expect(screen.getByText("Slots are inferred from running spawned processes, claimed worker capacity, and active Run/Workflow state.")).toBeInTheDocument()
    expect(calls.some((url) => url.startsWith("/api/v1/app/admin/worker_timeline/live"))).toBe(true)
  })

  it("renders multiple inferred slots inside a worker queue pool", async () => {
    setupFetchMock()
    renderTimeline("/worker_timeline?tab=live")

    expect(await screen.findByRole("heading", { name: "worker-a" })).toBeInTheDocument()
    expect(screen.getByText("storage-a")).toBeInTheDocument()
    expect(screen.getByText("runs, maintenance")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "JOB-42" })).toHaveAttribute("href", "/jobs/42")
    expect(screen.getByRole("link", { name: "WF-501" })).toHaveAttribute("href", "/jobs/42?tab=workflows#workflow-501")
    expect(screen.getByText("Fix the aqueducts")).toBeInTheDocument()
    expect(screen.getByText("Investigate flaky CI")).toBeInTheDocument()
    expect(screen.getByText("codex exec --model gpt-5")).toBeInTheDocument()
    const slots = livePayload().workers.flatMap((worker) => worker.pools.flatMap((pool) => pool.slots))
    expect(screen.getAllByText("inferred")).toHaveLength(slots.length)
  })

  it("shows idle workers and empty live-worker states", async () => {
    setupFetchMock()
    const rendered = renderTimeline("/worker_timeline?tab=live")

    expect(await screen.findByRole("heading", { name: "worker-idle" })).toBeInTheDocument()
    expect(screen.getByText("Idle slot")).toBeInTheDocument()

    rendered.unmount()
    vi.restoreAllMocks()
    setupFetchMock(
      {},
      {},
      {
        workers: [],
        summary: { total_workers: 0, idle: 0, busy: 0, degraded: 0, overloaded: 0, capacity_exceeded: 0, health_critical: 0, used_slots: 0, total_slots: 0 }
      }
    )
    renderTimeline("/worker_timeline?tab=live")

    expect(await screen.findByText("No live workers match these filters.")).toBeInTheDocument()
  })

  // "Overloaded" covered both a host over its thread capacity and a host whose
  // health sample was critical. A worker stalled on disk IO at 1% CPU and 8%
  // memory read as "Overloaded" with one slot busy, and the two figures a
  // reader checks next both looked fine.
  it("names the saturated resource rather than calling an IO-stalled host overloaded", async () => {
    setupFetchMock(
      {},
      {},
      {
        summary: { total_workers: 1, idle: 0, busy: 0, degraded: 0, overloaded: 1, capacity_exceeded: 0, health_critical: 1, used_slots: 1, total_slots: 8 },
        workers: [
          {
            key: "storage-io",
            hostname: "worker-io",
            worker_storage_key: "storage-io",
            status: "overloaded",
            critical_dimensions: ["io_pressure"],
            capacity_exceeded: false,
            status_reasons: ["1/8 inferred slots occupied", "IO pressure 86.09% >= 50%"],
            occupancy: { used: 1, total: 8 },
            health: {
              level: "critical",
              reasons: ["IO pressure 86.09% >= 50%"],
              observed_at: "2026-01-01T00:59:00Z",
              cpu_used_percent: 1,
              memory_used_percent: 8,
              io_pressure_some: 86.09
            },
            sparklines: { cpu: [], memory: [], io: [] },
            pools: []
          }
        ]
      }
    )
    renderTimeline("/worker_timeline?tab=live")

    expect(await screen.findByRole("heading", { name: "worker-io" })).toBeInTheDocument()
    expect(screen.getByText("IO saturated")).toBeInTheDocument()
    expect(screen.queryByText("Overloaded")).not.toBeInTheDocument()
  })

  it("still says over capacity when a host holds more work than threads", async () => {
    setupFetchMock(
      {},
      {},
      {
        summary: { total_workers: 1, idle: 0, busy: 0, degraded: 0, overloaded: 1, capacity_exceeded: 1, health_critical: 0, used_slots: 9, total_slots: 3 },
        workers: [
          {
            key: "storage-full",
            hostname: "worker-full",
            worker_storage_key: "storage-full",
            status: "overloaded",
            critical_dimensions: [],
            capacity_exceeded: true,
            status_reasons: ["9/3 inferred slots occupied", "capacity exceeded"],
            occupancy: { used: 9, total: 3 },
            health: { level: "ok", reasons: [], observed_at: "2026-01-01T00:59:00Z", cpu_used_percent: 70, memory_used_percent: 50, io_pressure_some: 2 },
            sparklines: { cpu: [], memory: [], io: [] },
            pools: []
          }
        ]
      }
    )
    renderTimeline("/worker_timeline?tab=live")

    expect(await screen.findByRole("heading", { name: "worker-full" })).toBeInTheDocument()
    expect(screen.getByRole("article")).toHaveTextContent("Over capacity")
  })

  it("uses the shared FilterBar on Live Workers and refetches with selected status", async () => {
    const calls = setupFetchMock()
    renderTimeline("/worker_timeline?tab=live")

    await screen.findByRole("heading", { name: "worker-a" })
    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    fireEvent.click(screen.getByRole("button", { name: "Status list" }))
    fireEvent.click(screen.getByRole("button", { name: "Overloaded" }))

    await waitFor(() => {
      const liveCalls = calls.filter((url) => url.startsWith("/api/v1/app/admin/worker_timeline/live") && url.includes("q="))
      expect(decodeQ(liveCalls.at(-1) || "")).toEqual({ and: [{ field: "status", op: "is_one_of", value: ["overloaded"] }] })
    })
  })
})

describe("WorkerTimeline waterfall (micro) view", () => {
  afterEach(() => {
    vi.restoreAllMocks()
  })

  it("renders one lane per step with its run spans", async () => {
    setupFetchMock()
    renderTimeline("/worker_timeline/workflow?id=501")

    expect(await screen.findByText("prepare · iteration 1")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "JOB-42" })).toHaveAttribute("href", "/jobs/42")
    expect(screen.getByRole("link", { name: "WF-501" })).toHaveAttribute("href", "/jobs/42?tab=workflows#workflow-501")
    expect(screen.getByText("initial · running")).toBeInTheDocument()
    expect(screen.getByText("implement · iteration 1")).toBeInTheDocument()
    expect(screen.getByRole("img", { name: "Run #9001 · succeeded" })).toBeInTheDocument()
  })

  it("keeps job and workflow links inside the active app-shell route prefix", async () => {
    setupFetchMock()
    renderTimeline("/app-shell/worker_timeline/workflow?id=501")

    await screen.findByText("prepare · iteration 1")
    expect(screen.getByRole("link", { name: "JOB-42" })).toHaveAttribute("href", "/app-shell/jobs/42")
    expect(screen.getByRole("link", { name: "WF-501" })).toHaveAttribute("href", "/app-shell/jobs/42?tab=workflows#workflow-501")
  })

  it("shows a 'not started' marker for a step with no started run, not a bar", async () => {
    setupFetchMock()
    renderTimeline("/worker_timeline/workflow?id=501")

    await screen.findByText("prepare · iteration 1")
    expect(screen.getByRole("button", { name: "Not started" })).toBeInTheDocument()
  })

  it("reuses the workflow's blocked-reason explanation as the tooltip for a not-yet-started step", async () => {
    setupFetchMock()
    renderTimeline("/worker_timeline/workflow?id=501")

    const marker = await screen.findByRole("button", { name: "Not started" })
    fireEvent.mouseEnter(marker)

    const tooltip = await screen.findByRole("tooltip")
    expect(tooltip).toHaveTextContent("implement · iteration 1")
    expect(tooltip).toHaveTextContent("Blocked: provider_availability")
  })

  it("shows a run tooltip with id, status, and duration on hover", async () => {
    setupFetchMock()
    renderTimeline("/worker_timeline/workflow?id=501")

    const run = await screen.findByRole("img", { name: "Run #9001 · succeeded" })
    fireEvent.mouseEnter(run)

    const tooltip = await screen.findByRole("tooltip")
    expect(tooltip).toHaveTextContent("Run #9001")
    expect(tooltip).toHaveTextContent("succeeded")
    expect(tooltip).toHaveTextContent("2m 0s")
  })

  it("skips the time axis and shows every step as not-started when the workflow itself hasn't started", async () => {
    setupFetchMock(
      {},
      {
        workflow: {
          id: 501,
          slug: "WF-501",
          job_id: 42,
          job_slug: "JOB-42",
          job_path: "/jobs/42",
          workflow_path: "/jobs/42?tab=workflows#workflow-501",
          trigger_kind: "initial",
          status: "queued",
          started_at: null,
          finished_at: null,
          worker_storage_key: null,
          queue_role: null,
          hostname: null,
          pid: null,
          blocked: {
            blocked_reason: "provider_availability",
            blocked_since: null,
            blocked_details: {},
            next_check_at: null,
            available: true,
            historical: false
          }
        },
        steps: [
          {
            id: 901,
            kind: "prepare",
            status: "queued",
            position: 0,
            iteration: 1,
            started_at: null,
            finished_at: null,
            worker_storage_key: null,
            queue_role: null,
            hostname: null,
            pid: null,
            runs: [],
            blocked: {
              blocked_reason: "provider_availability",
              blocked_since: null,
              blocked_details: {},
              next_check_at: null,
              available: true,
              historical: false
            }
          }
        ]
      }
    )
    renderTimeline("/worker_timeline/workflow?id=501")

    expect(await screen.findByText("This workflow hasn't started running yet. Hover a step below to see why.")).toBeInTheDocument()
    expect(screen.queryAllByText(/^\d{1,2}:\d{2}(?: [AP]M)?$/)).toHaveLength(0)
    expect(screen.getByRole("button", { name: "Not started" })).toBeInTheDocument()
  })

  it("shows a message when no workflow id is present in the URL", async () => {
    setupFetchMock()
    renderTimeline("/worker_timeline/workflow")

    expect(await screen.findByText("No workflow selected.")).toBeInTheDocument()
  })
})
