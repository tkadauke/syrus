import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import type { DashboardJobItem, DashboardPayload } from "../api/dashboard"
import { DashboardTable } from "./Dashboard"

const originalMatchMedia = Object.getOwnPropertyDescriptor(window, "matchMedia")

function jobItem(overrides: Partial<DashboardJobItem> = {}): DashboardJobItem {
  const id = overrides.id ?? 1
  return {
    type: "job",
    id,
    kind: "direct",
    title: `Job ${id}`,
    state: "approved",
    summary_state: "approved",
    closure_reason: null,
    validity: "valid",
    priority: "medium",
    agent_provider: "codex",
    total_cost_usd: null,
    issue_number: null,
    issue_url: null,
    branch_name: null,
    pr_number: 100 + id,
    active_workflow_trigger_kind: null,
    latest_workflow_id: null,
    latest_workflow_trigger_kind: null,
    pr_url: null,
    latest_workflow_state: "approved",
    landing_queue_position: id,
    landing_queue_blocked_reason: null,
    landing_queue_wait_reason: null,
    landing_queue_entry_key: `job:${id}`,
    blocked_reason: null,
    created_at: null,
    updated_at: null,
    started_at: null,
    finished_at: null,
    approved_at: "2026-08-04T12:00:00Z",
    owner_user_id: null,
    owner_user: null,
    claimed_at: null,
    claimed_by_user: null,
    claimed_by_current_user: false,
    dependencies_overridden_at: null,
    last_feedback_addressed_at: null,
    last_seen_comment_at: null,
    pr_mergeable_checked_at: null,
    commits_behind_base: null,
    workflows_count: 1,
    repository: { id: 1, slug: "acme/widgets", repository_path: "/repositories/1", multiple_members: false },
    epic: null,
    owner_badge: null,
    tags: [],
    source_chat: null,
    needs_attention: false,
    needs_attention_reason: null,
    start_blocked_reason: null,
    start_blocked_at: null,
    paths: { job_path: `/jobs/${id}` },
    ...overrides
  }
}

function buildPayload(items: DashboardJobItem[], overrides: Partial<DashboardPayload> = {}): DashboardPayload {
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
      sort: { column: "landing_queue_position", direction: "asc" },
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
      sort_columns: ["landing_queue_position", "created_at"],
      sort_directions: ["asc", "desc"],
      columns: {
        required: [
          { key: "checkbox", title: "Checkbox" },
          { key: "landing_queue_position", title: "Queue" },
          { key: "issue", title: "Issue" }
        ],
        optional: [{ key: "commits_behind_base", title: "Behind" }]
      },
      kanban_lanes: [],
      filter_schema: [],
      filter_suggestions: []
    },
    landing_queue: { visible: true, paused: false, toggle_path: "", entries: [] },
    ownership: { scope: "mine", owner_id: null, team_user_count: 1, badges_visible: false },
    smart_folders: [
      {
        id: 7,
        name: "Landing queue",
        key: "landing_queue",
        kind: "builtin",
        position: 1,
        subject_type: "job",
        visibility: "when_present",
        count: items.length,
        active: true,
        attention_preset: "landing_queue",
        path: "/dashboard/jobs?smart_folder_id=7"
      }
    ],
    active_smart_folder_id: 7,
    active_smart_folder_filter: {},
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
    },
    ...overrides
  }
}

