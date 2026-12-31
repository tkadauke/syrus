import { fireEvent, render, screen, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { DashboardJobItem, DashboardPayload } from "../api/dashboard"
import { DashboardTable } from "./Dashboard"

function mobileJobItem(overrides: Partial<DashboardJobItem> = {}): DashboardJobItem {
  return {
    id: 3,
    priority: "medium",
    type: "job",
    epic: null,
    landing_queue_entry_key: null,
    title: "Job 3",
    title_pending: false,
    needs_attention: false,
    owner_badge: null,
    pr_number: null,
    pr_url: null,
    summary_state: "succeeded",
    active_workflow_trigger_kind: null,
    repository: { id: 1, slug: "owner/repo", repository_path: "/repos/1" },
    paths: { job_path: "/jobs/3", source_path: "/jobs/3" },
    approved_at: "2026-07-31T12:00:00Z",
    created_at: "2026-07-31T10:00:00Z",
    started_at: "2026-07-31T11:00:00Z",
    latest_workflow_started_at: "2026-07-31T11:30:00Z",
    last_feedback_addressed_at: null,
    last_seen_comment_at: null,
    kind: "direct",
    source_chat: null,
    state: "succeeded",
    tags: [],
    total_cost_usd: null,
    workflows_count: 2,
    ...overrides
  } as unknown as DashboardJobItem
}

function buildPayload(items: DashboardJobItem[]): DashboardPayload {
  return {
    subject: "job",
    view: "list",
    page: 1,
    per_page: 25,
    total: items.length,
    total_pages: 1,
    counts: { jobs: items.length, epics: 0, workflows: 0 },
    ownership_scope: { scope: "mine", owner_user_id: null, owner_user: null },
    preferences: {
      sort: { column: "priority", direction: "asc" },
      visible_columns: [],
      kanban_lanes: [],
      ownership_scope: "mine",
      owner_user_id: null,
      owner_id: null
    },
    filter: null,
    controls: {
      views: ["list"],
      ownership_scopes: [],
      owners: [],
      sort_columns: ["priority", "created_at"],
      sort_directions: ["asc", "desc"],
      columns: {
        required: [{ key: "priority", title: "Priority" }],
        optional: []
      },
      kanban_lanes: [],
      filter_schema: [],
      filter_suggestions: []
    },
    landing_queue: { visible: false, paused: false, toggle_path: "", entries: [] },
    ownership: { scope: "mine", owner_id: null, team_user_count: 1, badges_visible: false },
    smart_folders: [],
    active_smart_folder_id: null,
    items,
    lanes: [],
    kanban_limit: null,
    paths: {
      dashboard_path: "/dashboard",
      dashboard_jobs_path: "/dashboard/jobs",
      dashboard_epics_path: "/dashboard/epics",
      dashboard_workflows_path: "/dashboard/workflows",
      new_epic_path: "/epics/new",
      new_job_path: "/jobs/new",
      app_dashboard_path: "/api/v1/app/dashboard"
    }
  }
}

function renderTable(items: DashboardJobItem[]) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter>
        <Routes>
          <Route path="/" element={<DashboardTable payload={buildPayload(items)} prefix="" setupStatus={null} />} />
          <Route path="/jobs/3" element={<h1>Job detail</h1>} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

const originalMatchMedia = Object.getOwnPropertyDescriptor(window, "matchMedia")

afterEach(() => {
  vi.restoreAllMocks()
  if (originalMatchMedia) {
    Object.defineProperty(window, "matchMedia", originalMatchMedia)
  } else {
    Reflect.deleteProperty(window, "matchMedia")
  }
})

function mockMobileViewport() {
  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn((query: string) => ({
      matches: false,
      media: query,
      onchange: null,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
      addListener: vi.fn(),
      removeListener: vi.fn(),
      dispatchEvent: vi.fn()
    }))
  })
}

describe("mobile jobs list row", () => {
  it.each([null, 4])("wraps long titles without widening the row (latest workflow %s)", (latestId) => {
    mockMobileViewport()
    const longTitle = "main_grader:e7e0e7b265416479972bc0775728b307ee4ba88e"
    renderTable([mobileJobItem({ title: longTitle, latest_workflow_id: latestId, latest_workflow_state: "succeeded" })])

    const title = screen.getByRole("link", { name: longTitle })
    expect(title).not.toHaveClass("line-clamp-2")
    expect(title).toHaveClass("min-w-0", "max-w-full")
    expect(title.closest("article")).toHaveClass("[overflow-wrap:anywhere]")
    expect(title).toHaveAttribute("title", longTitle)
  })

  it("places an empty track below all metadata and attention cues without repeating the running badge", () => {
    mockMobileViewport()
    renderTable([
      mobileJobItem({
        summary_state: "running",
        latest_workflow_id: 4,
        latest_workflow_state: "running",
        latest_workflow_trigger_kind: "initial",
        latest_workflow_progress: { step: "prepare", completed: 0, total: 6 },
        manual_paused: true
      })
    ])
    const row = screen.getByRole("article")
    const meter = screen.getByRole("progressbar", { name: "Prepare" })
    expect(meter.parentElement).toContainElement(within(row).getByRole("link", { name: "Job 3" }))
    expect(meter.parentElement?.lastElementChild).toBe(meter)
    expect(screen.getByText("Manually paused")).toBeVisible()
    expect(meter).toHaveAttribute("aria-valuenow", "0")
    expect(meter.querySelector(".dashboard-progress-track > div")).toHaveStyle({ width: "0%" })
    expect(row).not.toHaveTextContent(/Prepare|0\/6/)
    expect(screen.getAllByText(/^running$/i)).toHaveLength(1)
    expect(screen.getByText(/^initial$/i)).toBeVisible()
    expect(screen.getByText("JOB-3").closest("div")?.parentElement).toContainElement(within(row).getByRole("time"))
  })

  it("does not render the workflow count", () => {
    mockMobileViewport()
    renderTable([mobileJobItem()])

    expect(screen.queryByText(/workflow/i)).not.toBeInTheDocument()
  })

  it("does not render a redundant approval label for an approved job", () => {
    mockMobileViewport()
    renderTable([mobileJobItem({ approved_at: "2026-07-31T12:00:00Z" })])

    expect(screen.queryByText("Approved")).not.toBeInTheDocument()
  })

  it("does not render a not-approved label", () => {
    mockMobileViewport()
    renderTable([mobileJobItem({ approved_at: null })])

    expect(screen.queryByText("Not approved")).not.toBeInTheDocument()
  })

  it("expands independently and keeps selection, navigation and copying separate", () => {
    mockMobileViewport()
    renderTable([
      mobileJobItem({
        epic: { id: 8, number: 17, display_number: "EPIC-17", path: "/epics/8", jobs_count: 2, landed_jobs_count: 0 },
        source_chat: { chat_id: 9, path: "/chats/9", label: "Chat", chat_title: null, proposal_id: 1, proposal_kind: "job", message_id: null },
        total_cost_usd: 0.4913
      }),
      mobileJobItem({ id: 4, title: "Standalone", kind: "issue" })
    ])
    const first = screen.getByRole("button", { name: "Details for JOB-3" })
    const second = screen.getByRole("button", { name: "Details for JOB-4" })
    const checkbox = screen.getByRole("checkbox", { name: "Select Job 3" })
    expect(screen.queryByText("EPIC-17")).toBeNull()
    expect(screen.queryByText("Direct")).toBeNull()
    expect(screen.getByRole("button", { name: "Copy JOB-3 to clipboard" })).toBeVisible()
    fireEvent.click(checkbox)
    expect(first).toHaveAttribute("aria-expanded", "false")
    fireEvent.click(first)
    expect(checkbox).toBeChecked()
    expect(screen.getByRole("link", { name: "Job 3" })).toHaveAttribute("href", "/jobs/3")
    expect(screen.getByRole("link", { name: "EPIC-17" })).toHaveAttribute("href", "/epics/8")
    expect(screen.getByText("CHAT-9").closest("a")).toHaveAttribute("href", "/chats/9")
    expect(screen.getByText("$0.4913")).toBeVisible()
    expect(screen.getByText("Direct")).toBeVisible()
    expect(second).toHaveAttribute("aria-expanded", "false")
    fireEvent.click(second)
    expect(first).toHaveAttribute("aria-expanded", "true")
    fireEvent.click(first)
    expect(screen.queryByText("EPIC-17")).toBeNull()
    expect(screen.getByText("Issue")).toBeVisible()
    fireEvent.click(screen.getByRole("button", { name: "Clear selection" }))
    expect(checkbox).not.toBeChecked()
    expect(second).toHaveAttribute("aria-expanded", "true")
    fireEvent.click(screen.getByRole("link", { name: "Job 3" }))
    expect(screen.getByRole("heading", { name: "Job detail" })).toBeVisible()
  })

  it("keeps urgent, failed and waiting states visible before expansion", () => {
    mockMobileViewport()
    renderTable([
      mobileJobItem({
        priority: "urgent",
        latest_workflow_id: 2,
        latest_workflow_state: "failed",
        summary_state: "landing",
        has_open_agent_question: true,
        provider_availability: {
          provider: "codex",
          label: "Codex",
          model: null,
          state: "auth_error",
          open: false,
          usage_exhausted: false,
          retry_after: null,
          reason: null,
          message: "Check provider credentials"
        }
      })
    ])
    expect(screen.getByRole("img", { name: "Check provider credentials" })).toBeVisible()
    for (const label of [/^urgent$/i, /^failed$/i, /^landing$/i, /Waiting for your answer/]) expect(screen.getByText(label)).toBeVisible()
  })

  it("falls back to creation time and reveals the same exact time on expansion", () => {
    mockMobileViewport()
    vi.spyOn(Date, "now").mockReturnValue(Date.parse("2026-07-31T10:17:00Z"))
    renderTable([mobileJobItem({ latest_workflow_started_at: null, started_at: null })])
    const age = screen.getByText("17m")
    expect(age).toHaveAttribute("datetime", "2026-07-31T10:00:00Z")
    expect(age).toHaveAccessibleName(age.title)
    fireEvent.click(screen.getByRole("button", { name: "Details for JOB-3" }))
    expect(screen.getByText(age.title)).toBeVisible()
  })

  it("uses the latest workflow's start time instead of the job's own started_at", () => {
    mockMobileViewport()
    renderTable([
      mobileJobItem({
        started_at: "2026-07-31T11:00:00Z",
        created_at: "2026-07-31T10:00:00Z",
        latest_workflow_started_at: "2026-07-31T11:30:00Z"
      })
    ])

    const time = within(screen.getByRole("article", { name: "Job 3" })).getByRole("time")
    expect(time).toHaveAttribute("dateTime", "2026-07-31T11:30:00Z")
  })

  it("falls back to the job's started_at when there is no latest workflow start yet", () => {
    mockMobileViewport()
    renderTable([
      mobileJobItem({
        started_at: "2026-07-31T11:00:00Z",
        created_at: "2026-07-31T10:00:00Z",
        latest_workflow_started_at: null
      })
    ])

    const time = within(screen.getByRole("article", { name: "Job 3" })).getByRole("time")
    expect(time).toHaveAttribute("dateTime", "2026-07-31T11:00:00Z")
  })

  it("renders a single structural metadata line when nothing needs attention", () => {
    mockMobileViewport()
    renderTable([mobileJobItem()])

    const article = screen.getByRole("article", { name: "Job 3" })
    expect(article.querySelectorAll('div[class*="gap-x-1.5"]')).toHaveLength(1)
  })

  it("splits blocked_reason onto a second attention line, below the structural line", () => {
    mockMobileViewport()
    renderTable([mobileJobItem({ blocked_reason: { key: "landing_paused" } })])

    const article = screen.getByRole("article", { name: "Job 3" })
    const rows = article.querySelectorAll('div[class*="gap-x-1.5"]')
    expect(rows).toHaveLength(2)
    expect(rows[0]).not.toHaveTextContent("Landing paused")
    expect(rows[1]).toHaveTextContent("Landing paused")
  })

  it("renders a manual-pause pill on the attention line, not the structural line", () => {
    mockMobileViewport()
    renderTable([mobileJobItem({ manual_paused: true })])

    const article = screen.getByRole("article", { name: "Job 3" })
    const rows = article.querySelectorAll('div[class*="gap-x-1.5"]')
    expect(rows).toHaveLength(2)
    expect(rows[0]).not.toHaveTextContent("Manually paused")
    expect(rows[1]).toHaveTextContent("Manually paused")
  })

  it("explains why an approved external PR job is actionable before retry metadata", () => {
    mockMobileViewport()
    renderTable([
      mobileJobItem({
        kind: "external_pr",
        state: "approved",
        summary_state: "succeeded",
        needs_attention: true,
        needs_attention_reason: "upstream_pr_changes_requested",
        pr_number: 1685,
        pr_url: "https://github.com/owner/repo/pull/1685",
        pr_is_external: true,
        retry_state: {
          classification: "grader_failed",
          classification_label: "Grader failed",
          retryable: true,
          next_auto_retry_at: null,
          retry_attempt_count: 1,
          retry_budget_remaining: 2,
          retry_budget: 3,
          auto_retry_exhausted: false,
          provider_circuit_open: false,
          retry_delayed_until: null,
          retry_delay_reason: null,
          state_label: "Retryable Failure"
        }
      })
    ])

    const article = screen.getByRole("article", { name: "Job 3" })
    expect(article).toHaveTextContent("External")
    expect(article).toHaveTextContent("Changes requested")
    expect(article).toHaveTextContent("Retryable Failure")

    const attentionLine = screen.getByText("Changes requested").closest('div[class*="gap-x-1.5"]')
    expect(attentionLine).not.toBeNull()
    expect(attentionLine?.textContent?.indexOf("Changes requested")).toBeLessThan(attentionLine?.textContent?.indexOf("Retryable Failure") ?? -1)
  })

  it("surfaces unapplied chat feedback as an attention reason", () => {
    mockMobileViewport()
    renderTable([mobileJobItem({ needs_attention: true, needs_attention_reason: "unapplied_chat_feedback" })])

    expect(screen.getByRole("article", { name: "Job 3" })).toHaveTextContent("Unapplied chat feedback")
  })

  it("explains approved external PR jobs that are actionable because of unread feedback", () => {
    mockMobileViewport()
    renderTable([
      mobileJobItem({
        kind: "external_pr",
        state: "approved",
        summary_state: "succeeded",
        needs_attention: false,
        needs_attention_reason: null,
        last_feedback_addressed_at: "2026-07-31T11:00:00Z",
        last_seen_comment_at: "2026-07-31T12:00:00Z",
        pr_number: 3644,
        pr_url: "https://github.com/owner/repo/pull/3644",
        pr_is_external: true,
        retry_state: {
          classification: "grader_failed",
          classification_label: "Grader failed",
          retryable: true,
          next_auto_retry_at: null,
          retry_attempt_count: 1,
          retry_budget_remaining: 2,
          retry_budget: 3,
          auto_retry_exhausted: false,
          provider_circuit_open: false,
          retry_delayed_until: null,
          retry_delay_reason: null,
          state_label: "Retryable Failure"
        }
      })
    ])

    const article = screen.getByRole("article", { name: "Job 3" })
    expect(article).toHaveTextContent("External")
    expect(article).toHaveTextContent("Unread PR feedback")
    expect(article).toHaveTextContent("Retryable Failure")

    const attentionLine = screen.getByText("Unread PR feedback").closest('div[class*="gap-x-1.5"]')
    expect(attentionLine).not.toBeNull()
    expect(attentionLine?.textContent?.indexOf("Unread PR feedback")).toBeLessThan(attentionLine?.textContent?.indexOf("Retryable Failure") ?? -1)
  })
})