function renderTable(items: DashboardJobItem[], payloadOverrides: Partial<DashboardPayload> = {}) {
  return render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter>
        <DashboardTable payload={buildPayload(items, payloadOverrides)} prefix="" setupStatus={null} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function mockDesktopMediaQuery(matches: boolean) {
  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn().mockImplementation((query: string) => ({
      matches,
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

describe("landing queue status column", () => {
  beforeEach(() => {
    Object.assign(navigator, {
      clipboard: { writeText: vi.fn().mockResolvedValue(undefined) }
    })
  })

  afterEach(() => {
    if (originalMatchMedia) {
      Object.defineProperty(window, "matchMedia", originalMatchMedia)
    } else {
      Reflect.deleteProperty(window, "matchMedia")
    }
  })

  it("renders ordinary queue waits with neutral styling under Queue", () => {
    renderTable([
      jobItem({
        id: 1,
        landing_queue_wait_reason: { key: "waiting_epic_merge_train" },
        landing_queue_entry_key: "epic:1"
      })
    ])

    expect(screen.getByText("Queue")).toBeInTheDocument()
    expect(screen.queryByText("Queue status")).not.toBeInTheDocument()
    const status = screen.getByText("Waiting for Epic merge-train").closest("[data-status-pill]")
    expect(status?.className).toContain("bg-neutral-surface")
    expect(status?.className).not.toContain("bg-danger-surface")
  })

  it("labels active Epic train member rows as waiting inside the active train", () => {
    renderTable([
      jobItem({
        id: 1,
        state: "landing",
        summary_state: "landing",
        landing_queue_wait_reason: { key: "waiting_active_epic_merge_train" },
        landing_queue_entry_key: "epic:1"
      })
    ])

    const status = screen.getByText("Waiting in active Epic merge-train").closest("[data-status-pill]")
    expect(status?.className).toContain("bg-neutral-surface")
    expect(status?.className).not.toContain("bg-danger-surface")
  })

  it("labels blocked job bundles as waiting behind the active merge train on desktop", () => {
    renderTable([
      jobItem({
        id: 2,
        state: "landing",
        summary_state: "landing",
        landing_queue_wait_reason: { key: "waiting_active_merge_train" },
        landing_queue_entry_key: "job_bundle:12"
      })
    ])

    const status = screen.getByText("Job bundle waiting for active merge train").closest("[data-status-pill]")
    expect(status?.className).toContain("bg-neutral-surface")
    expect(status?.className).not.toContain("bg-danger-surface")
  })

  it("labels blocked job bundles as waiting behind the active merge train on mobile", () => {
    mockDesktopMediaQuery(false)

    renderTable([
      jobItem({
        id: 2,
        state: "landing",
        summary_state: "landing",
        landing_queue_wait_reason: { key: "waiting_active_merge_train" },
        landing_queue_entry_key: "job_bundle:12"
      })
    ])

    const article = screen.getByRole("article", { name: "Job 2" })
    expect(article).toHaveTextContent("landing")
    expect(article).toHaveTextContent("Job bundle waiting for active merge train")
    const status = screen.getByText("Job bundle waiting for active merge train").closest("[data-status-pill]")
    expect(status?.className).toContain("bg-neutral-surface")
    expect(status?.className).not.toContain("bg-danger-surface")
  })

  it("explains a wait for multiple prerequisite branches", () => {
    mockDesktopMediaQuery(false)
    renderTable([jobItem({ id: 1, state: "queued", blocked_reason: { key: "waiting_for_combined_branch" } })])
    expect(screen.getByRole("article", { name: "Job 1" })).toHaveTextContent("Waiting for a branch that includes all prerequisite changes")
  })

  it("renders the implementation and upstream Epic waits with copyable identifiers", () => {
    mockDesktopMediaQuery(false)
    renderTable([
      jobItem({ id: 1, state: "queued", blocked_reason: { key: "waiting_for_implementation", params: { slug: "JOB-42" } } }),
      jobItem({ id: 2, state: "queued", blocked_reason: { key: "waiting_on_epic", params: { slug: "EPIC-7" } } })
    ])
    expect(screen.getByRole("article", { name: "Job 1" })).toHaveTextContent("Waiting for JOB-42 to finish implementation")
    expect(screen.getByRole("article", { name: "Job 2" })).toHaveTextContent("Waiting for EPIC-7 to complete")
    expect(screen.getByRole("button", { name: "Copy JOB-42 to clipboard" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Copy EPIC-7 to clipboard" })).toBeInTheDocument()
  })

  it("renders slug params in landing queue waits as copyable buttons", async () => {
    renderTable([
      jobItem({
        id: 1,
        landing_queue_wait_reason: { key: "waiting_to_merge", params: { slug: "JOB-1234" } }
      })
    ])

    const button = screen.getByRole("button", { name: "Copy JOB-1234 to clipboard" })
    expect(button).toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "JOB-1234" })).not.toBeInTheDocument()

    fireEvent.click(button)
    expect(navigator.clipboard.writeText).toHaveBeenCalledWith("JOB-1234")
    await waitFor(() => expect(button).toHaveAttribute("title", "Copied"))
  })

  it("renders raw workflow and work-unit slugs in queue waits as copyable buttons", () => {
    renderTable([
      jobItem({
        id: 1,
        landing_queue_wait_reason: "active rebase workflow WF-10 and active work unit WU-22"
      })
    ])

    expect(screen.getByRole("button", { name: "Copy WF-10 to clipboard" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Copy WU-22 to clipboard" })).toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "WF-10" })).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "WU-22" })).not.toBeInTheDocument()
  })

  it("shows copyable landing queue wait slugs on mobile job cards", () => {
    mockDesktopMediaQuery(false)

    renderTable([
      jobItem({
        id: 1,
        landing_queue_wait_reason: "active rebase workflow WF-10 and active work unit WU-22"
      })
    ])

    expect(screen.queryByText("Queue status")).not.toBeInTheDocument()
    expect(screen.getByRole("article", { name: "Job 1" })).toHaveTextContent("active rebase workflow")
    expect(screen.getByRole("button", { name: "Copy WF-10 to clipboard" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Copy WU-22 to clipboard" })).toBeInTheDocument()

    const status = screen.getByRole("button", { name: "Copy WF-10 to clipboard" }).closest("[data-status-pill]")
    expect(status).toHaveClass("whitespace-normal", "flex-wrap", "max-w-full")
    expect(status).not.toHaveClass("whitespace-nowrap")
  })

  it("truncates long blocked-reason pills in the compact Queue column with a full-text tooltip", () => {
    renderTable([
      jobItem({
        id: 2,
        landing_queue_blocked_reason: { key: "ci_repair_no_effective_change", params: { slug: "JOB-2" } },
        landing_queue_wait_reason: null
      })
    ])

    const status = screen.getByText("CI repair made no effective change and checks are still failing on").closest("[data-status-pill]")
    expect(status).toHaveClass("max-w-[14rem]", "whitespace-nowrap")
    expect(status).toHaveAttribute("title", "CI repair made no effective change and checks are still failing on JOB-2")
  })

  it.each([
    ["evidence_warning_pending", "Landing held: visual review approved without usable screenshots"],
    ["landing_paused", "Landing paused"]
  ])("renders the cautionary %s blocker with warning styling", (key, label) => {
    renderTable([
      jobItem({
        id: 2,
        landing_queue_blocked_reason: { key },
        landing_queue_wait_reason: null
      })
    ])

    const status = screen.getByText(label).closest("[data-status-pill]")
    expect(status?.className).toContain("bg-warning-surface")
    expect(status?.className).not.toContain("bg-danger-surface")
  })

  it.each([
    ["active_workflow", "Active workflow"],
    ["auto_retry_backoff", "Auto-retry backoff"],
    ["blocked_by_active_landing_unit", "Blocked by active landing unit"],
    ["epic_sibling_implementation_active", "Epic sibling implementation active"],
    ["epic_wide_workflow_active", "Epic-wide workflow active"],
    ["preempted", "Preempted"],
    ["pr_checks_pending", "PR checks pending on"],
    ["queued_in_bundle", "Queued in bundle"],
    ["urgent_job_active", "Urgent job active"],
    ["waiting_active_merge_train", "Job bundle waiting for active merge train"],
    ["waiting_rebase_slot", "Waiting for a rebase slot"]
  ])("renders the neutral %s blocker with informational styling", (key, label) => {
    renderTable([
      jobItem({
        id: 3,
        landing_queue_blocked_reason: { key, params: { slug: "JOB-3" } },
        landing_queue_wait_reason: null
      })
    ])

    const status = screen.getByText(label, { exact: false }).closest("[data-status-pill]")
    expect(status?.className).toContain("bg-info-surface")
    expect(status?.className).not.toContain("bg-danger-surface")
  })

  it.each([
    ["approval_not_satisfied", "Delivery approval no longer satisfied"],
    ["dependency_approval_withdrawn", "Dependency approval withdrawn"],
    ["dependency_failed", "Dependency failed"],
    ["pr_checks_failing", "PR checks failing on"],
    ["review_requested_changes", "Review requested changes"],
    ["unapplied_chat_feedback", "Chat feedback was cancelled before it was pushed"]
  ])("renders the problem %s blocker with danger styling", (key, label) => {
    renderTable([
      jobItem({
        id: 4,
        landing_queue_blocked_reason: { key, params: { slug: "JOB-4" } },
        landing_queue_wait_reason: null
      })
    ])

    const status = screen.getByText(label, { exact: false }).closest("[data-status-pill]")
    expect(status?.className).toContain("bg-danger-surface")
    expect(status?.className).not.toContain("bg-warning-surface")
  })

  it("renders a neutral string reason with informational styling", () => {
    renderTable([
      jobItem({
        id: 5,
        landing_queue_blocked_reason: "Merge train queued: urgent job active",
        landing_queue_wait_reason: null
      })
    ])

    const status = screen.getByText("Merge train queued: urgent job active").closest("[data-status-pill]")
    expect(status?.className).toContain("bg-info-surface")
    expect(status?.className).not.toContain("bg-danger-surface")
  })

  it("keeps an error string reason styled as a problem", () => {
    renderTable([
      jobItem({
        id: 6,
        landing_queue_blocked_reason: "Landing state drift: no active workflow",
        landing_queue_wait_reason: null
      })
    ])

    const status = screen.getByText("Landing state drift: no active workflow").closest("[data-status-pill]")
    expect(status?.className).toContain("bg-danger-surface")
    expect(status?.className).not.toContain("bg-warning-surface")
  })

  it("renders blocked-folder reasons with copyable slug buttons", () => {
    renderTable(
      [
        jobItem({
          id: 9,
          blocked_reason: { key: "pr_checks_failing", params: { slug: "EPIC-7" } }
        })
      ],
      {
        active_smart_folder_id: 8,
        controls: {
          ...buildPayload([]).controls,
          columns: {
            required: [
              { key: "checkbox", title: "Checkbox" },
              { key: "blocked_reason", title: "Blocked reason" },
              { key: "issue", title: "Issue" }
            ],
            optional: []
          }
        },
        preferences: {
          ...buildPayload([]).preferences,
          sort: { column: "created_at", direction: "desc" }
        },
        smart_folders: [
          {
            id: 8,
            name: "Blocked",
            key: "blocked",
            kind: "builtin",
            position: 1,
            subject_type: "job",
            visibility: "when_present",
            count: 1,
            active: true,
            attention_preset: "blocked",
            path: "/dashboard/jobs?smart_folder_id=8"
          }
        ],
        active_smart_folder_filter: {}
      }
    )

    expect(screen.getByText("PR checks failing on")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Copy EPIC-7 to clipboard" })).toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "EPIC-7" })).not.toBeInTheDocument()
  })

  it("does not render commits-behind state inside Queue", () => {
    renderTable([
      jobItem({
        id: 6,
        commits_behind_base: 12,
        landing_queue_position: 1
      })
    ])

    expect(screen.queryByText("12 behind")).not.toBeInTheDocument()
  })

  it("shows a pending override badge when an override was granted but not yet used", () => {
    renderTable([
      jobItem({
        id: 3,
        landing_queue_blocked_reason: { key: "landing_paused" },
        landing_blocker_override_requested_at: "2026-08-10T09:00:00Z",
        landing_blocker_override_requested_by: { id: 9, name: "Ada Admin", email_address: "ada@example.com" },
        landing_blocker_override_used_at: null
      })
    ])

    const badge = screen.getByText("Override granted")
    expect(badge.closest("[data-status-pill]")?.className).toContain("bg-warning-surface")
    expect(badge.closest("[data-status-pill]")).toHaveAttribute("title", "Granted by Ada Admin at 2026-08-10T09:00:00Z")
  })

  it("shows a used override badge once the one-shot override has been consumed", () => {
    renderTable([
      jobItem({
        id: 4,
        landing_blocker_override_requested_at: "2026-08-10T09:00:00Z",
        landing_blocker_override_requested_by: { id: 9, name: "Ada Admin", email_address: "ada@example.com" },
        landing_blocker_override_used_at: "2026-08-10T09:05:00Z"
      })
    ])

    const badge = screen.getByText("Override used")
    expect(badge.closest("[data-status-pill]")?.className).toContain("bg-neutral-surface")
  })

  it("does not show an override badge when no override was ever requested", () => {
    renderTable([jobItem({ id: 5 })])

    expect(screen.queryByText("Override granted")).not.toBeInTheDocument()
    expect(screen.queryByText("Override used")).not.toBeInTheDocument()
  })

  it("renders the landing queue summary when the backend reports a stuck queue", () => {
    renderTable([jobItem({ id: 6 })], {
      landing_queue: {
        visible: true,
        paused: false,
        toggle_path: "",
        entries: [],
        status: {
          tone: "danger",
          title: "Landing queue is stopped on JOB-6.",
          summary: "WF-10 failed: Prepare workspace failed. Retry the failed step after reviewing the workflow output.",
          links: [
            { label: "JOB-6", path: "/jobs/6" },
            { label: "WF-10", path: "/jobs/6?tab=workflows#workflow-10" }
          ]
        }
      }
    })

    expect(screen.getByRole("status")).toHaveTextContent("Landing queue is stopped on JOB-6.")
    expect(screen.getByRole("link", { name: "WF-10" })).toHaveAttribute("href", "/jobs/6?tab=workflows#workflow-10")
  })

  it("uses semantic info tokens for neutral landing queue summaries", () => {
    renderTable([jobItem({ id: 8 })], {
      landing_queue: {
        visible: true,
        paused: false,
        toggle_path: "",
        entries: [],
        status: {
          tone: "info",
          title: "Landing queue is waiting.",
          summary: "Approved jobs will land once current work finishes."
        }
      }
    })

    const status = screen.getByRole("status")
    expect(status.className).toContain("border-info/30")
    expect(status.className).toContain("bg-info/10")
    expect(status.className).toContain("text-info")
    expect(status.className).not.toMatch(/\b(?:border|bg|text)-blue-/)
  })

  it("does not render a landing queue summary when none is provided", () => {
    renderTable([jobItem({ id: 7 })])

    expect(screen.queryByRole("status")).not.toBeInTheDocument()
  })
})
