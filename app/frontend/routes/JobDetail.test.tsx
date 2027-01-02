import { ActionScope, useActionContext } from "../actions/ActionScope"
import { jsonResponse } from "../testSupport"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter, Route, Routes, useLocation, useNavigate } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { BootstrapPayload } from "../api/bootstrap"
import type { JobDetailPayload, JobRun, JobSourceDiffPayload, JobSourcePayload, JobStep, JobWorkflow } from "../api/jobs"
import type { TypedArtifact } from "../api/artifacts"
import { BugReportContext } from "../lib/bugReportContext"
import type { BugReportOptionalAttachment } from "../lib/bugReportOptionalAttachments"
import { ShortcutsProvider } from "../contexts/ShortcutsContext"
import { ShortcutsHelpModal } from "../components/ShortcutsHelpModal"
import { Page } from "../components/ui"
import { TypedArtifactPanel } from "../components/artifacts/TypedArtifactPanel"
import { FeedbackHistoryPanel, JobDetailRoute, JobDetailView, TestPlanPanel } from "./JobDetail"
import { StepAdversarialReviewPanel, StepSecurityReviewPanel, StepVisualReviewPanel } from "./jobDetail/WorkflowGraph"
import { VisualEvidenceGallery } from "./jobDetail/ReviewWorkspace"
import { readJobNavigationContext, storeJobNavigationContext, type JobNavigationContext } from "../lib/jobNavigationContext"

// Give feedback / Request changes / secondary triage actions now live in the
// header's "..." overflow menu (only the single most important action stays
// on the header itself), so exercising them means opening the menu first.
function openOverflowMenu() {
  fireEvent.click(screen.getByRole("button", { name: "More actions" }))
}

describe("VisualEvidenceGallery", () => {
  const captured = {
    id: "evidence-1",
    workflow_id: 9,
    run_id: 34,
    sequence: 2,
    status: "draft" as const,
    captured_at: "2026-11-04T10:00:00.000Z",
    page: { path: "/dashboard", title: "Dashboard" },
    viewport: { width: 390, height: 844 },
    submission_failed: true,
    original_url: "/api/v1/app/jobs/1/visual_evidence/evidence-1",
    thumbnail_url: "/api/v1/app/jobs/1/visual_evidence/evidence-1/thumbnail"
  }

  it("defaults to curated evidence and previews retained captures in a modal", () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <VisualEvidenceGallery approved gallery={{ captured_count: 1, submitted_count: 0, screenshots: [captured] }} />
      </QueryClientProvider>
    )

    expect(screen.getByText("Approved without curated evidence.")).toBeInTheDocument()
    expect(screen.queryByRole("img", { name: "Dashboard" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "View captured screenshots" }))
    const thumbnail = screen.getByRole("img", { name: "Dashboard" })
    expect(thumbnail).toHaveAttribute("src", captured.thumbnail_url)
    expect(thumbnail).toHaveClass("max-h-72", "max-w-full")
    expect(thumbnail.closest("figure")).toHaveClass("max-w-lg")
    expect(thumbnail.closest("button")).not.toBeNull()
    expect(screen.getByText("Submission failed; capture retained")).toBeInTheDocument()
    expect(screen.getByText(/#2 · 390×844/)).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Dashboard" }))
    const preview = screen.getByRole("dialog", { name: "Preview of Dashboard" })
    expect(within(preview).getByRole("img", { name: "Dashboard" })).toHaveAttribute("src", captured.original_url)
    expect(within(preview).getByRole("link", { name: "Open raw" })).toHaveAttribute("href", captured.original_url)
    expect(within(preview).getByRole("link", { name: "Open raw" })).toHaveAttribute("target", "_blank")

    fireEvent.click(within(preview).getByRole("button", { name: "Close preview" }))
    expect(screen.queryByRole("dialog", { name: "Preview of Dashboard" })).not.toBeInTheDocument()
  })

  it("renders nothing when approved with no captures and no visual artifacts", () => {
    const { container } = render(<VisualEvidenceGallery approved gallery={{ captured_count: 0, submitted_count: 0, screenshots: [] }} />)
    expect(container).toBeEmptyDOMElement()
    expect(screen.queryByText("Visual evidence")).not.toBeInTheDocument()
  })

  it("mounts bounded thumbnails for a large gallery and replaces the sole original during navigation", () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const screenshots = Array.from({ length: 11 }, (_, index) => ({
      ...captured,
      id: `evidence-${index + 1}`,
      sequence: index + 1,
      status: "submitted" as const,
      page: { path: `/capture-${index + 1}`, title: `Capture ${index + 1}` },
      original_url: `/original-${index + 1}.png`,
      thumbnail_url: `/thumbnail-${index + 1}.png`
    }))
    render(
      <QueryClientProvider client={client}>
        <VisualEvidenceGallery approved gallery={{ captured_count: 11, submitted_count: 11, screenshots }} />
      </QueryClientProvider>
    )

    expect(screen.getAllByRole("img")).toHaveLength(11)
    expect(screen.getAllByRole("img").map((image) => image.getAttribute("src"))).toEqual(screenshots.map((shot) => shot.thumbnail_url))

    fireEvent.click(screen.getByRole("button", { name: "Capture 1" }))
    let dialog = screen.getByRole("dialog", { name: "Preview of Capture 1" })
    expect(within(dialog).getAllByRole("img")).toHaveLength(1)
    expect(within(dialog).getByRole("img")).toHaveAttribute("src", "/original-1.png")

    fireEvent.click(within(dialog).getByRole("button", { name: "Next evidence" }))
    dialog = screen.getByRole("dialog", { name: "Preview of Capture 2" })
    expect(within(dialog).getAllByRole("img")).toHaveLength(1)
    expect(within(dialog).getByRole("img")).toHaveAttribute("src", "/original-2.png")
    expect(screen.queryByRole("img", { name: "Capture 1" })?.closest("[role=dialog]")).toBeNull()
  })
})

function buildBootstrap(seenTours: string[] = []): BootstrapPayload {
  return {
    v: 1,
    current_user: {
      id: 1,
      email_address: "test@example.com",
      display_name: "Test User",
      admin: false,
      role: "developer",
      agent_provider: "claude",
      chat_provider: null,
      theme: "light",
      locale: "en",
      seen_tours: seenTours
    },
    team_user_count: 1,
    app: {
      revision: "abc123",
      revision_url: null,
      version: null,
      built_at: null,
      bug_report_mode: null,
      report_issue_repo_slug: "owner/repo"
    },
    setup: null,
    public: {
      first_signup: false,
      signups_open: false,
      signup_path: "/session/new",
      sign_in_path: "/session/new",
      docs_url: "https://docs.example.com",
      evaluation_url: "https://example.com"
    },
    unread_notifications_count: 0,
    csrf_token: "test-token",
    feature_flags: {}
  }
}

describe("JobDetailView", () => {
  afterEach(() => {
    vi.restoreAllMocks()
  })

  it("renders summary route panels with shared section surfaces and dense readable content", () => {
    const { container } = renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          branch_name: "syrus/direct-1-with-a-long-branch-name-that-should-not-break-layout",
          total_cost_usd: 0.1234,
          billed_runs_count: 2
        },
        summary: {
          run_id: 1,
          text: "Implemented operational surfaces with readable logs.",
          finished_at: "2026-08-01T12:00:00Z"
        },
        test_plan: {
          workflow_id: 1,
          steps: ["Open the workflow tab and inspect long log output.", "Open the chat tool card and copy raw details."],
          notes: "Use light and dark themes."
        }
      })
    )

    const summarySection = screen.getByRole("heading", { name: "Agent summary" }).closest("section")
    expect(summarySection).toHaveClass("rounded-[var(--radius-panel)]", "border-border", "bg-surface")

    const detailsSection = screen.getByRole("heading", { name: "Details" }).closest("section")
    expect(detailsSection).toHaveClass("rounded-[var(--radius-panel)]", "border-border", "bg-surface")

    expect(screen.getByText("Implemented operational surfaces with readable logs.")).toBeInTheDocument()
    expect(screen.getByText("Open the workflow tab and inspect long log output.")).toBeInTheDocument()
    expect(screen.getByLabelText("Priority")).toHaveClass("bg-surface", "text-text-primary")
    const header = container.querySelector("header")
    expect(header).not.toBeNull()
    expect(within(header!).queryByRole("link", { name: "$0.1234" })).not.toBeInTheDocument()
    expect(within(detailsSection!).getByRole("link", { name: "$0.1234" })).toHaveAttribute("href", "/app-shell/insights/spending")
    expect(container.querySelectorAll("section.bg-surface").length).toBeGreaterThanOrEqual(2)
  })

  it("renders execution configuration as immutable values without hiding read-only details", () => {
    renderJobDetail(
      jobPayload({
        actions: {
          ...jobPayload().actions,
          can_manage_execution: false,
          can_review: true,
          can_claim: true,
          can_approve: true
        },
        job: { ...baseJob(), priority: "high", stack_base: "main" }
      })
    )

    expect(screen.queryByRole("combobox", { name: "Priority" })).not.toBeInTheDocument()
    expect(screen.getByText("high")).toBeInTheDocument()
    expect(screen.getByText("main")).toBeInTheDocument()
    expect(screen.getByRole("heading", { name: "Routing for this job" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Add dependency" })).not.toBeInTheDocument()
  })

  it("shows authorization requests associated with the Job", () => {
    renderJobDetail(
      jobPayload({
        authorization_requests: [
          {
            id: 12,
            state: "pending",
            actionable: true,
            requested_by: "agent",
            runtime_role: "implementer",
            checkpoint_state: "waiting",
            non_actionable_reason: null,
            purpose: "Publish scheduled update",
            presentation: { statement: "Publish a scheduled update", agent: "Agent", origin: "Job: Ship it" },
            created_at: "2026-11-01T12:00:00Z",
            origin: { type: "Job", id: 1, label: "JOB-1" },
            subject: { type: "User", id: 1, label: "Agent" },
            repository: null,
            items: [
              {
                id: 1,
                kind: "operation",
                capability: "records.write@v1",
                operation: "records.write/publish@v1",
                state: "pending",
                resource_type: "job",
                resource_scope: { job_id: 1 },
                arguments: {},
                effects: ["external_write"],
                risk: "medium",
                purpose: "Publish scheduled update",
                policy_chain: [],
                decisive_rule: { policy: "ask" },
                requested_durations: ["job"],
                selected_duration: null,
                decision_reason: null,
                decided_at: null
              }
            ]
          }
        ]
      })
    )

    expect(screen.getByRole("heading", { name: "Authorization requests" })).toBeInTheDocument()
    expect(screen.getByRole("heading", { name: "Allow: Publish a scheduled update?" })).toBeInTheDocument()
    // Capability names exist only inside the collapsed Technical details.
    const details = screen.getByTestId("permission-technical-details") as HTMLDetailsElement
    expect(details.open).toBe(false)
    expect(details).toHaveTextContent("records.write")
    const card = screen.getByTestId("permission-request-12")
    const visible = card.cloneNode(true) as HTMLElement
    visible.querySelector("details")?.remove()
    expect(visible.textContent).not.toMatch(/records\.write/)
    expect(screen.getByText("waiting")).toBeInTheDocument()
  })

  it("shows job routing rules with inherited context and the resolved provider explanation", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          provider_routing_rules: [
            {
              id: 11,
              scope_type: "job",
              scope_id: 1,
              position: 1,
              task_key: "implement",
              trigger: { type: "step", kind: "implement" },
              conditions: { workflow_trigger_kind: ["initial"] },
              action: { strategy: "fallback_order", name: "Use Codex here", candidates: [{ provider: "codex", model: "gpt-5.2-codex" }] },
              candidates: [{ provider: "codex", model: "gpt-5.2-codex" }]
            }
          ],
          inherited_provider_routing_context: [
            {
              scope_type: "repository",
              scope_id: 2,
              label: "Repository overrides",
              rules: [
                {
                  id: 12,
                  scope_type: "repository",
                  scope_id: 2,
                  position: 1,
                  task_key: "default",
                  trigger: { type: "default" },
                  action: { strategy: "fallback_order", candidates: [{ provider: "claude" }] },
                  candidates: [{ provider: "claude" }]
                }
              ]
            }
          ],
          provider_routing_resolution: {
            source_scope: "job",
            source_id: 1,
            fallback: false,
            reason: "matched_rule",
            matched_rule: { id: 11, scope_type: "job", scope_id: 1, position: 1, trigger: { type: "step", kind: "implement" } },
            condition_results: { matched: true },
            final_action: { strategy: "fallback_order", candidates: [{ provider: "codex", model: "gpt-5.2-codex" }] }
          }
        }
      })
    )

    expect(screen.getAllByText("Routing for this job").length).toBeGreaterThan(0)
    expect(screen.getByText("codex from job routing: matched the first applicable rule.")).toBeInTheDocument()
    expect(screen.getByText("Matched job routing rule at position 1.")).toBeInTheDocument()
    expect(screen.getByText("Use Codex here")).toBeInTheDocument()
    expect(screen.getByText("Repository overrides")).toBeInTheDocument()
  })

  it("invalidates the provider-routing section after editing a job rule", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(new Response(null, { status: 204 }))
    const rendered = renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          provider_routing_rules: [
            {
              id: 11,
              scope_type: "job",
              scope_id: 1,
              position: 1,
              task_key: "default",
              trigger: { type: "default" },
              action: { strategy: "fallback_order", name: "Use Codex here", candidates: [{ provider: "codex" }] },
              candidates: [{ provider: "codex" }]
            }
          ]
        }
      })
    )
    const key = ["jobs", "1", "provider_routing"]
    rendered.queryClient.setQueryData(key, {})
    fireEvent.click(screen.getByRole("checkbox", { name: "Enable Use Codex here" }))
    await waitFor(() => expect(rendered.queryClient.getQueryState(key)?.isInvalidated).toBe(true))
  })

  it("renders a hold routing decision without misrepresenting it as a provider route", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          provider_routing_resolution: {
            source_scope: "job",
            source_id: 1,
            fallback: false,
            reason: "matched_rule",
            matched_rule: { id: 21, scope_type: "job", scope_id: 1, position: 2, trigger: { type: "default" } },
            condition_results: { matched: true },
            final_action: {
              type: "hold",
              reason: "Deployment freeze",
              resumption: { mode: "until_time", at: "2026-10-20T09:00:00Z" }
            }
          },
          active_provider_routing_holds: [
            {
              id: 31,
              workflow_id: 41,
              provider_routing_rule_id: 21,
              reason: "Deployment freeze",
              resumption_mode: "until_time",
              next_reevaluation_at: "2026-10-20T09:00:00Z",
              created_at: "2026-10-19T09:00:00Z"
            }
          ]
        }
      })
    )

    expect(screen.getByText("Hold decision")).toBeInTheDocument()
    expect(screen.getByText("Held by job routing: Deployment freeze.")).toBeInTheDocument()
    expect(screen.queryByText("Resolved provider")).not.toBeInTheDocument()
    expect(screen.queryByText(/codex from job routing/i)).not.toBeInTheDocument()
    expect(screen.getByText("Work is held")).toBeInTheDocument()
    expect(screen.getByText(/Scheduled to be rechecked at/)).toBeInTheDocument()
  })

  it("shows a red usage-limit warning in the job detail header", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          provider_availability: {
            provider: "codex",
            label: "Codex",
            model: null,
            state: "exhausted",
            open: true,
            usage_exhausted: true,
            retry_after: null,
            reason: "Provider usage limit exhausted.",
            message: "Codex usage limit reached. This item uses Codex until usage resets."
          }
        }
      })
    )

    expect(screen.getByRole("img", { name: /Codex usage limit reached/ })).toBeInTheDocument()
  })

  it("shows a provider warning when remaining usage is below the admission threshold", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          provider_availability: {
            provider: "codex",
            label: "Codex",
            model: null,
            state: "available",
            open: false,
            usage_exhausted: false,
            retry_after: null,
            reason: null,
            message: "Codex is available.",
            pause_enabled: true,
            pause_threshold_percent: 10,
            usage: {
              remaining_percent: 7.5,
              observed_at: "2026-08-01T12:00:00Z"
            }
          }
        }
      })
    )

    expect(screen.getByRole("img", { name: /Codex usage is low \(8% remaining; threshold 10%\)/ })).toBeInTheDocument()
  })

  it("keeps noisy header metadata desktop-only while preserving chat on mobile", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          source_chat: {
            chat_id: 4,
            chat_title: "Roadmap chat",
            proposal_id: 9,
            proposal_kind: "syrus_issue",
            message_id: 12,
            path: "/chats/4#message-12",
            label: "Job proposal in Roadmap chat"
          }
        }
      })
    )

    expect(screen.getByTestId("job-header-title")).toHaveClass("text-xl", "sm:text-2xl")

    const metadata = screen.getByTestId("job-header-metadata")
    const metadataItems = Array.from(metadata.children)
    expect(metadataItems[0]).toHaveClass("hidden", "sm:inline-flex")
    expect(within(metadataItems[0] as HTMLElement).getByText("Running")).toBeInTheDocument()
    expect(metadataItems[1]).toHaveClass("hidden", "sm:inline-flex")
    expect(within(metadataItems[1] as HTMLElement).getByRole("link", { name: "acme/widgets" })).toBeInTheDocument()
    expect(metadataItems[2]).toHaveClass("hidden", "sm:inline-flex")
    expect(within(metadataItems[2] as HTMLElement).getByText("codex")).toBeInTheDocument()
    expect(metadataItems[3]).not.toHaveClass("hidden")
    expect(within(metadataItems[3] as HTMLElement).getByRole("link", { name: "Chat" })).toBeInTheDocument()
  })

  it("does not render an empty chat metadata item when no chat affordance is available", () => {
    renderJobDetail(jobPayload())

    const metadata = screen.getByTestId("job-header-metadata")
    expect(within(metadata).getByText("Running")).toBeInTheDocument()
    expect(within(metadata).getByRole("link", { name: "acme/widgets" })).toBeInTheDocument()
    expect(within(metadata).getByText("codex")).toBeInTheDocument()
    expect(within(metadata).queryByRole("link", { name: "Chat" })).not.toBeInTheDocument()
    for (const item of metadata.children) expect(item.textContent?.trim()).toBeTruthy()
  })

  it("shows automatic provider failover as a tooltip on the provider pill in the job detail header", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          agent_provider: "claude",
          provider_failover: {
            mode: "automatic",
            automatic: true,
            original_provider: "claude",
            original_provider_label: "Claude Code",
            selected_provider: "codex",
            selected_provider_label: "Codex",
            reason: "provider_unavailable",
            decided_at: "2026-08-01T12:01:00Z",
            unavailable: {
              provider: "claude",
              label: "Claude Code",
              state: "open",
              reason: "Provider appears temporarily unavailable.",
              retry_after: "2026-08-01T12:10:00Z",
              evidence_source: "provider_circuit",
              evidence_status: "failed",
              observed_at: "2026-08-01T12:00:00Z"
            }
          }
        }
      })
    )

    expect(screen.queryByText("Claude Code unavailable; running this workflow with Codex.")).not.toBeInTheDocument()

    const pill = screen.getByTitle(/Claude Code unavailable; running this workflow with Codex\./)
    expect(pill).toHaveTextContent("claude")
    expect(pill).toHaveAttribute("title", expect.stringContaining("Evidence: failed from provider_circuit"))
  })

  it("renders the pressure breakdown and telemetry state for a job blocked on step-profile pressure", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          state: "queued",
          summary_state: "queued",
          start_blocked_reason: "workflow_admission_budget",
          start_blocked_at: "2026-08-11T14:00:00Z",
          start_blocked_next_check_at: "2026-08-11T14:10:00Z",
          start_blocked_count: 2,
          start_blocked_details: {
            action: "delay_until",
            reason: "predicted_budget_pressure_high",
            delay_until: "2026-08-11T14:10:00Z"
          },
          start_blocked_breakdown: {
            reason: "predicted_budget_pressure_high",
            category: "step_profile_pressure",
            telemetry_state: "present",
            telemetry_absent: false,
            dimensions: [
              { metric: "cpu_pressure", label: "CPU pressure", current: 132.4, threshold: 100, over_threshold: true },
              { metric: "memory_used_percent", label: "Memory used", current: 40, threshold: 92, over_threshold: false }
            ]
          }
        }
      })
    )

    expect(screen.getByText("Admission budget blocked")).toBeInTheDocument()
    expect(screen.getByText("This workflow's predicted resource cost exceeds the worker budget.")).toBeInTheDocument()
    expect(screen.getByText("CPU pressure: 132.4% (threshold 100%)")).toBeInTheDocument()
    expect(screen.getByText("Memory used: 40% (threshold 92%)")).toBeInTheDocument()
    expect(screen.queryByText(/No worker telemetry has been recorded/)).not.toBeInTheDocument()
  })

  it("distinctly calls out a telemetry-absent admission block instead of implying a measured reading", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          state: "queued",
          summary_state: "queued",
          start_blocked_reason: "workflow_admission_budget",
          start_blocked_details: {
            action: "requires_override",
            reason: "worker_memory_exhausted"
          },
          start_blocked_breakdown: {
            reason: "worker_memory_exhausted",
            category: "hard_host_pressure",
            telemetry_state: "absent",
            telemetry_absent: true,
            dimensions: []
          }
        }
      })
    )

    expect(screen.getByText("A worker host is at a hard resource limit.")).toBeInTheDocument()
    expect(screen.getByText(/No worker telemetry has been recorded/)).toBeInTheDocument()
  })

  it("does not render the admission budget panel when the job is not admission-blocked", () => {
    renderJobDetail(jobPayload({ job: { ...baseJob(), state: "running" } }))

    expect(screen.queryByText("Admission budget blocked")).not.toBeInTheDocument()
  })

  // The panel used to require state === "queued" AND
  // reason === "workflow_admission_budget", so a running job stopped
  // mid-chain on main-branch health explained itself nowhere on its own
  // detail page.
  it("explains a running job blocked by the live main-health gate", () => {
    renderJobDetail(
      jobPayload({
        repository: {
          ...jobPayload().repository,
          main_health: "broken",
          landing_paused: true,
          main_branch_repair_blocks_work: true
        },
        job: {
          ...baseJob(),
          state: "running",
          summary_state: "running",
          start_blocked_reason: "main_branch_health",
          start_blocked_at: "2026-09-23T14:34:00Z",
          start_blocked_next_check_at: "2026-09-23T14:39:00Z",
          start_blocked_details: { repository_slug: "acme/widgets", main_health_state: "broken" }
        }
      })
    )

    expect(screen.getByText("This job is waiting for repository health to recover.")).toBeInTheDocument()
    // The canonical WorkUnit slug must resolve to real copy, not fall
    // through to the raw string.
    expect(screen.getByText("Main branch broken")).toBeInTheDocument()
    expect(screen.queryByText("main_branch_health")).not.toBeInTheDocument()
    expect(screen.queryByText("Waiting to continue")).not.toBeInTheDocument()
  })

  it("shows the authoritative dependency blocker instead of historical main-health context", () => {
    renderJobDetail(
      jobPayload({
        repository: {
          ...jobPayload().repository,
          main_health: "broken",
          landing_paused: true,
          main_branch_repair_blocks_work: true
        },
        job: {
          ...baseJob(),
          state: "queued",
          start_blocked_reason: "stack_dependencies_not_ready"
        }
      })
    )

    expect(screen.getByText("Waiting on dependency")).toBeInTheDocument()
    expect(screen.queryByText("Main branch broken")).not.toBeInTheDocument()
    expect(screen.queryByText(/waiting for main branch health/i)).not.toBeInTheDocument()
  })

  it("renders no blocked panel when nothing is blocking the job", () => {
    renderJobDetail(jobPayload({ job: { ...baseJob(), state: "running", start_blocked_reason: null } }))

    expect(screen.queryByText("Waiting to continue")).not.toBeInTheDocument()
  })

  it("shows failing PR checks with a GitHub checks link", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          pr_checks: {
            state: "failing",
            sha: "3bf7b4593d430ad7c5a75b0fecfe4fe3c34bfc4e",
            short_sha: "3bf7b45",
            checked_at: "2026-08-26T19:20:00Z",
            checks_url: "https://github.com/acme/widgets/pull/2796/checks"
          }
        }
      })
    )

    expect(screen.getByText("PR checks are failing for 3bf7b45.")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "View GitHub checks." })).toHaveAttribute("href", "https://github.com/acme/widgets/pull/2796/checks")
    expect(screen.queryByText("Notice 1 of 1")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Previous notice" })).not.toBeInTheDocument()
  })

  it("hides the previous failure notice when the Job is closed", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          state: "closed",
          summary_state: "closed",
          retry_state: {
            classification: null,
            classification_label: "Unclassified",
            retryable: false,
            next_auto_retry_at: null,
            retry_attempt_count: 0,
            retry_budget_remaining: 3,
            retry_budget: 3,
            auto_retry_exhausted: false,
            provider_circuit_open: false,
            retry_delayed_until: null,
            retry_delay_reason: null,
            state_label: "Waiting for operator"
          }
        }
      })
    )
    expect(screen.queryByText("Waiting for operator")).not.toBeInTheDocument()
  })

  it("cycles crowded summary notices while preserving the active notice actions", async () => {
    const dependency = {
      id: 12,
      source: "manual",
      manual: true,
      pending: false,
      succeeded: false,
      unresolved_slug: null,
      depends_on_epic: null,
      depends_on_job: {
        id: 401,
        kind: "issue",
        state: "queued",
        summary_state: "queued",
        repository_slug: "tkadauke/syrus",
        issue_number: 1101,
        issue_title: "First dependency",
        branch_name: null,
        pr_number: null,
        job_path: "/jobs/401"
      }
    }
    const payload = jobPayload({
      epic: {
        id: 7,
        number: 7,
        display_number: "EPIC-7",
        title: "Landing stack",
        state: "in_progress",
        epic_path: "/epics/EPIC-7"
      },
      merge_train_status: {
        id: 9,
        state: "failed",
        phase: "failed",
        branch: "syrus/merge-train/epic-7",
        member_count: 3,
        workflow_id: 44,
        workflow_state: "failed",
        current_step_kind: "merge_train_land",
        current_step_label: "Merge train land",
        reconciliation: null,
        failure_reason: "integration branch could not land"
      },
      landing_queue_entry: {
        position: 2,
        blocked_reason: { key: "pr_checks_failing_inherited", params: { slug: "JOB-1", checks: "rspec" } },
        waiting_for_jobs: [{ id: 402, label: "JOB-402", title: "Prepare release", job_path: "/jobs/402" }],
        override_path: "/api/v1/app/jobs/1/override_landing_blocker"
      },
      dependencies: [dependency],
      unsatisfied_dependencies: [dependency],
      actions: {
        ...jobPayload().actions,
        can_recheck_pr_checks: true,
        can_override_inherited_pr_checks: true,
        can_override_dependencies: true
      },
      job: {
        ...baseJob(),
        state: "queued",
        summary_state: "queued",
        pr_checks: {
          state: "failing",
          sha: "3bf7b4593d430ad7c5a75b0fecfe4fe3c34bfc4e",
          short_sha: "3bf7b45",
          checked_at: "2026-08-26T19:20:00Z",
          checks_url: "https://github.com/acme/widgets/pull/2796/checks",
          attribution: {
            verdict: "inherited",
            failing_names: ["rspec"],
            base_failing_names: ["rspec"],
            own_names: [],
            base_sha: "basesha1234"
          }
        },
        retry_state: {
          classification: "grader_failure",
          classification_label: "Grader failure",
          retryable: true,
          next_auto_retry_at: "2026-08-26T20:00:00Z",
          retry_attempt_count: 2,
          retry_budget_remaining: 1,
          retry_budget: 3,
          auto_retry_exhausted: false,
          provider_circuit_open: false,
          retry_delayed_until: null,
          retry_delay_reason: null,
          state_label: "Retry delayed"
        }
      }
    })
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ ...payload, message: "Command queued." }))

    renderJobDetail(payload)

    const notices = await screen.findByRole("region", { name: "Job notices" })
    expect(within(notices).getByText("Notice 1 of 5")).toBeInTheDocument()
    expect(within(notices).getByText("Epic merge train needs attention · EPIC-7")).toBeInTheDocument()
    expect(within(notices).getByText("The Epic merge train failed and needs operator attention: integration branch could not land")).toBeInTheDocument()
    expect(screen.queryByText("PR checks are failing for 3bf7b45.")).not.toBeInTheDocument()
    expect(screen.queryByText(/In landing queue: position #2/)).not.toBeInTheDocument()
    expect(screen.queryByText("Retry delayed")).not.toBeInTheDocument()
    expect(screen.queryByText("Blocked on:")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Next notice" }))

    expect(within(notices).getByText("Notice 2 of 5")).toBeInTheDocument()
    expect(screen.getByText("PR checks are failing for 3bf7b45.")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "View GitHub checks." })).toHaveAttribute("href", "https://github.com/acme/widgets/pull/2796/checks")
    fireEvent.click(screen.getByRole("button", { name: "Recheck checks" }))
    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/recheck_pr_checks", expect.objectContaining({ method: "POST" }))
    })
    expect(screen.getByRole("button", { name: "Land anyway once" })).toBeInTheDocument()
    expect(screen.queryByText(/In landing queue: position #2/)).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Next notice" }))

    expect(within(notices).getByText("Notice 3 of 5")).toBeInTheDocument()
    expect(screen.getByText("Blocked on:")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Override and force-run" })).toBeInTheDocument()
    expect(screen.queryByText("PR checks are failing for 3bf7b45.")).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Next notice" }))

    expect(within(notices).getByText("Notice 4 of 5")).toBeInTheDocument()
    expect(screen.getByText(/In landing queue: position #2/)).toBeInTheDocument()
    expect(screen.getByRole("link", { name: /JOB-402 Prepare release/ })).toHaveAttribute("href", "/app-shell/jobs/402")

    fireEvent.click(screen.getByRole("button", { name: "Next notice" }))

    expect(within(notices).getByText("Notice 5 of 5")).toBeInTheDocument()
    expect(screen.getByText("Retry delayed")).toBeInTheDocument()
    expect(screen.getByText("2/3 attempts")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Previous notice" }))

    expect(within(notices).getByText("Notice 4 of 5")).toBeInTheDocument()
    expect(screen.getByText(/In landing queue: position #2/)).toBeInTheDocument()
  })

  it("does not show passing PR checks", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          pr_checks: {
            state: "passing",
            sha: "3bf7b4593d430ad7c5a75b0fecfe4fe3c34bfc4e",
            short_sha: "3bf7b45",
            checked_at: "2026-08-26T19:20:00Z",
            checks_url: "https://github.com/acme/widgets/pull/2796/checks"
          }
        }
      })
    )

    expect(screen.queryByText("PR checks are failing for 3bf7b45.")).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "View GitHub checks." })).not.toBeInTheDocument()
  })

  it("hides the admin diagnostics link for users who cannot view it", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          state: "queued",
          start_blocked_reason: "workflow_admission_budget",
          start_blocked_details: { action: "delay_until", reason: "predicted_budget_pressure_high" },
          start_blocked_breakdown: {
            reason: "predicted_budget_pressure_high",
            category: "step_profile_pressure",
            telemetry_state: "present",
            telemetry_absent: false,
            dimensions: []
          }
        }
      })
    )

    expect(screen.queryByText("View pressure diagnostics")).not.toBeInTheDocument()
  })

  it("links out to the admin diagnostics page when the user can view it", () => {
    const payload = jobPayload({
      job: {
        ...baseJob(),
        state: "queued",
        start_blocked_reason: "workflow_admission_budget",
        start_blocked_details: { action: "delay_until", reason: "predicted_budget_pressure_high" },
        start_blocked_breakdown: {
          reason: "predicted_budget_pressure_high",
          category: "step_profile_pressure",
          telemetry_state: "present",
          telemetry_absent: false,
          dimensions: []
        }
      }
    })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_view_resource_admission_diagnostics: true } })

    expect(screen.getByRole("link", { name: "View pressure diagnostics" })).toHaveAttribute("href", "/admin/resource_admission")
  })

  it("links the origin chat from the job header", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          source_chat: {
            chat_id: 4,
            chat_title: "Roadmap chat",
            proposal_id: 9,
            proposal_kind: "syrus_issue",
            message_id: 12,
            path: "/chats/4#message-12",
            label: "Job proposal in Roadmap chat"
          }
        }
      })
    )

    expect(screen.getByRole("button", { name: "Copy CHAT-4 to clipboard" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Chat" })).toHaveAttribute("href", "/app-shell/chats/4#message-12")
    expect(screen.getByRole("link", { name: "Chat" })).toHaveAttribute("title", "Roadmap chat")
  })

  it("falls back to a generic title when the origin chat has no title", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          source_chat: {
            chat_id: 4,
            chat_title: null,
            proposal_id: 9,
            proposal_kind: "syrus_issue",
            message_id: 12,
            path: "/chats/4#message-12",
            label: "Job proposal"
          }
        }
      })
    )

    expect(screen.getByRole("link", { name: "Chat" })).toHaveAttribute("href", "/app-shell/chats/4#message-12")
    expect(screen.getByRole("link", { name: "Chat" })).toHaveAttribute("title", "New chat")
  })

  it("shows a chat preview card on hover for the origin chat slug", async () => {
    const restoreMedia = mockMediaQuery(true)
    try {
      vi.spyOn(window, "fetch").mockResolvedValue(
        jsonResponse({
          id: 4,
          chat_slug: "CHAT-4",
          title: "Roadmap chat",
          title_pending: false,
          participants: [{ id: 1, name: "Ada Lovelace", avatar_url: null, role: "owner" }],
          pending_proposal_count: 0,
          pending_actions_count: 0
        })
      )

      renderJobDetail(
        jobPayload({
          job: {
            ...baseJob(),
            source_chat: {
              chat_id: 4,
              chat_title: "Roadmap chat",
              proposal_id: 9,
              proposal_kind: "syrus_issue",
              message_id: 12,
              path: "/chats/4#message-12",
              label: "Job proposal in Roadmap chat"
            }
          }
        })
      )

      const copyChatSlugButton = screen.getByRole("button", { name: "Copy CHAT-4 to clipboard" })
      expect(screen.queryByText("Roadmap chat")).not.toBeInTheDocument()

      fireEvent.mouseEnter(copyChatSlugButton.parentElement!)
      await waitFor(() => expect(screen.getAllByText("Roadmap chat")).toHaveLength(1))
    } finally {
      restoreMedia()
    }
  })

  it("registers a recent workflow context bug-report attachment", async () => {
    let registeredAttachments: BugReportOptionalAttachment[] = []
    const payload = jobPayload({
      workflows: [
        workflow({
          id: 4,
          slug: "WF-4",
          trigger_kind: "initial",
          state: "succeeded",
          agent_provider: "codex",
          created_at: "2026-08-01T10:00:00Z",
          steps: [
            step({
              kind: "implement",
              display_name: "Implement",
              display_status: "succeeded",
              state: "succeeded",
              runs: [
                run({
                  id: 40,
                  state: "succeeded",
                  agent_provider: "codex",
                  agent_outcome: "success",
                  head_sha: "abc123",
                  agent_summary: "Implemented the workflow context attachment."
                })
              ]
            })
          ]
        })
      ],
      workflows_pagination: workflowPagination(1)
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <BugReportContext.Provider
          value={{
            openBugReport: () => {},
            registerBugReportAttachments: (attachments) => {
              registeredAttachments = attachments
              return () => {}
            }
          }}
        >
          <ShortcutsProvider>
            <MemoryRouter initialEntries={["/app-shell/jobs/1"]}>
              <JobDetailView activeTab="summary" onSelectTab={() => {}} payload={payload} prefix="/app-shell" queryKey={["jobs", "1", "detail", ""]} />
            </MemoryRouter>
          </ShortcutsProvider>
        </BugReportContext.Provider>
      </QueryClientProvider>
    )

    const attachment = await waitFor(() => {
      const matches = registeredAttachments.filter(({ label }) => label === "Recent workflow context")
      expect(matches).toHaveLength(1)
      return matches[0]
    })
    const file = await attachment.buildFile()
    expect(file?.name).toBe("job-workflows-context.txt")
    expect(file?.type).toBe("text/plain")
    const text = await file!.text()
    expect(text).toContain("Job: JOB-1")
    expect(text).toContain("Title: Add origin chat link")
    expect(text).toContain("Repository: acme/widgets")
    expect(text).toContain("Workflow 1: WF-4")
    expect(text).toContain("Trigger: initial")
    expect(text).toContain("Kind: implement")
    expect(text).toContain("Run 40")
    expect(text).toContain("Head SHA: abc123")
    expect(text).toContain("Summary: Implemented the workflow context attachment.")
  })

  it("shows why no pull request was opened", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          state: "closed",
          summary_state: "closed",
          closure_reason: "not_needed",
          finished_at: "2026-07-31T06:00:00Z",
          no_pr_reason: {
            kind: "no_effective_changes",
            message: "No PR was opened because the workflow made no effective changes.",
            base_branch: "syrus/direct-parent"
          }
        }
      })
    )

    expect(screen.getByText("No PR was opened because the workflow made no effective changes.")).toBeInTheDocument()
  })

  it("renders first-time branch divergence recovery choices on failed workflows", () => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 4,
            state: "failed",
            artifacts: {
              branch_divergence: {
                branch: "syrus/issue-42-1",
                remote_sha: "remote-sha",
                local_sha: "local-sha"
              }
            }
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    expect(screen.getByText("PR branch changed before this workflow could push.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Retry from current PR branch" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Replace PR branch" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Discard stale output" })).toBeInTheDocument()
  })

  it("renders resolved branch divergences without armed recovery choices", () => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 4,
            state: "failed",
            artifacts: {
              branch_divergence: {
                branch: "syrus/issue-42-1",
                remote_sha: "remote-sha",
                local_sha: "local-sha"
              },
              branch_divergence_recovery: {
                action: "discarded",
                at: "2026-09-07T10:00:00Z"
              }
            }
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    expect(screen.getByText("Resolved by operator choice: Discard stale output.")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Retry from current PR branch" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Replace PR branch" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Discard stale output" })).not.toBeInTheDocument()
  })

  it("does not render destructive branch-divergence recovery actions on running workflows", () => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 4,
            state: "running",
            artifacts: {
              branch_divergence: {
                branch: "syrus/issue-42-1",
                remote_sha: "remote-sha",
                local_sha: "local-sha"
              }
            }
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    expect(screen.getByText("Recovery actions are available only after the workflow has failed.")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Replace PR branch" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Discard stale output" })).not.toBeInTheDocument()
  })

  it("shows emergency land audit details for emergency-landed jobs", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          state: "closed",
          summary_state: "closed",
          closure_reason: "emergency_landed",
          finished_at: "2026-09-18T12:00:00Z",
          emergency_landed_at: "2026-09-18T12:00:00Z",
          emergency_landed_by_user: {
            id: 9,
            display_name: "Incident Owner",
            email_address: "owner@example.com"
          },
          emergency_landed_by_membership_tier: "admin"
        }
      })
    )

    expect(screen.getByText("Emergency land")).toBeInTheDocument()
    expect(screen.getByText("Confirmed by Incident Owner (admin)")).toBeInTheDocument()
  })

  it("shows localized fallbacks when emergency land audit details are incomplete", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          state: "closed",
          summary_state: "closed",
          closure_reason: "emergency_landed",
          finished_at: "2026-09-18T12:00:00Z",
          emergency_landed_at: null,
          emergency_landed_by_user: null,
          emergency_landed_by_membership_tier: null
        }
      })
    )

    expect(screen.getByText("Time not recorded")).toBeInTheDocument()
    expect(screen.getByText("Confirmed by Unknown user")).toBeInTheDocument()
  })

  it("links a workflowless emergency capture to its immutable source comparison", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          state: "failed",
          summary_state: "failed",
          branch_name: "syrus/chat-capture",
          workflows_count: 0,
          emergency_land_source_sha: "abcdef1234567890abcdef1234567890abcdef12",
          approval_status: {
            policy: "self",
            satisfied: false,
            pending_description: "Waiting for owner to approve.",
            approvals_count: 0
          }
        },
        workflows: [],
        workflows_pagination: workflowPagination(0)
      })
    )

    expect(screen.getByText("Emergency capture")).toBeInTheDocument()
    expect(screen.getByText("abcdef1234567890abcdef1234567890abcdef12")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Compare immutable capture" })).toHaveAttribute(
      "href",
      "/app-shell/jobs/1/source?diff_base=main&diff_head=abcdef1234567890abcdef1234567890abcdef12"
    )
    expect(screen.queryByText("Approval")).not.toBeInTheDocument()
    expect(screen.queryByText("Waiting for owner to approve.")).not.toBeInTheDocument()
  })

  it("links scheduled jobs back to their scheduled task", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          kind: "cron",
          issue_title: null,
          origin: {
            key: "scheduled_tasks",
            id: "12",
            label: "Update architecture",
            url: "/scheduled_tasks/12"
          }
        }
      })
    )

    expect(screen.getByRole("link", { name: "Scheduled Job" })).toHaveAttribute("href", "/app-shell/scheduled_tasks/12")
  })

  it("shows retry affordance for failed pending feedback handling", () => {
    renderJobDetail(
      jobPayload({
        pending_feedback: [
          {
            id: 17,
            github_handle: "reviewer",
            attributed_to: "external",
            pr_type: "direct",
            comment_kind: "issue",
            body: "Please add the missing regression.",
            comment_created_at: "2026-07-30T10:00:00Z",
            handling_state: "failed",
            handling_workflow_id: 11517,
            handling_failed_at: "2026-07-30T10:05:00Z",
            handling_failure_reason: "rate_limit",
            retryable: true
          }
        ]
      })
    )

    expect(screen.getByText("Last attempt failed: rate_limit")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Retry addressing PR feedback" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Apply" })).not.toBeInTheDocument()
  })

  it("invalidates the pending-feedback section after ignoring a comment", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ job: { id: 1 } }))
    const rendered = renderJobDetail(
      jobPayload({
        pending_feedback: [
          {
            id: 17,
            github_handle: "reviewer",
            attributed_to: "external",
            pr_type: "direct",
            comment_kind: "issue",
            body: "Please add the missing regression.",
            comment_created_at: "2026-07-30T10:00:00Z",
            handling_state: "pending",
            handling_workflow_id: null,
            handling_failed_at: null,
            handling_failure_reason: null,
            retryable: false
          }
        ]
      })
    )
    const key = ["jobs", "1", "pending_feedback"]
    rendered.queryClient.setQueryData(key, {})
    fireEvent.click(screen.getByRole("button", { name: "Ignore" }))
    await waitFor(() => expect(rendered.queryClient.getQueryState(key)?.isInvalidated).toBe(true))
  })

  it("links the originating message when origin_chat is present", () => {
    renderJobDetail(
      jobPayload({
        origin_chat: {
          chat_session_id: 7,
          message_id: 42
        }
      })
    )

    expect(screen.getByRole("link", { name: "View in chat" })).toHaveAttribute("href", "/app-shell/chats/7#message-42")
  })

  it("omits the originating message link when origin_chat is null", () => {
    renderJobDetail(jobPayload({ origin_chat: null }))

    expect(screen.queryByRole("link", { name: "View in chat" })).not.toBeInTheDocument()
  })

  it("renders configured deployment stages at the top of the details section", () => {
    const reachedAt = "2026-07-30T12:00:00Z"
    renderJobDetail(
      jobPayload({
        deployment_stages: [
          { name: "staging", label: "On Staging", reached: true, reached_at: reachedAt, tag_sha: "tag-sha" },
          { name: "production", label: "In Production", reached: false, reached_at: null, tag_sha: null },
          { name: "public", label: "Released to Public", reached: false, reached_at: null, tag_sha: null }
        ]
      })
    )

    const pipeline = screen.getByTestId("deployment-stage-pipeline")
    expect(within(pipeline).getByText("On Staging")).toBeInTheDocument()
    expect(within(pipeline).getByText("In Production")).toBeInTheDocument()
    expect(within(pipeline).getByText("Released to Public")).toBeInTheDocument()
    expect(pipeline.querySelector(`time[datetime="${reachedAt}"]`)).toBeInTheDocument()
    expect(within(pipeline).getAllByText("Pending")).toHaveLength(2)
    expect(pipeline).toHaveClass("w-full")
    expect(pipeline).not.toHaveClass("min-w-max")
    expect(screen.getByLabelText("Deployment stages")).not.toHaveClass("overflow-x-auto")
    expect(screen.getByText("Released to Public")).toHaveClass("w-full")
    pipeline.querySelectorAll("li[data-reached]").forEach((stageItem) => {
      expect(stageItem).toHaveClass("min-w-0", "flex-1")
    })

    const details = screen.getByRole("heading", { name: "Details" }).closest("section")
    expect(details).toContainElement(pipeline)
    const stateLabel = within(details as HTMLElement).getByText("State")
    expect(pipeline.compareDocumentPosition(stateLabel) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  })

  it("omits deployment stages when the payload does not include them", () => {
    renderJobDetail(jobPayload())

    expect(screen.queryByTestId("deployment-stage-pipeline")).not.toBeInTheDocument()
  })

  it("keeps related records visible and puts plugin actions only in the Job menu", async () => {
    const payload = jobPayload()
    const { queryClient } = renderJobDetail(payload, { activeTab: "workflows" })
    const endpoint = "/api/v1/app/related"
    const actions = [
      { label: "Link to record", path: "/records?from=job&link=1" },
      { label: "Propose record", path: "/records?from=job" }
    ]
    queryClient.setQueryData(["pluginBacklinks", endpoint, "job", payload.job.id], {
      links: [{ label: "Related record", path: "/records/2" }],
      actions
    })
    queryClient.setQueryData(["sidebar", "plugin_pages"], {
      pages: [{ id: "records", label: "Records", backlinks_api_path: endpoint, backlink_types: ["job"] }]
    })

    expect(await screen.findByRole("link", { name: "Related record" })).toHaveAttribute("href", "/records/2")
    for (const action of actions) expect(screen.queryByText(action.label)).toBeNull()
    openOverflowMenu()
    const menu = within(screen.getByRole("menu"))
    for (const action of actions) expect(menu.getByRole("menuitem", { name: action.label })).toHaveAttribute("href", action.path)
    fireEvent.click(menu.getByRole("menuitem", { name: "Link to record" }))
    expect(screen.queryByRole("menu")).toBeNull()
  })

  // The trigger renders as a bare "⋯" glyph, which is no accessible name at
  // all for a screen reader (or a test) to go on.
  it("gives the overflow menu trigger an accessible name", () => {
    renderJobDetail(jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented" } }))

    expect(screen.getByRole("button", { name: "More actions" })).toHaveAttribute("aria-haspopup", "menu")
  })

  it.each(["implemented", "failed"])("renders the Give feedback action in the overflow menu for %s jobs", (state) => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state, summary_state: state }
      })
    )

    openOverflowMenu()

    expect(screen.getByRole("menuitem", { name: "Give feedback" })).toBeInTheDocument()
  })

  it("submits the exact failed Run choice from the Job menu", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Retrying." }))
    const path = "/api/v1/app/jobs/1/workflows/2/retry_step?mode=agent_retry&choice=bound"
    const payload = jobPayload({ job: { ...baseJob(), state: "failed", summary_state: "failed" } })
    const option = { path, choice: "bound", label: "Retry with up to 80 turns (claude)" }
    renderJobDetail({ ...payload, actions: { ...payload.actions, agent_retries: [option] } })
    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: option.label }))
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith(path, expect.objectContaining({ method: "POST" })))
  })

  it("reruns failed graders on their snapshot without a repair dialog", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Retrying." }))
    const path = "/api/v1/app/jobs/1/workflows/2/retry_step?mode=rerun_graders"
    const payload = jobPayload({ job: { ...baseJob(), state: "failed", summary_state: "failed" } })
    renderJobDetail({
      ...payload,
      actions: {
        ...payload.actions,
        retry_failed_step_action: null,
        rerun_graders_action: { key: "rerun_graders", label: "Rerun failed graders", path }
      }
    })
    fireEvent.click(screen.getByRole("button", { name: "Rerun failed graders" }))
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith(path, expect.objectContaining({ method: "POST" })))
  })

  it.each([true, false])("collects source retry feedback after cleanup (required %s)", async (required) => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Retrying." }))
    const path = "/api/v1/app/jobs/1/workflows/2/retry_step?mode=retry_from_source"
    const payload = jobPayload({ job: { ...baseJob(), state: "failed", summary_state: "failed" } })
    renderJobDetail({
      ...payload,
      actions: {
        ...payload.actions,
        retry_failed_step_action: null,
        retry_from_source_action: { key: "retry_from_source", label: "Retry from source", path, guidance_required: required }
      }
    })
    fireEvent.click(screen.getByRole("button", { name: "Retry from source" }))
    const dialog = within(screen.getByRole("dialog"))
    expect(dialog.getByText(/without unpublished commits/)).toBeInTheDocument()
    expect(dialog.queryByLabelText("Provider")).not.toBeInTheDocument()
    const submit = dialog.getByRole("button", { name: "Retry from source" })
    if (required) {
      expect(submit).toBeDisabled()
      fireEvent.change(dialog.getByLabelText("Feedback"), { target: { value: "Repair the flaky check" } })
    }
    fireEvent.click(submit)
    await waitFor(() =>
      expect(fetchSpy).toHaveBeenCalledWith(
        path,
        expect.objectContaining({
          method: "POST",
          body: JSON.stringify(required ? { retry_context: "Repair the flaky check" } : {})
        })
      )
    )
  })

  it("combines retry implementation provider and feedback variants into one modal action", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Retrying." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "failed", summary_state: "failed" } })
    renderJobDetail({
      ...payload,
      actions: {
        ...payload.actions,
        retry_failed_step_action: { key: "retry_failed_step", label: "Retry failed step", path: "/api/v1/app/jobs/1/retry_failed_step" },
        retry_implementation_action: { key: "retry_implementation", label: "Retry implementation", path: "/api/v1/app/jobs/1/retry_implementation" },
        retry_agent_options: ["claude"]
      }
    })

    openOverflowMenu()

    expect(screen.getByRole("menuitem", { name: "Retry with ..." })).toBeInTheDocument()
    expect(screen.queryByRole("menuitem", { name: "Retry implementation" })).not.toBeInTheDocument()
    expect(screen.queryByRole("menuitem", { name: "Retry with Claude" })).not.toBeInTheDocument()
    expect(screen.queryByRole("menuitem", { name: "Retry with Claude and feedback" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("menuitem", { name: "Retry with ..." }))
    const dialog = await screen.findByRole("dialog")
    fireEvent.change(within(dialog).getByLabelText("Provider"), { target: { value: "claude" } })
    fireEvent.change(within(dialog).getByPlaceholderText("What should the retry focus on?"), { target: { value: "Try the simpler API path." } })
    fireEvent.click(within(dialog).getByRole("button", { name: "Retry" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/1/retry_implementation",
        expect.objectContaining({
          method: "POST",
          body: JSON.stringify({ agent_provider: "claude", retry_context: "Try the simpler API path." })
        })
      )
    })
  })

  it("hides the Give feedback action for other job states", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "running", summary_state: "running" }
      })
    )

    openOverflowMenu()

    expect(screen.queryByRole("menuitem", { name: "Give feedback" })).not.toBeInTheDocument()
  })

  it("shows the waiting banner when a queued job is blocked by unhealthy main branch", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", main_branch_repair: false, start_blocked_reason: "main_branch_health" },
        repository: {
          id: 2,
          slug: "acme/widgets",
          owner: "acme",
          name: "widgets",
          default_branch: "main",
          review_policy: "self",
          feedback_policy: "confirm",
          repository_path: "/repositories/2",
          edit_repository_path: "/repositories/2/edit",
          main_health: "broken",
          landing_paused: true,
          main_branch_repair_blocks_work: true
        }
      })
    )

    expect(screen.getByText("This job is waiting for repository health to recover.")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "View repository health" })).toBeInTheDocument()
  })

  // The banner used to require state === "queued", which is only true before
  // the Workflow starts. A Job blocked mid-chain is "running", so the one
  // surface that explains the wait was the one guaranteed not to show it.
  it("shows the waiting banner for a running job blocked mid-chain on main-branch health", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "running", summary_state: "running", main_branch_repair: false, start_blocked_reason: "main_branch_health" },
        repository: {
          id: 2,
          slug: "acme/widgets",
          owner: "acme",
          name: "widgets",
          default_branch: "main",
          review_policy: "self",
          feedback_policy: "confirm",
          repository_path: "/repositories/2",
          edit_repository_path: "/repositories/2/edit",
          main_health: "broken",
          landing_paused: true,
          main_branch_repair_blocks_work: true
        }
      })
    )

    expect(screen.getByText("This job is waiting for repository health to recover.")).toBeInTheDocument()
    // The banner owns this reason; the generic panel stands down rather than
    // saying the same thing twice.
    expect(screen.queryByText("Waiting to continue")).not.toBeInTheDocument()
  })

  it("shows the repair banner for a main branch repair job instead of the waiting banner", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", main_branch_repair: true },
        repository: {
          id: 2,
          slug: "acme/widgets",
          owner: "acme",
          name: "widgets",
          default_branch: "main",
          review_policy: "self",
          feedback_policy: "confirm",
          repository_path: "/repositories/2",
          edit_repository_path: "/repositories/2/edit",
          main_health: "broken",
          landing_paused: true,
          main_branch_repair_blocks_work: true
        }
      })
    )

    expect(screen.getByText("This job is fixing the broken main branch.")).toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "View repository health" })).not.toBeInTheDocument()
  })

  it("does not show the waiting banner when main branch health is inconclusive", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", main_branch_repair: false },
        repository: {
          id: 2,
          slug: "acme/widgets",
          owner: "acme",
          name: "widgets",
          default_branch: "main",
          review_policy: "self",
          feedback_policy: "confirm",
          repository_path: "/repositories/2",
          edit_repository_path: "/repositories/2/edit",
          main_health: "inconclusive",
          landing_paused: true,
          main_branch_repair_blocks_work: true
        }
      })
    )

    expect(screen.queryByText("This job is waiting for repository health to recover.")).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "View repository health" })).not.toBeInTheDocument()
  })

  it("does not show a stale main-health blocker after repository health recovers", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", main_branch_repair: false, start_blocked_reason: "main_branch_health" },
        repository: {
          ...jobPayload().repository,
          main_health: "healthy",
          landing_paused: false,
          main_branch_repair_blocks_work: true
        }
      })
    )

    expect(screen.queryByText("This job is waiting for repository health to recover.")).not.toBeInTheDocument()
    expect(screen.queryByText("Main branch broken")).not.toBeInTheDocument()
  })

  it("does not show the waiting banner when main branch repair does not block work", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", main_branch_repair: false, start_blocked_reason: "main_branch_health" },
        repository: {
          id: 2,
          slug: "acme/widgets",
          owner: "acme",
          name: "widgets",
          default_branch: "main",
          review_policy: "self",
          feedback_policy: "confirm",
          repository_path: "/repositories/2",
          edit_repository_path: "/repositories/2/edit",
          main_health: "broken",
          landing_paused: true,
          main_branch_repair_blocks_work: false
        }
      })
    )

    expect(screen.queryByText("This job is waiting for repository health to recover.")).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "View repository health" })).not.toBeInTheDocument()
    expect(screen.queryByText("Main branch broken")).not.toBeInTheDocument()
  })

  it("shows a clickable link to repository settings when the landing queue is blocked by disabled auto-merge", () => {
    renderJobDetail(
      jobPayload({
        landing_queue_entry: {
          position: 3,
          blocked_reason: { key: "auto_merge_not_enabled" },
          waiting_for_jobs: []
        }
      })
    )

    expect(screen.getByText(/Auto-merge not enabled for repository/)).toBeInTheDocument()
    const link = screen.getByRole("link", { name: "Enable auto-merge in repository settings" })
    expect(link).toHaveAttribute("href", "/app-shell/repositories/2/edit#auto-merge")
  })

  it("opens the overflow menu right-aligned to the button, portaled to the document body, when it fits within the viewport", () => {
    renderJobDetail(jobPayload())
    const menuButton = screen.getByRole("button", { name: "More actions" })

    vi.spyOn(menuButton, "getBoundingClientRect").mockReturnValue({
      right: 300,
      left: 260,
      top: 0,
      bottom: 36,
      width: 40,
      height: 36,
      x: 260,
      y: 0,
      toJSON: () => ({})
    } as DOMRect)
    vi.spyOn(window, "innerWidth", "get").mockReturnValue(1024)

    fireEvent.click(menuButton)

    const menu = screen.getByRole("menu")
    expect(menu.parentElement).toBe(document.body)
    expect(menu).toHaveClass("fixed", "z-20")
    expect(menu).toHaveStyle({ top: "40px", right: "724px" })
  })

  it("opens the overflow menu left-aligned to the button when right-aligning would clip off the viewport", () => {
    renderJobDetail(jobPayload())
    const menuButton = screen.getByRole("button", { name: "More actions" })

    vi.spyOn(menuButton, "getBoundingClientRect").mockReturnValue({
      right: 100,
      left: 60,
      top: 0,
      bottom: 36,
      width: 40,
      height: 36,
      x: 60,
      y: 0,
      toJSON: () => ({})
    } as DOMRect)

    fireEvent.click(menuButton)

    const menu = screen.getByRole("menu")
    expect(menu.parentElement).toBe(document.body)
    expect(menu).toHaveStyle({ top: "40px", left: "60px" })
  })

  it("dismisses the overflow menu on outside click, Escape, and re-toggling its own button", () => {
    renderJobDetail(jobPayload())
    const menuButton = screen.getByRole("button", { name: "More actions" })
    vi.spyOn(menuButton, "getBoundingClientRect").mockReturnValue({
      right: 300,
      left: 260,
      top: 0,
      bottom: 36,
      width: 40,
      height: 36,
      x: 260,
      y: 0,
      toJSON: () => ({})
    } as DOMRect)

    fireEvent.click(menuButton)
    expect(screen.getByRole("menu")).toBeInTheDocument()

    fireEvent.keyDown(window, { key: "Escape" })
    expect(screen.queryByRole("menu")).not.toBeInTheDocument()

    fireEvent.click(menuButton)
    expect(screen.getByRole("menu")).toBeInTheDocument()

    fireEvent.pointerDown(document.body)
    expect(screen.queryByRole("menu")).not.toBeInTheDocument()

    fireEvent.click(menuButton)
    expect(screen.getByRole("menu")).toBeInTheDocument()

    fireEvent.click(menuButton)
    expect(screen.queryByRole("menu")).not.toBeInTheDocument()
  })

  it("keeps the header actions menu layered above the review sidebar", async () => {
    mockReviewWorkspaceRequests()
    renderJobDetail(jobPayload(), { activeTab: "review" })

    const sidebarHeading = await screen.findByText("Review conversation")
    const sidebarSection = sidebarHeading.closest("section") as HTMLElement
    expect(sidebarSection).toBeInTheDocument()

    const menuButton = screen.getByRole("button", { name: "More actions" })
    vi.spyOn(menuButton, "getBoundingClientRect").mockReturnValue({
      right: 300,
      left: 260,
      top: 0,
      bottom: 36,
      width: 40,
      height: 36,
      x: 260,
      y: 0,
      toJSON: () => ({})
    } as DOMRect)

    fireEvent.click(menuButton)

    const menu = screen.getByRole("menu")
    // The sticky review sidebar forms its own stacking context; a menu
    // merely absolutely-positioned inside the header can end up painted
    // behind it. Portaling straight onto <body> with fixed positioning
    // sidesteps that ancestor stacking context entirely.
    expect(menu.parentElement).toBe(document.body)
    expect(sidebarSection.contains(menu)).toBe(false)
    expect(menu).toHaveClass("fixed", "z-20")
  })

  it.each([false, true])("explains how to replace an orphaned proposal with another blocker present: %s", (mixed) => {
    const orphan = {
      id: 13,
      source: "manual",
      manual: true,
      pending: true,
      succeeded: false,
      satisfaction_mode: "landed" as const,
      unresolved_slug: "release",
      unresolved_ref_state: "orphaned" as const,
      depends_on_epic: null,
      depends_on_job: null
    }
    const rollout = {
      ...orphan,
      id: 14,
      unresolved_slug: "api",
      unresolved_ref_state: "actionable" as const,
      satisfaction_mode: "deployment_stage" as const,
      required_deployment_stage_name: "production"
    }
    const blockers = mixed ? [rollout, orphan] : [orphan]
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", summary_state: "queued" },
        dependencies: blockers,
        unsatisfied_dependencies: blockers
      })
    )

    expect(screen.getAllByText(/Proposal release is unavailable. Add a replacement dependency/).length).toBeGreaterThan(0)
    expect(screen.queryByText(/will start automatically/)).not.toBeInTheDocument()
    expect(
      screen.getByText(/This Job stays blocked until you remove all unavailable dependencies and the remaining requirements are satisfied/)
    ).toBeInTheDocument()
  })

  it.each([true, false])("explains pending cleanup gates with an orphan first: %s", (withOrphan) => {
    const cleanup = {
      id: 14,
      source: "manual",
      manual: true,
      pending: true,
      succeeded: false,
      unresolved_ref_kind: "proposal" as const,
      unresolved_slug: "cleanup",
      unresolved_ref_state: "actionable" as const,
      satisfaction_mode: "closed" as const,
      depends_on_epic: null,
      depends_on_job: null
    }
    const orphan = {
      ...cleanup,
      id: 13,
      unresolved_slug: "release-api",
      unresolved_ref_state: "orphaned" as const,
      satisfaction_mode: "landed" as const
    }
    const blockers = withOrphan ? [orphan, cleanup] : [cleanup]
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", summary_state: "queued" },
        dependencies: blockers,
        unsatisfied_dependencies: blockers
      })
    )

    const banner = screen.getByText(withOrphan ? "Blocked on 2 dependencies:" : "Blocked on:").parentElement!
    expect(banner).not.toHaveTextContent(/will start automatically/)
    if (withOrphan) {
      const items = within(banner).getAllByRole("listitem")
      expect(items).toHaveLength(2)
      expect(items[0]).toHaveTextContent(/Proposal release-api is unavailable/)
      expect(items[1]).toHaveTextContent(/^cleanup$/)
    }
    const controls = within(screen.getByTestId("job-dependencies"))
    const row = controls.getByText("cleanup").closest("li")!
    expect(row).toHaveTextContent("Waits until the upstream Job closes, even if it fails or is cancelled")
    expect(row).not.toHaveTextContent("Waits until the upstream change is landed")
  })

  it("renders dependency blockers as copyable Job slugs with status pills", () => {
    const parsedDependency = {
      id: 12,
      source: "parsed",
      manual: false,
      pending: false,
      succeeded: false,
      unresolved_slug: null,
      depends_on_epic: null,
      depends_on_job: {
        id: 401,
        kind: "issue",
        state: "queued",
        summary_state: "queued",
        repository_slug: "tkadauke/syrus",
        issue_number: 1101,
        issue_title: "First dependency",
        branch_name: null,
        pr_number: null,
        job_path: "/jobs/401"
      }
    }
    const manualDependency = {
      id: 13,
      source: "manual",
      manual: true,
      pending: false,
      succeeded: false,
      unresolved_slug: null,
      depends_on_epic: null,
      depends_on_job: {
        ...parsedDependency.depends_on_job,
        id: 408,
        summary_state: "queued",
        issue_number: null,
        issue_title: "Direct dependency",
        job_path: "/jobs/408"
      }
    }

    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", summary_state: "queued" },
        dependencies: [parsedDependency, manualDependency],
        unsatisfied_dependencies: [parsedDependency, manualDependency]
      })
    )

    expect(screen.getByText("Blocked on 2 dependencies:")).toBeInTheDocument()
    expect(screen.getAllByRole("button", { name: "Copy JOB-401 to clipboard" })).toHaveLength(2)
    expect(screen.getAllByRole("button", { name: "Copy JOB-408 to clipboard" })).toHaveLength(2)
    expect(screen.getAllByText("Queued").length).toBeGreaterThanOrEqual(4)
    expect(screen.queryByText(/tkadauke\/syrus JOB-1101/)).not.toBeInTheDocument()
    expect(screen.queryByText("tkadauke/syrus #1101 (queued)")).not.toBeInTheDocument()
  })

  it("shows active repair and landing work on linked Jobs in both directions", () => {
    const target = {
      id: 401,
      kind: "issue",
      state: "failed",
      summary_state: "failed",
      work_status: { state: "failed", effective_state: "repairing", active_work: "repairing", outcome: null } as const,
      repository_slug: "acme/widgets",
      issue_number: 1,
      issue_title: "Repair target",
      branch_name: null,
      pr_number: null,
      job_path: "/jobs/401"
    }
    const dependency = {
      id: 12,
      source: "manual",
      manual: true,
      pending: false,
      succeeded: false,
      unresolved_slug: null,
      depends_on_epic: null,
      depends_on_job: target
    }
    const dependent = {
      ...target,
      id: 402,
      state: "approved",
      summary_state: "approved",
      issue_number: 2,
      issue_title: "Train member",
      job_path: "/jobs/402",
      work_status: { state: "approved", effective_state: "landing", active_work: "landing", outcome: null } as const
    }
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", summary_state: "queued" },
        dependencies: [dependency],
        unsatisfied_dependencies: [dependency],
        dependents: [{ id: 13, source: "manual", job: dependent }]
      })
    )

    expect(screen.getAllByText("Repairing")).toHaveLength(2)
    const landing = within(screen.getByTestId("job-dependents")).getByText("Landing")
    expect(landing.querySelector('[data-work-motion="dock"]')).toBeInTheDocument()
  })

  it("hides the dependency blocked panel while the job is landing", () => {
    const dependency = {
      id: 12,
      source: "parsed",
      manual: false,
      pending: false,
      succeeded: false,
      unresolved_slug: null,
      depends_on_epic: null,
      depends_on_job: {
        id: 3934,
        kind: "issue",
        state: "landing",
        summary_state: "landing",
        repository_slug: "tkadauke/syrus",
        issue_number: 3934,
        issue_title: "Landing dependency",
        branch_name: null,
        pr_number: 3934,
        job_path: "/jobs/3934"
      }
    }

    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "landing", summary_state: "landing" },
        landing_queue_entry: {
          position: 10,
          blocked_reason: null,
          waiting_for_jobs: []
        },
        dependencies: [dependency],
        unsatisfied_dependencies: [dependency]
      })
    )

    expect(screen.getByText("In landing queue: position #10")).toBeInTheDocument()
    expect(screen.queryByText("Blocked on:")).not.toBeInTheDocument()
    expect(screen.queryByText("Blocked on 1 dependency:")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Override and force-run" })).not.toBeInTheDocument()
  })

  it("describes same-epic blockers as epic ordering instead of PR merging", () => {
    const dependency = {
      id: 12,
      source: "parsed",
      manual: false,
      pending: false,
      succeeded: false,
      unresolved_slug: null,
      depends_on_epic: null,
      depends_on_job: {
        id: 5762,
        kind: "issue",
        state: "implemented",
        summary_state: "implemented",
        epic_id: 18,
        repository_slug: "tkadauke/syrus",
        issue_number: 5762,
        issue_title: "Add overview briefing base",
        branch_name: "syrus/issue-5762",
        pr_number: 5762,
        job_path: "/jobs/5762",
        latest_deployment_stage: { name: "staging", label: "Staging", reached_at: "2026-07-30T12:00:00Z" }
      }
    }

    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", summary_state: "queued", epic_id: 18 },
        epic: {
          id: 18,
          number: 18,
          display_number: "EPIC-18",
          title: "Operator briefing",
          state: "in_progress",
          epic_path: "/epics/18"
        },
        dependencies: [dependency],
        unsatisfied_dependencies: [dependency]
      })
    )

    expect(screen.getByText("Blocked on:")).toBeInTheDocument()
    expect(screen.getByText(/waiting on the Epic's dependency order/)).toBeInTheDocument()
    expect(screen.queryByText(/once that PR merges/)).not.toBeInTheDocument()
  })

  it("describes deployment-stage blockers with the required stage instead of same-epic ordering", () => {
    const dependency = {
      id: 12,
      source: "manual",
      satisfaction_mode: "deployment_stage" as const,
      required_deployment_stage_name: "staging",
      manual: true,
      pending: false,
      succeeded: false,
      unresolved_slug: null,
      depends_on_epic: null,
      depends_on_job: {
        id: 5762,
        kind: "issue",
        state: "closed",
        summary_state: "closed",
        epic_id: 18,
        repository_slug: "tkadauke/syrus",
        issue_number: 5762,
        issue_title: "Add overview briefing base",
        branch_name: "syrus/issue-5762",
        pr_number: 5762,
        job_path: "/jobs/5762"
      }
    }

    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", summary_state: "queued", epic_id: 18 },
        epic: {
          id: 18,
          number: 18,
          display_number: "EPIC-18",
          title: "Operator briefing",
          state: "in_progress",
          epic_path: "/epics/18"
        },
        dependencies: [dependency],
        unsatisfied_dependencies: [dependency]
      })
    )

    expect(screen.getByText(/waiting for JOB-5762 to reach staging/)).toBeInTheDocument()
    expect(screen.queryByText(/waiting on the Epic's dependency order/)).not.toBeInTheDocument()
    expect(screen.queryByText(/once that PR merges/)).not.toBeInTheDocument()
  })

  it("hides same-epic dependency blockers while the job is actively implementing", () => {
    const dependency = {
      id: 12,
      source: "parsed",
      manual: false,
      pending: false,
      succeeded: false,
      unresolved_slug: null,
      depends_on_epic: null,
      depends_on_job: {
        id: 5762,
        kind: "issue",
        state: "implemented",
        summary_state: "implemented",
        epic_id: 18,
        repository_slug: "tkadauke/syrus",
        issue_number: 5762,
        issue_title: "Add overview briefing base",
        branch_name: "syrus/issue-5762",
        pr_number: 5762,
        job_path: "/jobs/5762"
      }
    }

    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "running", summary_state: "running", epic_id: 18 },
        dependencies: [dependency],
        unsatisfied_dependencies: [dependency]
      })
    )

    expect(screen.queryByText("Blocked on:")).not.toBeInTheDocument()
    expect(screen.queryByText(/waiting on the Epic's dependency order/)).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Override and force-run" })).not.toBeInTheDocument()
  })

  it("hides same-epic dependency blockers once the job is implemented", () => {
    const dependency = {
      id: 12,
      source: "parsed",
      manual: false,
      pending: false,
      succeeded: false,
      unresolved_slug: null,
      depends_on_epic: null,
      depends_on_job: {
        id: 5762,
        kind: "issue",
        state: "implemented",
        summary_state: "implemented",
        epic_id: 18,
        repository_slug: "tkadauke/syrus",
        issue_number: 5762,
        issue_title: "Add overview briefing base",
        branch_name: "syrus/issue-5762",
        pr_number: 5762,
        job_path: "/jobs/5762"
      }
    }

    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "implemented", summary_state: "implemented", epic_id: 18 },
        dependencies: [dependency],
        unsatisfied_dependencies: [dependency]
      })
    )

    expect(screen.queryByText("Blocked on:")).not.toBeInTheDocument()
    expect(screen.queryByText(/waiting on the Epic's dependency order/)).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Override and force-run" })).not.toBeInTheDocument()
  })

  it("renders epic dependency rows with a link to the epic and a remove button", () => {
    const epicDependency = {
      id: 20,
      source: "manual",
      manual: true,
      pending: false,
      succeeded: false,
      unresolved_slug: null,
      depends_on_job: null,
      depends_on_epic: {
        id: 5,
        number: 155,
        slug: "EPIC-155",
        title: "Platform migration",
        state: "in_progress",
        repository_slug: "tkadauke/syrus",
        display_number: "EPIC-155",
        epic_path: "/epics/EPIC-155"
      }
    }

    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "queued", summary_state: "queued" },
        dependencies: [epicDependency],
        unsatisfied_dependencies: [epicDependency],
        epic_dependency_target_options: []
      })
    )

    expect(screen.getByText("Blocked on:")).toBeInTheDocument()
    const epicLink = screen.getAllByRole("link", { name: /EPIC-155 — Platform migration/ })[0]
    expect(epicLink).toHaveAttribute("href", "/app-shell/epics/EPIC-155")
    expect(screen.getByRole("button", { name: "Remove" })).toBeInTheDocument()
    expect(screen.getByText("Not yet satisfied")).toBeInTheDocument()
  })

  it.each([
    ["+ Add dependency", "JOB-12 — Replacement"],
    ["+ Add epic dependency", "EPIC-10 — Replacement"]
  ])("lets operators cancel %s without selecting an open result", (action, result) => {
    const options = {
      dependency_target_options: [{ label: "JOB-12 — Replacement", value: "job:12" }],
      epic_dependency_target_options: [{ label: "EPIC-10 — Replacement", value: 10 }]
    }
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(options))
    renderJobDetail(jobPayload(options))
    const panel = within(screen.getByTestId("job-dependencies"))
    fireEvent.click(panel.getByRole("button", { name: action }))
    const cancel = panel.getByRole("button", { name: "Cancel" })
    const option = panel.getByRole("button", { name: result })
    expect(cancel.compareDocumentPosition(option) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    fireEvent.click(cancel)
    expect(panel.queryByRole("searchbox")).not.toBeInTheDocument()

    fireEvent.click(panel.getByRole("button", { name: action }))
    fireEvent.keyDown(panel.getByRole("searchbox"), { key: "Escape" })
    expect(panel.queryByText(result)).not.toBeInTheDocument()
    expect(panel.getByRole("button", { name: action })).toBeInTheDocument()
    expect(fetchSpy.mock.calls.some(([, init]) => init?.method === "POST")).toBe(false)
  })

  it("shows the add epic dependency picker when epics are available", () => {
    renderJobDetail(
      jobPayload({
        epic_dependency_target_options: [
          { label: "EPIC-10 — Widget redesign", value: 10 },
          { label: "EPIC-11 — API overhaul", value: 11 }
        ]
      })
    )

    fireEvent.click(screen.getByRole("button", { name: "+ Add epic dependency" }))

    expect(screen.getByPlaceholderText("Type to search...")).toBeInTheDocument()
    expect(screen.getByText("EPIC-10 — Widget redesign")).toBeInTheDocument()
    expect(screen.getByText("EPIC-11 — API overhaul")).toBeInTheDocument()
  })

  it("ranks an exact epic slug first when searching epic dependencies", () => {
    renderJobDetail(
      jobPayload({
        epic_dependency_target_options: [
          { label: "EPIC-10 — Newer epic", value: 10 },
          { label: "EPIC-1 — Exact epic", value: 1 }
        ]
      })
    )

    fireEvent.click(screen.getByRole("button", { name: "+ Add epic dependency" }))
    fireEvent.change(screen.getByPlaceholderText("Type to search..."), { target: { value: "epic-1" } })

    const items = screen.getAllByText(/^EPIC-1/)
    expect(items[0]).toHaveTextContent("EPIC-1 — Exact epic")
    expect(items[1]).toHaveTextContent("EPIC-10 — Newer epic")
  })

  it("expands the feedback panel and disables Submit when the body is empty", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "implemented", summary_state: "implemented" }
      })
    )

    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))

    expect(screen.getByPlaceholderText("What should be changed?")).toHaveAttribute("rows", "4")
    expect(screen.getByRole("button", { name: "Submit" })).toBeDisabled()
  })

  it("submits feedback, collapses the panel, and shows a success notice", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ workflow: { id: 2, trigger_kind: "chat_feedback" } }, 201))
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "implemented", summary_state: "implemented" }
      })
    )

    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))
    fireEvent.change(screen.getByPlaceholderText("What should be changed?"), { target: { value: "Tighten the copy." } })
    fireEvent.click(screen.getByRole("button", { name: "Submit" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/1/chat_feedback",
        expect.objectContaining({
          method: "POST",
          body: JSON.stringify({ body: "Tighten the copy." }),
          headers: expect.objectContaining({ "Content-Type": "application/json" })
        })
      )
    })
    await waitFor(() => {
      expect(screen.queryByPlaceholderText("What should be changed?")).not.toBeInTheDocument()
    })
    expect(screen.getByText("Feedback submitted — a new workflow will start shortly.")).toBeInTheDocument()
  })

  it("submits feedback on Cmd-Enter", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ workflow: { id: 2, trigger_kind: "chat_feedback" } }, 201))
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "implemented", summary_state: "implemented" }
      })
    )

    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))
    const textarea = screen.getByPlaceholderText("What should be changed?")
    fireEvent.change(textarea, { target: { value: "Tighten the copy." } })
    fireEvent.keyDown(textarea, { key: "Enter", metaKey: true })

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/1/chat_feedback",
        expect.objectContaining({
          method: "POST",
          body: JSON.stringify({ body: "Tighten the copy." })
        })
      )
    })
  })

  it("submits feedback on Ctrl-Enter", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ workflow: { id: 2, trigger_kind: "chat_feedback" } }, 201))
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "implemented", summary_state: "implemented" }
      })
    )

    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))
    const textarea = screen.getByPlaceholderText("What should be changed?")
    fireEvent.change(textarea, { target: { value: "Tighten the copy." } })
    fireEvent.keyDown(textarea, { key: "Enter", ctrlKey: true })

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/1/chat_feedback",
        expect.objectContaining({
          method: "POST",
          body: JSON.stringify({ body: "Tighten the copy." })
        })
      )
    })
  })

  it("does not submit feedback on plain Enter", () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ workflow: { id: 2, trigger_kind: "chat_feedback" } }, 201))
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "implemented", summary_state: "implemented" }
      })
    )

    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))
    const textarea = screen.getByPlaceholderText("What should be changed?")
    fireEvent.change(textarea, { target: { value: "Tighten the copy." } })
    fireEvent.keyDown(textarea, { key: "Enter" })

    expectNoWrites(fetchSpy.mock.calls)
  })

  it("shows an inline error when feedback submission fails", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async (url) =>
      String(url).endsWith("/chat_feedback")
        ? jsonResponse({ error: { message: "Job already has active feedback." } }, 422)
        : jsonResponse({ candidates: [], denied_reviews: [] })
    )
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "failed", summary_state: "failed" }
      })
    )

    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))
    fireEvent.change(screen.getByPlaceholderText("What should be changed?"), { target: { value: "Try another approach." } })
    fireEvent.click(screen.getByRole("button", { name: "Submit" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("Job already has active feedback.")
    expect(screen.getByPlaceholderText("What should be changed?")).toBeInTheDocument()
  })

  it("renders the Give feedback action in the overflow menu when only Coding Mode feedback is allowed", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "approved", summary_state: "approved" },
        actions: { ...jobPayload().actions, can_open_in_coding_mode: true }
      })
    )

    openOverflowMenu()

    expect(screen.getByRole("menuitem", { name: "Give feedback" })).toBeInTheDocument()
  })

  it("opens an implemented Job directly in Coding Mode chat from the actions menu", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        {
          redirect_to: "/chats/42",
          message: "Opened Coding Mode chat."
        },
        200
      )
    )
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "implemented", summary_state: "implemented" },
        actions: { ...jobPayload().actions, can_open_in_coding_mode: true }
      }),
      { showLocation: true }
    )

    fireEvent.click(screen.getByRole("button", { name: "More actions" }))
    fireEvent.click(screen.getByRole("menuitem", { name: "Open in Coding Mode" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/1/open_in_coding_mode",
        expect.objectContaining({
          method: "POST"
        })
      )
    })
    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/chats/42"))
  })

  it("hides the Give feedback action when no feedback action is allowed", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "running", summary_state: "running" }
      })
    )

    openOverflowMenu()

    expect(screen.queryByRole("menuitem", { name: "Give feedback" })).not.toBeInTheDocument()
  })

  it("only offers the Open in Coding Chat action when direct feedback is not allowed", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "approved", summary_state: "approved" },
        actions: { ...jobPayload().actions, can_open_in_coding_mode: true }
      })
    )

    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))

    expect(screen.getByRole("button", { name: "Open in Coding Chat" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Submit" })).not.toBeInTheDocument()
  })

  it("offers both actions in the feedback panel when both are allowed", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "implemented", summary_state: "implemented" },
        actions: { ...jobPayload().actions, can_open_in_coding_mode: true }
      })
    )

    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))

    expect(screen.getByRole("button", { name: "Submit" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Open in Coding Chat" })).toBeInTheDocument()
  })

  it("opens request-changes feedback in Coding Mode chat", async () => {
    const fetchSpy = vi
      .spyOn(window, "fetch")
      .mockResolvedValue(jsonResponse({ redirect_to: "/chats/42", message: "Opened Coding Mode chat and queued your feedback." }, 200))
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "approved", summary_state: "approved" },
        actions: { ...jobPayload().actions, can_open_in_coding_mode: true }
      }),
      { showLocation: true }
    )

    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))
    expect(screen.queryByRole("button", { name: "Create Job" })).not.toBeInTheDocument()
    fireEvent.change(screen.getByPlaceholderText("What should be changed?"), { target: { value: "  Tighten the copy.  " } })
    fireEvent.click(screen.getByRole("button", { name: "Open in Coding Chat" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/1/open_in_coding_mode",
        expect.objectContaining({
          method: "POST",
          body: JSON.stringify({ feedback: "Tighten the copy." })
        })
      )
    })
    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/chats/42"))
  })

  it("shows an inline error when request-changes submission fails", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ error: { message: "Feedback can't be blank." } }, 422))
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "approved", summary_state: "approved" },
        actions: { ...jobPayload().actions, can_open_in_coding_mode: true }
      })
    )

    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))
    fireEvent.change(screen.getByPlaceholderText("What should be changed?"), { target: { value: "x" } })
    fireEvent.click(screen.getByRole("button", { name: "Open in Coding Chat" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("Feedback can't be blank.")
    expect(screen.getByPlaceholderText("What should be changed?")).toBeInTheDocument()
  })

  it("shows the blocked reason instead of a false success toast when starting an admission-blocked workflow", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ error: { message: "Blocked: workflow admission budget — see job card for details." } }, 422))
    const payload = jobPayload({
      job: { ...baseJob(), state: "open", summary_state: "open" }
    })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_start: true } })

    fireEvent.click(screen.getByRole("button", { name: "Start Run" }))

    expect(await screen.findByText("Blocked: workflow admission budget — see job card for details.")).toBeInTheDocument()
    expect(screen.queryByText("Initial workflow enqueued.")).not.toBeInTheDocument()
  })

  // A Job the classifier could not place waits on a person. Accept and Reject
  // are the decision; Move to backlog just relocates it to another place
  // nothing acts on, so it is not offered here.
  it("offers Accept and Reject for a job the classifier could not place", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Job accepted.", job: { id: 1, state: "queued" } }))
    const payload = jobPayload({
      job: {
        ...baseJob(),
        state: "triaging",
        summary_state: "triaging",
        triaging_reason: "classifier_uncertain",
        triaging_uncertainty_reason: "invalid JSON: expected an object"
      }
    })
    renderJobDetail({
      ...payload,
      actions: {
        ...payload.actions,
        can_approve: false,
        can_move_to_backlog: false,
        can_accept_triage: true,
        can_reject_triage: true
      },
      paths: {
        ...payload.paths,
        app_accept_triage_path: "/api/v1/app/jobs/1/accept_triage",
        app_reject_triage_path: "/api/v1/app/jobs/1/reject_triage"
      }
    })

    expect(screen.getByText("Needs your decision")).toBeInTheDocument()
    expect(screen.getByText("invalid JSON: expected an object")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Move to backlog" })).not.toBeInTheDocument()

    openOverflowMenu()
    expect(screen.getByRole("menuitem", { name: "Reject" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Accept" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/accept_triage", expect.objectContaining({ method: "POST" }))
    })
  })

  it("hides the triage decision for a job the classifier is still working on", () => {
    const payload = jobPayload({
      job: { ...baseJob(), state: "triaging", summary_state: "triaging", triaging_reason: "classifier_pending" }
    })
    renderJobDetail(payload)

    expect(screen.queryByText("Needs your decision")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Accept" })).not.toBeInTheDocument()
  })

  it("renders classification attempts and distinguishes in-flight attempts", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), state: "triaging", summary_state: "triaging", triaging_reason: "classifier_pending" },
        classification_attempts: [
          {
            id: 2,
            started_at: "2026-10-09T15:00:00Z",
            finished_at: null,
            duration_seconds: null,
            in_flight: true,
            outcome: null,
            decision: null,
            error: null,
            raw_output: null,
            agent_provider: "codex",
            spawned_process_id: 99,
            spawned_process_path: "/admin/processes/99",
            spawned_process_outcome: null
          },
          {
            id: 1,
            started_at: "2026-10-09T14:00:00Z",
            finished_at: "2026-10-09T14:00:42Z",
            duration_seconds: 42,
            in_flight: false,
            outcome: "uncertain",
            decision: null,
            error: "invalid JSON: expected an object",
            raw_output: "not json",
            agent_provider: "codex",
            spawned_process_id: 98,
            spawned_process_path: "/admin/processes/98",
            spawned_process_outcome: "failed"
          }
        ]
      })
    )

    expect(screen.getByRole("heading", { name: "Classification attempts" })).toBeInTheDocument()
    expect(screen.getByText("in flight")).toBeInTheDocument()
    expect(screen.getByText("invalid JSON: expected an object")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Process #99" })).toHaveAttribute("href", "/app-shell/admin/processes/99")
  })

  it("explains investigation-proposed jobs awaiting triage", () => {
    const payload = jobPayload({
      job: { ...baseJob(), state: "triaging", summary_state: "triaging", triaging_reason: "proposed_job" }
    })
    renderJobDetail({
      ...payload,
      actions: { ...payload.actions, can_accept_triage: true, can_reject_triage: true },
      paths: {
        ...payload.paths,
        app_accept_triage_path: "/api/v1/app/jobs/1/accept_triage",
        app_reject_triage_path: "/api/v1/app/jobs/1/reject_triage"
      }
    })

    expect(screen.getByText("Proposed follow-up")).toBeInTheDocument()
    expect(screen.getByText("An investigation proposed this Job. Accept to queue it for work, or Reject to close it.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Accept" })).toBeInTheDocument()
  })

  it("shows Release from backlog instead of Start Run for backlogged jobs", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Job released from backlog.", job: { id: 1, state: "queued" } }))
    const payload = jobPayload({
      job: { ...baseJob(), state: "backlog", summary_state: "backlog", kind: "direct" }
    })
    renderJobDetail({
      ...payload,
      actions: { ...payload.actions, can_start: false, can_release_from_backlog: true }
    })

    expect(screen.getAllByText("Backlog").length).toBeGreaterThan(0)
    expect(screen.queryByRole("button", { name: "Start Run" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Release from backlog" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/release_from_backlog", expect.objectContaining({ method: "POST" }))
    })
  })

  it("offers a backlog-worded cancel action for a backlogged job and dispatches it to the cancel endpoint", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Cancellation requested.", job: { id: 1, state: "closed" } }))
    const payload = jobPayload({
      job: { ...baseJob(), state: "backlog", summary_state: "backlog", kind: "direct" }
    })
    renderJobDetail({
      ...payload,
      actions: { ...payload.actions, can_start: false, can_release_from_backlog: true, can_move_to_backlog: true, can_cancel: true }
    })

    expect(screen.queryByRole("button", { name: "Cancel" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "More actions" }))
    fireEvent.click(screen.getByRole("menuitem", { name: "Remove from backlog" }))

    await waitFor(() => {
      expect(screen.getByRole("dialog")).toBeInTheDocument()
    })
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/cancel", expect.objectContaining({ method: "POST" }))
    })
  })

  it("offers 'Chat about this' when the job has no chat origin", () => {
    const payload = jobPayload({ actions: { ...jobPayload().actions, can_start_chat: true } })

    renderJobDetail(payload)

    expect(screen.getAllByRole("button", { name: "Chat about this" })).toHaveLength(1)
    expect(screen.queryByRole("link", { name: /Chat/ })).not.toBeInTheDocument()
  })

  it("keeps the mobile chat affordance compact and on the same row as header actions", () => {
    const payload = jobPayload({
      job: { ...baseJob(), state: "implemented", summary_state: "implemented" },
      actions: { ...jobPayload().actions, can_start_chat: true, can_approve: true }
    })

    renderJobDetail(payload)

    const chatButton = screen.getByRole("button", { name: "Chat about this" })
    const toolbar = screen.getByTestId("job-header-toolbar")
    const actionSlot = screen.getByTestId("job-header-actions")

    expect(toolbar).toContainElement(chatButton)
    expect(toolbar).toContainElement(actionSlot)
    expect(toolbar).toHaveClass("flex-row", "flex-wrap", "items-center", "justify-between")
    expect(actionSlot).toHaveClass("w-auto")
    expect(within(chatButton).getByText("Chat")).toHaveClass("sm:hidden")
    expect(within(chatButton).getByText("Chat about this")).toHaveClass("hidden", "sm:inline")
    expect(screen.getByRole("button", { name: "Approve" })).toBeInTheDocument()
  })

  it("keeps one consolidated chat affordance when a source chat and start permission are both present", () => {
    const payload = jobPayload({
      job: {
        ...baseJob(),
        source_chat: {
          chat_id: 4,
          chat_title: "Roadmap chat",
          proposal_id: 9,
          proposal_kind: "syrus_issue",
          message_id: 12,
          path: "/chats/4#message-12",
          label: "Job proposal in Roadmap chat"
        }
      },
      actions: { ...jobPayload().actions, can_start_chat: true }
    })

    renderJobDetail(payload)

    expect(screen.queryByRole("button", { name: "Chat about this" })).not.toBeInTheDocument()
    expect(screen.getAllByRole("link", { name: "Chat" })).toHaveLength(1)
    expect(screen.getByRole("link", { name: "Chat" })).toHaveAttribute("href", "/app-shell/chats/4#message-12")
  })

  it("hides 'Chat about this' once a discussion chat is linked, showing a link to it instead", () => {
    const payload = jobPayload({
      job: { ...baseJob(), discussion_chat: { chat_id: 9, chat_title: "Bug triage", path: "/chats/9" } },
      actions: { ...jobPayload().actions, can_start_chat: true }
    })

    renderJobDetail(payload)

    expect(screen.queryByRole("button", { name: "Chat about this" })).not.toBeInTheDocument()
    const link = screen.getByRole("link", { name: /Bug triage/ })
    expect(link).toHaveAttribute("href", "/app-shell/chats/9")
  })

  it("opens a prompt modal before starting a discussion chat", () => {
    const payload = jobPayload({ actions: { ...jobPayload().actions, can_start_chat: true } })

    renderJobDetail(payload)

    expect(screen.queryByRole("dialog", { name: "Start Job chat" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Chat about this" }))

    const dialog = screen.getByRole("dialog", { name: "Start Job chat" })
    expect(within(dialog).getByLabelText("Prompt")).toBeInTheDocument()
    expect(within(dialog).getByRole("button", { name: "Cancel" })).toBeInTheDocument()
    expect(within(dialog).getByRole("button", { name: "Start chat" })).toBeInTheDocument()
  })

  it("closes the discussion chat prompt modal without starting a chat", () => {
    const fetchSpy = vi.spyOn(window, "fetch")
    const payload = jobPayload({ actions: { ...jobPayload().actions, can_start_chat: true } })

    renderJobDetail(payload)
    fireEvent.click(screen.getByRole("button", { name: "Chat about this" }))
    fireEvent.change(screen.getByLabelText("Prompt"), { target: { value: "Explain this Job." } })
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }))

    expect(screen.queryByRole("dialog", { name: "Start Job chat" })).not.toBeInTheDocument()
    expectNoWrites(fetchSpy.mock.calls)
  })

  it("starts a discussion chat with the prompt payload and navigates to it", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Chat started.", redirect_to: "/chats/9" }))
    const payload = jobPayload({ actions: { ...jobPayload().actions, can_start_chat: true } })

    renderJobDetail(payload, { showLocation: true })
    fireEvent.click(screen.getByRole("button", { name: "Chat about this" }))
    fireEvent.change(screen.getByLabelText("Prompt"), { target: { value: "Please explain what is blocked." } })
    fireEvent.click(screen.getByRole("button", { name: "Start chat" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/1/start_chat",
        expect.objectContaining({
          body: JSON.stringify({ message: "Please explain what is blocked." }),
          method: "POST"
        })
      )
      expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/chats/9")
    })
  })

  it("disables the discussion chat prompt actions while creation is pending", async () => {
    let resolveStartChat: (response: Response) => void = () => {}
    vi.spyOn(window, "fetch").mockImplementation(
      () =>
        new Promise((resolve) => {
          resolveStartChat = resolve
        })
    )
    const payload = jobPayload({ actions: { ...jobPayload().actions, can_start_chat: true } })

    renderJobDetail(payload)
    fireEvent.click(screen.getByRole("button", { name: "Chat about this" }))
    fireEvent.change(screen.getByLabelText("Prompt"), { target: { value: "Please explain what is blocked." } })
    fireEvent.click(screen.getByRole("button", { name: "Start chat" }))

    await waitFor(() => {
      expect(screen.getByRole("button", { name: "Submitting..." })).toBeDisabled()
      expect(screen.getByRole("button", { name: "Cancel" })).toBeDisabled()
      expect(screen.getByLabelText("Prompt")).toBeDisabled()
    })

    resolveStartChat(jsonResponse({ message: "Chat started.", redirect_to: "/chats/9" }))
  })

  it("shows discussion chat prompt errors", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ error: { message: "Unable to create chat." } }, 422))
    const payload = jobPayload({ actions: { ...jobPayload().actions, can_start_chat: true } })

    renderJobDetail(payload)
    fireEvent.click(screen.getByRole("button", { name: "Chat about this" }))
    fireEvent.change(screen.getByLabelText("Prompt"), { target: { value: "Please explain what is blocked." } })
    fireEvent.click(screen.getByRole("button", { name: "Start chat" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("Unable to create chat.")
    expect(screen.getByRole("dialog", { name: "Start Job chat" })).toBeInTheDocument()
  })

  it("shows Retry PR ingestion for a failed external PR job and dispatches it after confirmation", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Retrying PR ingestion...", job: { id: 1, state: "queued" } }))
    const payload = jobPayload({
      job: { ...baseJob(), kind: "external_pr", state: "failed", summary_state: "failed", external_pr_number: 55 }
    })
    renderJobDetail({
      ...payload,
      actions: { ...payload.actions, can_retry_pr_ingestion: true },
      paths: { ...payload.paths, app_retry_pr_ingestion_path: "/api/v1/app/jobs/1/retry_pr_ingestion" }
    })

    fireEvent.click(screen.getByRole("button", { name: "Retry PR ingestion" }))
    await waitFor(() => {
      expect(screen.getByRole("dialog")).toBeInTheDocument()
    })
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/retry_pr_ingestion", expect.objectContaining({ method: "POST" }))
    })
  })

  it("does not show Retry PR ingestion when can_retry_pr_ingestion is false", () => {
    const payload = jobPayload({
      job: { ...baseJob(), kind: "external_pr", state: "failed", summary_state: "failed", external_pr_number: 55 }
    })
    renderJobDetail({
      ...payload,
      actions: { ...payload.actions, can_retry_pr_ingestion: false }
    })

    expect(screen.queryByRole("button", { name: "Retry PR ingestion" })).not.toBeInTheDocument()
  })

  it("renders the issue body as markdown", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          issue_body: "## Problem\n\nFix `JobDetail` and read [the docs](/docs).\n\n1. Render markdown"
        }
      })
    )

    const panel = screen.getByRole("heading", { name: "Issue" }).closest("section")
    expect(panel).not.toBeNull()
    expect(within(panel as HTMLElement).getByRole("heading", { name: "Problem" })).toBeInTheDocument()
    expect(within(panel as HTMLElement).getByText("JobDetail").tagName).toBe("CODE")
    expect(within(panel as HTMLElement).getByRole("link", { name: "the docs" })).toHaveAttribute("href", "/docs")
    expect(within(panel as HTMLElement).getByText("Render markdown")).toBeInTheDocument()
  })

  it("clamps issue and agent summary prose on mobile with accessible expand controls", () => {
    vi.spyOn(HTMLElement.prototype, "clientHeight", "get").mockReturnValue(80)
    vi.spyOn(HTMLElement.prototype, "scrollHeight", "get").mockReturnValue(160)

    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          issue_body: "First issue line.\n\nSecond issue line.\n\nThird issue line.\n\nFourth issue line.\n\nFifth issue line.\n\nSixth issue line."
        },
        summary: {
          run_id: 1,
          text: "First summary line.\n\nSecond summary line.\n\nThird summary line.\n\nFourth summary line.\n\nFifth summary line.\n\nSixth summary line.",
          finished_at: "2026-08-01T12:00:00Z"
        }
      })
    )

    const issuePanel = screen.getByRole("heading", { name: "Issue" }).closest("section") as HTMLElement
    const summaryPanel = screen.getByRole("heading", { name: "Agent summary" }).closest("section") as HTMLElement
    const issueContent = within(issuePanel).getByText("First issue line.").closest("[id^='job-prose']") as HTMLElement
    const summaryContent = within(summaryPanel).getByText("First summary line.").closest("[id^='job-prose']") as HTMLElement
    const issueToggle = within(issuePanel).getByRole("button", { name: "Show more" })
    const summaryToggle = within(summaryPanel).getByRole("button", { name: "Show more" })

    expect(issueContent).toHaveClass("line-clamp-5", "sm:line-clamp-none")
    expect(summaryContent).toHaveClass("line-clamp-5", "sm:line-clamp-none")
    expect(issueToggle).toHaveAttribute("aria-controls", issueContent.id)
    expect(issueToggle).toHaveAttribute("aria-expanded", "false")
    expect(summaryToggle).toHaveAttribute("aria-controls", summaryContent.id)

    fireEvent.click(issueToggle)

    expect(issueContent).not.toHaveClass("line-clamp-5")
    expect(within(issuePanel).getByRole("button", { name: "Show less" })).toHaveAttribute("aria-expanded", "true")
    expect(summaryContent).toHaveClass("line-clamp-5")
  })

  it("omits mobile expand controls when issue and summary prose fit within the clamp", () => {
    vi.spyOn(HTMLElement.prototype, "clientHeight", "get").mockReturnValue(80)
    vi.spyOn(HTMLElement.prototype, "scrollHeight", "get").mockReturnValue(80)

    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), issue_body: "The complete issue description fits." },
        summary: { run_id: 1, text: "The complete agent summary fits.", finished_at: "2026-08-01T12:00:00Z" }
      })
    )

    const issuePanel = screen.getByRole("heading", { name: "Issue" }).closest("section") as HTMLElement
    const summaryPanel = screen.getByRole("heading", { name: "Agent summary" }).closest("section") as HTMLElement

    expect(within(issuePanel).queryByRole("button", { name: "Show more" })).not.toBeInTheDocument()
    expect(within(summaryPanel).queryByRole("button", { name: "Show more" })).not.toBeInTheDocument()
  })

  it("constrains the Summary tab grid columns so a wide code block scrolls instead of widening the page", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          issue_body: '```json\n{ "line": "this line is intentionally very long to exceed the column width" }\n```'
        }
      })
    )

    const panel = screen.getByRole("heading", { name: "Issue" }).closest("section")
    expect(panel).not.toBeNull()

    const grid = (panel as HTMLElement).closest(".grid") as HTMLElement | null
    expect(grid).not.toBeNull()
    expect(grid).toHaveClass("grid-cols-1")

    const column = (panel as HTMLElement).parentElement
    expect(column).not.toBeNull()
    expect(column).toHaveClass("min-w-0")

    const codeBlock = within(panel as HTMLElement)
      .getByText(/intentionally very long/)
      .closest("pre")
    expect(codeBlock?.parentElement).toHaveClass("overflow-x-auto")
  })

  it("hides workflow terminal actions when the feature flag is disabled", () => {
    renderJobDetail(
      jobPayload({
        workflows: [workflow({ id: 4, slug: "WF-4" })],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    expect(screen.queryByRole("button", { name: "Open terminal in workspace" })).not.toBeInTheDocument()
  })

  it("shows the detected plugin set on a workflow card", () => {
    const { container } = renderJobDetail(
      jobPayload({
        workflows: [workflow({ id: 4, slug: "WF-4", artifacts: { detected_plugins: ["ruby", "syrus-rails", "javascript"] } })],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    expect(screen.getByText("Detected:")).toBeInTheDocument()
    expect(screen.getByText("ruby")).toBeInTheDocument()
    expect(screen.getByText("syrus-rails")).toBeInTheDocument()
    expect(screen.getByText("javascript")).toBeInTheDocument()

    const rubyIcon = container.querySelector('img[src="/plugin-icons/ruby.svg"]')
    expect(rubyIcon).toBeInTheDocument()
    expect(rubyIcon).toHaveClass("h-3.5", "w-3.5")
    expect(container.querySelector('img[src="/plugin-icons/syrus-rails.svg"]')).toBeInTheDocument()
    expect(container.querySelector('img[src="/plugin-icons/javascript.svg"]')).toBeInTheDocument()
  })

  it("omits the detected plugin line when nothing was detected", () => {
    renderJobDetail(
      jobPayload({
        workflows: [workflow({ id: 4, slug: "WF-4", artifacts: { detected_plugins: [] } })],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    expect(screen.queryByText(/Detected:/)).not.toBeInTheDocument()
  })

  it("renders ANSI color directives in run transcripts", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job_id: 1,
        run_id: 22,
        agent_diff: null,
        agent_diff_bytes: 0,
        logs_count: 1,
        logs: [
          {
            id: 1,
            sequence: 1,
            kind: "grade_log",
            chunk: "RUN \u001b[32mpassed\u001b[39m \u001b[33mwarned\u001b[39m",
            created_at: "2026-07-01T10:00:00Z"
          }
        ]
      })
    )

    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 4,
            steps: [
              step({
                id: 9,
                runs: [run({ id: 22, job_log_count: 1 })]
              })
            ]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Implement/ }))
    fireEvent.click(screen.getByRole("button", { name: "Transcript" }))

    expect(await screen.findByText("passed")).toHaveClass("text-emerald-700")
    expect(screen.getByText("warned")).toHaveClass("text-amber-700")
    expect(screen.getByTestId("run-transcript-log-stream")).not.toHaveTextContent("\u001b[32m")
  })

  it("shows start/finish timestamps and duration in the run row", () => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 6,
            steps: [
              step({
                id: 20,
                runs: [
                  run({
                    id: 40,
                    started_at: "2026-07-01T10:00:00Z",
                    finished_at: "2026-07-01T10:05:30Z"
                  })
                ]
              })
            ]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Implement/ }))

    expect(screen.getByText("Started")).toBeInTheDocument()
    expect(screen.getByText("finished")).toBeInTheDocument()
    expect(screen.getByText("(5m 30s)")).toBeInTheDocument()
  })

  it("shows a not-started placeholder when a run has no started_at", () => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 7,
            steps: [step({ id: 21, runs: [run({ id: 41, started_at: null, finished_at: null })] })]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Implement/ }))

    expect(screen.getByText("Not started yet")).toBeInTheDocument()
  })

  it("shows a Summary button in the run row for summarize steps and renders summary as markdown", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job_id: 1,
        run_id: 30,
        agent_diff: null,
        agent_diff_bytes: 0,
        logs_count: 1,
        logs: [{ id: 1, sequence: 1, kind: "assistant", chunk: "done", created_at: "2026-07-01T10:00:00Z" }]
      })
    )

    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 5,
            artifacts: { summary: "## Key changes\n\nFixed **all the bugs**." },
            steps: [step({ id: 10, kind: "summarize", display_name: "Summarize", runs: [run({ id: 30, job_log_count: 1 })] })]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Summarize/ }))

    expect(screen.getByText(/Run #30/)).toBeInTheDocument()
    const transcript = screen.getByRole("button", { name: "Transcript" })
    const artifact = screen
      .getAllByRole("button", { name: "Summary" })
      .find((button) => transcript.compareDocumentPosition(button) & Node.DOCUMENT_POSITION_FOLLOWING)!
    expect(artifact, "Summary should follow Transcript in the expanded run").toBeDefined()
    fireEvent.click(artifact)

    expect(await screen.findByRole("heading", { name: "Summary" })).toBeInTheDocument()
    expect(screen.getByRole("heading", { name: "Key changes" })).toBeInTheDocument()
    expect(screen.getByText("all the bugs", { selector: "strong" })).toBeInTheDocument()
  })

  it("renders run agent_summary as markdown in the run row", () => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 7,
            steps: [step({ id: 12, kind: "implement", display_name: "Implement", runs: [run({ id: 32, agent_summary: "## Result\n\nFixed **the bug**." })] })]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Implement/ }))

    expect(screen.getByRole("heading", { name: "Result" })).toBeInTheDocument()
    expect(screen.getByText("the bug", { selector: "strong" })).toBeInTheDocument()
  })

  it("renders a generic WorkflowWarning panel and files a fix Job from the (unedited, pre-filled) prompt", async () => {
    const fetchSpy = vi
      .spyOn(window, "fetch")
      .mockResolvedValue(
        jsonResponse({ message: "Fix Job JOB-99 filed.", warning: { id: 5, state: "pending", created_job_id: 99 }, job: { id: 99, slug: "JOB-99" } }, 201)
      )
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 8,
            steps: [
              step({
                id: 13,
                kind: "analyze_and_fix",
                display_name: "Analyze and fix",
                warnings: [
                  {
                    id: 5,
                    kind: "some_new_kind",
                    severity: "high",
                    title: "Something unusual happened",
                    evidence: { detail: "unexpected" },
                    suggested_prompt: "Investigate the unusual thing.",
                    state: "pending",
                    created_job_id: null,
                    created_at: null
                  }
                ]
              })
            ]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Analyze and fix/ }))

    // Rendering is driven purely by title/kind/evidence — no kind-specific
    // frontend code exists for "some_new_kind".
    expect(screen.getByText("Something unusual happened")).toBeInTheDocument()
    expect(screen.getByText("some new kind")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "File a fix Job" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/1/workflow_warnings/5/file_job",
        expect.objectContaining({
          method: "POST",
          body: JSON.stringify({ prompt: "Investigate the unusual thing." })
        })
      )
    })
  })

  it("renders retry and acknowledge controls for a failed post-implementation review", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Review retry enqueued." }))
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 8,
            steps: [
              step({
                id: 13,
                kind: "post_implementation_review",
                display_name: "Post-implementation review",
                warnings: [
                  {
                    id: 5,
                    kind: "post_implementation_review_failed",
                    severity: "medium",
                    title: "Post-implementation review did not produce notes",
                    evidence: { required_mcp_tools: ["submit_review_notes"] },
                    suggested_prompt: null,
                    state: "pending",
                    created_job_id: null,
                    created_at: null
                  }
                ]
              })
            ]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Post-implementation review/ }))
    const warningTitle = screen.getByText("Post-implementation review did not produce notes")
    expect(warningTitle.parentElement).toHaveClass("flex-col", "items-start", "sm:flex-row", "sm:items-center")
    expect(screen.getByText("post implementation review failed").parentElement).toHaveClass("max-w-full", "break-words")
    expect(screen.getByRole("button", { name: "Retry review" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Acknowledge and skip" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Retry review" }))
    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/workflow_warnings/5/retry_review", expect.objectContaining({ method: "POST" }))
    })
  })

  it.each([
    ["retry_succeeded", "Resolved after successful retry"],
    ["skipped", "Acknowledged and skipped"]
  ])("renders a %s post-implementation review as resolved without actions", (resolution, label) => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 8,
            steps: [
              step({
                id: 13,
                kind: "post_implementation_review",
                display_name: "Post-implementation review",
                warnings: [
                  {
                    id: 5,
                    kind: "post_implementation_review_failed",
                    severity: "medium",
                    title: "Post-implementation review did not produce notes",
                    evidence: { resolution, resolved_at: "2026-10-15T12:00:00Z" },
                    suggested_prompt: null,
                    state: "dismissed",
                    created_job_id: null,
                    created_at: null
                  }
                ]
              })
            ]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Post-implementation review/ }))

    expect(screen.getByText(label)).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Retry review" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Acknowledge and skip" })).not.toBeInTheDocument()
  })

  it("renders agent summary as markdown in the Summary tab", () => {
    renderJobDetail(
      jobPayload({
        summary: { run_id: 1, text: "## Summary\n\nFixed **the bug**.", finished_at: null }
      })
    )

    expect(screen.getByRole("heading", { name: "Summary" })).toBeInTheDocument()
    expect(screen.getByText("the bug", { selector: "strong" })).toBeInTheDocument()
  })

  it("wraps long test plan entries in the Summary tab instead of widening the card", () => {
    const longStep = [
      "Run CI=true",
      'BUNDLE_PATH="$PWD/vendor/bundle"',
      'BUNDLE_APP_CONFIG="$PWD/.bundle"',
      "bundle exec rspec",
      "spec/jobs/run_job_parallel_grader_projection_spec.rb",
      "source_snapshot_projection_metadata_fingerprint",
      "source_snapshot_metadata_invalid"
    ].join(" ")

    renderJobDetail(
      jobPayload({
        test_plan: { workflow_id: 1, steps: [longStep], notes: "Verify `very_long_inline_code_token_that_should_wrap_in_the_card`." }
      })
    )

    const panel = screen.getByRole("heading", { name: "Test plan" }).closest("section")
    expect(panel).toHaveClass("min-w-0", "overflow-x-auto")

    const item = screen.getByRole("listitem")
    expect(item).toHaveClass("min-w-0", "break-words", "[overflow-wrap:anywhere]")
    expect(screen.getByText("very_long_inline_code_token_that_should_wrap_in_the_card")).toBeInTheDocument()
  })

  it("shows a Test Plan button in the run row for test_plan steps", () => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 6,
            artifacts: { test_plan: { steps: ["Run bin/rspec", "Run bin/test-react"], notes: null } },
            steps: [step({ id: 11, kind: "test_plan", display_name: "Test plan", runs: [run({ id: 31, job_log_count: 1 })] })]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Test plan/ }))

    expect(screen.getByText(/Run #31/)).toBeInTheDocument()
    const transcript = screen.getByRole("button", { name: "Transcript" })
    const artifact = screen.getByRole("button", { name: "Test Plan" })
    expect(transcript.compareDocumentPosition(artifact) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    fireEvent.click(artifact)

    expect(screen.getByRole("heading", { name: "Test plan" })).toBeInTheDocument()
    const items = screen.getAllByRole("listitem")
    expect(items.map((i) => i.textContent)).toEqual(["Run bin/rspec", "Run bin/test-react"])
  })

  it("renders test plan notes as markdown in the step panel", () => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 8,
            artifacts: { test_plan: { steps: [], notes: "Run `bin/rspec` and verify **all** pass." } },
            steps: [step({ id: 13, kind: "test_plan", display_name: "Test plan", runs: [run({ id: 33, job_log_count: 0 })] })]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Test plan/ }))
    expect(screen.getByText(/Run #33/)).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Test Plan" }))

    expect(screen.getByText("bin/rspec").tagName).toBe("CODE")
    expect(screen.getByText("all").tagName).toBe("STRONG")
  })

  it("shows a Review button in the visual review run row and renders the captured verdict", () => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 9,
            artifacts: {
              visual_review_iterations: [
                {
                  iteration: 1,
                  verdict: "needs_work",
                  critique: "The screenshot shows missing weight units.",
                  artifacts: [
                    {
                      type: "visual_review_mobile_stats_run_34_1",
                      title: "Stats without units",
                      image_url: "/api/v1/app/workflows/9/visual_artifact?type=visual_review_mobile_stats_run_34_1",
                      content_type: "image/jpeg",
                      byte_size: 5678,
                      created_at: "2026-08-22T12:00:00Z"
                    }
                  ]
                }
              ]
            },
            steps: [step({ id: 14, kind: "visual_review", display_name: "Visual review", runs: [run({ id: 34, job_log_count: 0 })] })]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Visual review/ }))
    const runLabel = screen.getByText(/Run #34/)
    const review = screen
      .getAllByRole("button", { name: "Review" })
      .find((button) => runLabel.compareDocumentPosition(button) & Node.DOCUMENT_POSITION_FOLLOWING)
    expect(review).toBeDefined()
    fireEvent.click(review!)

    expect(screen.getByRole("heading", { name: "Visual review" })).toBeInTheDocument()
    expect(screen.getByText("Needs work")).toBeInTheDocument()
    expect(screen.getByText("The screenshot shows missing weight units.")).toBeInTheDocument()
    expect(screen.getByRole("img", { name: "Stats without units" })).toHaveAttribute(
      "src",
      "/api/v1/app/workflows/9/visual_artifact?type=visual_review_mobile_stats_run_34_1"
    )
  })

  it("renders a one-iteration visual review loop as a named grouped phase", () => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 10,
            artifacts: {
              visual_review_iterations: [{ iteration: 1, verdict: "approved", critique: "Looks clean.", artifacts: [] }]
            },
            steps: [
              step({ id: 15, kind: "implement", display_name: "Implement", position: 1, loop_id: "visual_review", iteration: 1, runs: [run({ id: 35 })] }),
              step({
                id: 16,
                kind: "visual_review",
                display_name: "Visual review",
                position: 2,
                loop_id: "visual_review",
                iteration: 1,
                runs: [run({ id: 36 })]
              })
            ]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Visual review/ }))

    expect(screen.queryByRole("button", { name: /^Loop\b/ })).not.toBeInTheDocument()
    expect(screen.getByText("Iteration 1")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: /Implement/ })).toBeInTheDocument()
  })

  it("renders a one-iteration adversarial review loop as a named grouped phase", () => {
    renderJobDetail(
      jobPayload({
        workflows: [
          workflow({
            id: 11,
            artifacts: {
              adversarial_review_iterations: [{ iteration: 1, verdict: "approved", critique: "Looks clean." }]
            },
            steps: [
              step({ id: 17, kind: "implement", display_name: "Implement", position: 1, loop_id: "adversarial_review", iteration: 1, runs: [run({ id: 37 })] }),
              step({
                id: 18,
                kind: "adversarial_review",
                display_name: "Adversarial review",
                position: 2,
                loop_id: "adversarial_review",
                iteration: 1,
                runs: [run({ id: 38 })]
              })
            ]
          })
        ],
        workflows_pagination: workflowPagination(1)
      }),
      { activeTab: "workflows" }
    )

    fireEvent.click(screen.getByRole("button", { name: /Adversarial review/ }))

    expect(screen.queryByRole("button", { name: /^Loop\b/ })).not.toBeInTheDocument()
    expect(screen.getByText("Iteration 1")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: /Implement/ })).toBeInTheDocument()
  })

  it("renders an auto-approval note with source and grader step link when approval_evidence is present", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          approval_status: { policy: "self", satisfied: true, pending_description: null, approvals_count: 0 },
          approval_evidence: {
            rule: "if_graders_pass",
            source: "ScheduledTask#7",
            grader_step_id: 42,
            grader_step_workflow_path: "/jobs/1?tab=workflows#workflow-9"
          }
        }
      })
    )

    expect(screen.getByText(/Auto-approved via if_graders_pass/)).toBeInTheDocument()
    expect(screen.getByText(/Source: ScheduledTask#7/)).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "View grader run" })).toHaveAttribute("href", "/app-shell/jobs/1?tab=workflows#workflow-9")
  })

  it("does not render an auto-approval note when approval_evidence is absent", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          approval_status: { policy: "self", satisfied: true, pending_description: null, approvals_count: 0 }
        }
      })
    )

    expect(screen.queryByText(/Auto-approved via/)).not.toBeInTheDocument()
  })

  it("renders invalidation evidence links when present", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          validity: "invalid",
          invalidation_evidence: ["https://github.com/acme/widgets/pull/12"]
        }
      })
    )

    expect(screen.getByText("Invalidation evidence")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "https://github.com/acme/widgets/pull/12" })).toHaveAttribute("href", "https://github.com/acme/widgets/pull/12")
  })

  it("does not render invalidation evidence when absent", () => {
    renderJobDetail(jobPayload({ job: { ...baseJob(), validity: "invalid" } }))

    expect(screen.queryByText("Invalidation evidence")).not.toBeInTheDocument()
  })

  it("renders a landing blocker override note when granted", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          landing_blocker_override_requested_at: "2026-08-10T09:00:00Z",
          landing_blocker_override_requested_by: { id: 5, display_name: "Ada Admin", email_address: "ada@example.com" }
        }
      })
    )

    expect(screen.getByText("Landing blocker override")).toBeInTheDocument()
    expect(screen.getByText(/Granted by Ada Admin at/)).toBeInTheDocument()
  })

  it("does not render a landing blocker override note when never requested", () => {
    renderJobDetail(jobPayload({ job: baseJob() }))

    expect(screen.queryByText("Landing blocker override")).not.toBeInTheDocument()
  })
})

describe("JobDetailRoute", () => {
  afterEach(() => {
    vi.restoreAllMocks()
  })

  it("publishes the Job revision for recovery and the dependency revision for administration", async () => {
    const payload = jobPayload({ job: { ...baseJob(), entity_revision: 23, action_revision: "dependencies" } })
    vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(payload))
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    const bootstrap = buildBootstrap(["job_detail"])
    queryClient.setQueryData(["bootstrap"], bootstrap)
    let read!: (owner: string) => unknown
    function Probe() {
      const store = useActionContext()!
      read = (owner) => store.snapshot(owner).current
      return null
    }
    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1"]}>
            <ActionScope bootstrap={bootstrap}>
              <Probe />
              <Routes>
                <Route element={<JobDetailRoute />} path="/jobs/:id" />
              </Routes>
            </ActionScope>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )
    await screen.findByRole("heading", { name: "Details" })
    expect(read("core.recovery")).toEqual({ type: "job", id: "1", revision: "23" })
    expect(read("core.administration")).toEqual({ type: "job", id: "1", revision: "dependencies" })
  })

  it("merges the lazy Review payload without requiring workflow details", async () => {
    const header = jobPayload({
      summary: null,
      test_plan: null,
      typed_artifacts: [],
      workflows: []
    })
    const reviewPayload = {
      summary: { run_id: 9, text: "Restored implementation summary.", finished_at: null },
      test_plan: { workflow_id: 2, steps: ["Run the Review regressions"], notes: null },
      review_artifacts: ["Adversarial review 1: approved - No regressions found."],
      typed_artifacts: [],
      review_contributions: [],
      visual_evidence: { captured_count: 0, submitted_count: 0, screenshots: [] },
      coverage: null
    }
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = requestUrl(input)
      if (url === "/api/v1/app/jobs/1") return Promise.resolve(jsonResponse(header))
      if (url === "/api/v1/app/jobs/1/tabs/review") return Promise.resolve(jsonResponse(reviewPayload))
      if (url.includes("/diff_review_comments")) {
        return Promise.resolve(jsonResponse({ job_id: 1, diff_review_version_id: 100, latest_version_id: 100, comments: [] }))
      }
      return Promise.resolve(
        jsonResponse({
          job_id: 1,
          base_ref: "base-sha",
          head_ref: "head-sha",
          merge_base_sha: "base-sha",
          default_ref: "main",
          branch_commits: [],
          truncated: false,
          diff_error: null,
          version: { id: 100, version_index: 1, base_sha: "base-sha", head_sha: "head-sha", label: "Version 1", reason: "initial" },
          versions: [{ id: 100, version_index: 1, base_sha: "base-sha", head_sha: "head-sha", label: "Version 1", reason: "initial", created_at: null }],
          files: []
        })
      )
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1?tab=review"]}>
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    expect(await screen.findByText("Restored implementation summary.")).toBeInTheDocument()
    expect(screen.queryByText("No summary yet")).not.toBeInTheDocument()
    expect(screen.queryByText("No artifacts")).not.toBeInTheDocument()
    const artifactsSection = screen.getByRole("heading", { name: "Review artifacts" }).closest("section") as HTMLElement
    fireEvent.click(within(artifactsSection).getByRole("button", { name: "Show" }))
    expect(screen.getByText("Run the Review regressions")).toBeInTheDocument()
    expect(screen.getByText("Adversarial review 1: approved - No regressions found.")).toBeInTheDocument()
    expect(fetchSpy.mock.calls.some(([input]) => requestUrl(input) === "/api/v1/app/jobs/1/tabs/review")).toBe(true)
  })

  it("preserves Review empty states after merging an empty lazy payload", async () => {
    const header = jobPayload({
      summary: null,
      test_plan: null,
      typed_artifacts: [],
      workflows: []
    })
    const reviewPayload = {
      summary: null,
      test_plan: null,
      review_artifacts: [],
      typed_artifacts: [],
      review_contributions: [],
      visual_evidence: { captured_count: 0, submitted_count: 0, screenshots: [] },
      coverage: null
    }
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = requestUrl(input)
      if (url === "/api/v1/app/jobs/1") return Promise.resolve(jsonResponse(header))
      if (url === "/api/v1/app/jobs/1/tabs/review") return Promise.resolve(jsonResponse(reviewPayload))
      if (url.includes("/diff_review_comments")) {
        return Promise.resolve(jsonResponse({ job_id: 1, diff_review_version_id: 100, latest_version_id: 100, comments: [] }))
      }
      return Promise.resolve(
        jsonResponse({
          job_id: 1,
          base_ref: "base-sha",
          head_ref: "head-sha",
          merge_base_sha: "base-sha",
          default_ref: "main",
          branch_commits: [],
          truncated: false,
          diff_error: null,
          version: { id: 100, version_index: 1, base_sha: "base-sha", head_sha: "head-sha", label: "Version 1", reason: "initial" },
          versions: [{ id: 100, version_index: 1, base_sha: "base-sha", head_sha: "head-sha", label: "Version 1", reason: "initial", created_at: null }],
          files: []
        })
      )
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1?tab=review"]}>
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    expect(await screen.findByText("No summary yet.")).toBeInTheDocument()
    expect(screen.getByText("No artifacts.")).toBeInTheDocument()
    expect(fetchSpy.mock.calls.some(([input]) => requestUrl(input) === "/api/v1/app/jobs/1/tabs/review")).toBe(true)
  })

  it("canonicalizes slug routes onto the numeric live-update cache key", async () => {
    const payload = jobPayload({ job: { ...baseJob(), id: 5 } })
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse(payload))
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))
    seedJobPanelQueries(queryClient, payload)

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/JOB-5?tab=summary"]}>
            <LocationProbe />
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/jobs/5?tab=summary"))
    expect(queryClient.getQueryData(["jobs", "5", "detail", ""])).toEqual(payload)
    await waitFor(() => {
      const requestedUrls = fetchSpy.mock.calls.map(([input]) => requestUrl(input))
      expect(requestedUrls).toEqual(
        expect.arrayContaining([
          "/api/v1/app/jobs/JOB-5",
          "/api/v1/app/jobs/5/tabs/summary",
          "/api/v1/app/jobs/5/pending_feedback",
          "/api/v1/app/jobs/5/provider_routing_rules"
        ])
      )
      expect(requestedUrls).not.toContain("/api/v1/app/jobs/5")
      expect(requestedUrls).not.toContainEqual(expect.stringMatching(/^\/api\/v1\/app\/jobs\/JOB-5\//))
    })
  })

  it("uses responsive page gutters while keeping the header and tab bar inset", async () => {
    const payload = jobPayload({
      landing_queue_entry: {
        position: 3,
        blocked_reason: { key: "auto_merge_not_enabled" },
        waiting_for_jobs: []
      },
      job: {
        ...baseJob(),
        pr_checks: {
          state: "pending",
          sha: "3bf7b4593d430ad7c5a75b0fecfe4fe3c34bfc4e",
          short_sha: "3bf7b45",
          checked_at: "2026-08-26T19:20:00Z",
          checks_url: "https://github.com/acme/widgets/pull/2796/checks"
        }
      }
    })
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1"]}>
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    const summaryTab = await screen.findByRole("button", { name: "Summary" })
    const main = screen.getByRole("main")
    expect(main).toHaveClass("px-0", "sm:px-[var(--space-page-x)]")
    expect(main).not.toHaveClass("px-[var(--space-page-x)]")

    const header = main.querySelector("header")
    expect(header).toHaveClass("px-4", "sm:px-0", "block", "space-y-3")
    expect(screen.getByTestId("job-header-actions").parentElement).toHaveClass(
      "flex",
      "flex-row",
      "flex-wrap",
      "items-center",
      "justify-between",
      "gap-x-3",
      "gap-y-3",
      "sm:gap-x-6"
    )

    const tabChrome = screen.getByRole("navigation", { name: "Job sections" }).parentElement
    expect(tabChrome).toHaveClass("px-4", "sm:px-0")

    const notices = await screen.findByRole("region", { name: "Job notices" })
    expect(notices).not.toHaveClass("mx-4")
    const noticeControls = within(notices).getByText("Notice 1 of 2").parentElement
    expect(noticeControls).toHaveClass("mx-4", "sm:mx-0")
    expect(within(noticeControls as HTMLElement).getByRole("button", { name: "Next notice" })).toBeInTheDocument()
    expect(summaryTab.closest("main")).toBe(main)
  })

  it("keeps the Agent Conversation tab selected on a direct visit", async () => {
    const payload = jobPayload()
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/jobs/1") return Promise.resolve(jsonResponse(payload))
      if (path === "/api/v1/app/jobs/1/agent_conversation") {
        return Promise.resolve(jsonResponse({ job_id: 1, nodes: [], edges: [] }))
      }
      return Promise.reject(new Error(`unexpected fetch ${path}`))
    })

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1?tab=conversation"]}>
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    const conversationTab = await screen.findByRole("button", { name: "Agent Conversation" })
    expect(conversationTab).toHaveClass("border-brand")
    expect(screen.getByRole("button", { name: "Summary" })).not.toHaveClass("border-brand")
    expect(await screen.findByText("No agent activity recorded for this Job yet.")).toBeInTheDocument()
  })

  it("falls back to Summary for stale direct visits to the removed Artifacts tab", async () => {
    const payload = jobPayload({
      typed_artifacts: [{ type: "rails_schema_erd", title: "Schema ERD", payload: {}, created_at: "2026-08-06T10:00:00Z", renderer_type: "erd_diagram" }]
    })
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1?tab=artifacts"]}>
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    const summaryTab = await screen.findByRole("button", { name: "Summary" })
    expect(summaryTab).toHaveClass("border-brand")
    expect(screen.queryByRole("button", { name: /Artifacts/ })).not.toBeInTheDocument()
    expect(screen.getByRole("heading", { name: "Details" })).toBeInTheDocument()
    expect(screen.queryByText("Schema ERD")).not.toBeInTheDocument()
  })

  it("keeps a failed merge-train retry primary and suppresses stale approve actions when switching to Workflows", async () => {
    const retryAction = { key: "retry_failed_step", label: "Rebuild merge train", path: "/api/v1/app/jobs/1/retry_failed_step" }
    const payload = jobPayload({
      job: {
        ...baseJob(),
        state: "approved",
        summary_state: "approved",
        approved_at: "2026-09-25T12:00:00Z",
        approved_via: "operator",
        approval_evidence: { rule: null, source: "operator", grader_step_id: null, grader_step_workflow_path: null },
        job_approvals: [{ id: 1, user_id: 1, user_email: "test@example.com", approved_at: "2026-09-25T12:00:00Z" }]
      },
      actions: { ...jobPayload().actions, can_approve: false, retry_failed_step_action: retryAction }
    })
    const workflowsPayload = {
      current_intent: null,
      work_units: [],
      workflows: [],
      workflows_pagination: payload.workflows_pagination,
      feature_flags: payload.feature_flags,
      actions: { ...payload.actions, can_approve: true, retry_failed_step_action: retryAction },
      paths: payload.paths
    }
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = String(input)
      if (path === "/api/v1/app/jobs/1") return Promise.resolve(jsonResponse(payload))
      if (path === "/api/v1/app/jobs/1/workflows") return Promise.resolve(jsonResponse(workflowsPayload))
      return Promise.reject(new Error(`unexpected fetch ${path}`))
    })

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1"]}>
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    expect(await screen.findByRole("button", { name: "Rebuild merge train" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Approve" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: /Workflows/ }))

    expect(await screen.findByRole("button", { name: "Rebuild merge train" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Approve" })).not.toBeInTheDocument()
  })

  it("keeps command actions fresh after returning from the Workflows tab", async () => {
    const detailPayload = jobPayload({
      job: { ...baseJob(), state: "implemented", summary_state: "implemented" },
      actions: { ...jobPayload().actions, can_approve: true, can_unapprove: false }
    })
    const workflowsPayload = {
      job_id: 1,
      current_intent: null,
      work_units: [],
      workflows: detailPayload.workflows,
      workflows_pagination: detailPayload.workflows_pagination,
      feature_flags: detailPayload.feature_flags,
      actions: detailPayload.actions,
      paths: detailPayload.paths
    }
    const approvedActions = { ...detailPayload.actions, can_approve: false, can_unapprove: true }
    const approvedDetailPayload = {
      ...detailPayload,
      job: { ...detailPayload.job, state: "approved", summary_state: "approved" },
      actions: approvedActions
    }
    let approved = false
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = requestUrl(input)
      if (path === "/api/v1/app/jobs/1") return Promise.resolve(jsonResponse(approved ? approvedDetailPayload : detailPayload))
      if (path === "/api/v1/app/jobs/1/workflows") return Promise.resolve(jsonResponse(workflowsPayload))
      if (path === "/api/v1/app/jobs/1/approve") {
        approved = true
        return Promise.resolve(
          jsonResponse({
            message: "Job approved.",
            job: { id: 1, state: "approved", summary_state: "approved" },
            actions: approvedActions
          })
        )
      }
      return Promise.reject(new Error(`unexpected fetch ${path}`))
    })

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1"]}>
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    fireEvent.click(await screen.findByRole("button", { name: /Workflows/ }))
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/workflows", expect.anything()))
    fireEvent.click(screen.getByRole("button", { name: "Summary" }))
    fireEvent.click(screen.getByRole("button", { name: "Approve" }))

    await waitFor(() => expect(screen.queryByRole("button", { name: "Approve" })).not.toBeInTheDocument())
    openOverflowMenu()
    expect(screen.getByRole("menuitem", { name: "Unapprove" })).toBeInTheDocument()
  })

  // Regression test for a plugin registering a `.tab` ui_slot whose key isn't
  // in JobDetail's hardcoded tab literal (e.g. a future "coverage" tab, only
  // "tests" happened to be pre-whitelisted). tabFromLocation must accept any
  // key present in the payload's ui_tabs, not just the hardcoded core set.
  it("keeps a plugin-contributed tab selected on a direct visit instead of resetting to Summary", async () => {
    const payload = jobPayload({
      ui_tabs: [{ id: "coverage-plugin-tab", component: "coverage_plugin/coverage_tab", order: 1, key: "coverage", label: "Coverage" }]
    })
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1?tab=coverage"]}>
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    const coverageTab = await screen.findByRole("button", { name: "Coverage" })
    expect(coverageTab).toHaveClass("border-brand")
    expect(screen.getByRole("button", { name: "Summary" })).not.toHaveClass("border-brand")
  })

  it("falls back to a plugin-contributed tab's public label while its translation namespace is unavailable", async () => {
    const payload = jobPayload({
      ui_tabs: [
        {
          id: "test-insights-tab",
          component: "test_insights/JobTests",
          order: 1,
          key: "tests",
          label: "Tests",
          label_key: "unavailable_test_insights:tab_tests"
        }
      ]
    })
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1"]}>
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    expect(await screen.findByRole("button", { name: "Tests" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "tab_tests" })).not.toBeInTheDocument()
  })

  it("does not let previous workflow placeholder paths approve the newly displayed Job", async () => {
    const job1 = jobPayload({
      job: { ...baseJob(), id: 1, state: "implemented", summary_state: "implemented", issue_title: "First Job" },
      actions: { ...jobPayload().actions, can_approve: true }
    })
    const job2 = jobPayload({
      job: { ...baseJob(), id: 2, state: "implemented", summary_state: "implemented", issue_title: "Second Job" },
      actions: { ...jobPayload().actions, can_approve: true },
      paths: jobPathsFor(2)
    })
    const workflowPlaceholder = {
      job_id: 1,
      current_intent: null,
      work_units: [],
      workflows: [],
      workflows_pagination: job1.workflows_pagination,
      feature_flags: job1.feature_flags,
      actions: job1.actions,
      paths: job1.paths
    }
    let resolveJob2Workflows: (response: Response) => void = () => {}
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = requestUrl(input)
      if (path === "/api/v1/app/jobs/1") return Promise.resolve(jsonResponse(job1))
      if (path === "/api/v1/app/jobs/1/workflows") return Promise.resolve(jsonResponse(workflowPlaceholder))
      if (path === "/api/v1/app/jobs/2") return Promise.resolve(jsonResponse(job2))
      if (path === "/api/v1/app/jobs/2/workflows") {
        return new Promise<Response>((resolve) => {
          resolveJob2Workflows = resolve
        })
      }
      if (path === "/api/v1/app/jobs/2/approve") return Promise.resolve(jsonResponse({ message: "Job approved." }))
      if (path === "/api/v1/app/jobs/1/approve") return Promise.reject(new Error("stale approve path was used"))
      return Promise.reject(new Error(`unexpected fetch ${path}`))
    })

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1?tab=workflows"]}>
            <NavigateToJob2 />
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    expect(await screen.findByText("First Job")).toBeInTheDocument()
    await waitFor(() => expect(fetchSpy.mock.calls.some(([input]) => requestUrl(input) === "/api/v1/app/jobs/1/workflows")).toBe(true))

    fireEvent.click(screen.getByRole("button", { name: "Go to Job 2" }))

    expect(await screen.findByText("Second Job")).toBeInTheDocument()
    await waitFor(() => expect(fetchSpy.mock.calls.some(([input]) => requestUrl(input) === "/api/v1/app/jobs/2/workflows")).toBe(true))

    fireEvent.click(screen.getByRole("button", { name: "Approve" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/2/approve", expect.objectContaining({ method: "POST" }))
    })
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/jobs/1/approve", expect.anything())

    resolveJob2Workflows(jsonResponse({ ...workflowPlaceholder, job_id: 2, paths: job2.paths }))
  })

  it("remounts cached Job detail state when navigating between Jobs", async () => {
    const job1 = jobPayload({
      job: { ...baseJob(), id: 1, state: "implemented", summary_state: "implemented", issue_title: "First Job" },
      actions: { ...jobPayload().actions, can_write: true }
    })
    const job2 = jobPayload({
      job: { ...baseJob(), id: 2, state: "implemented", summary_state: "implemented", issue_title: "Second Job" },
      actions: { ...jobPayload().actions, can_write: true },
      paths: jobPathsFor(2)
    })
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ workflow: { id: 12, trigger_kind: "chat_feedback" } }, 201))
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))
    queryClient.setQueryData(["jobs", "1", "detail", ""], job1)
    queryClient.setQueryData(["jobs", "2", "detail", ""], job2)

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1"]}>
            <NavigateToJob2Summary />
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    expect(await screen.findByText("First Job")).toBeInTheDocument()
    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))
    fireEvent.change(screen.getByPlaceholderText("What should be changed?"), { target: { value: "Only applies to the first Job." } })

    fireEvent.click(screen.getByRole("button", { name: "Go to Job 2" }))

    expect(await screen.findByText("Second Job")).toBeInTheDocument()
    expect(screen.queryByDisplayValue("Only applies to the first Job.")).not.toBeInTheDocument()
    expect(screen.queryByPlaceholderText("What should be changed?")).not.toBeInTheDocument()

    openOverflowMenu()
    fireEvent.click(screen.getByRole("menuitem", { name: "Give feedback" }))
    fireEvent.change(screen.getByPlaceholderText("What should be changed?"), { target: { value: "Only applies to the second Job." } })
    fireEvent.click(screen.getByRole("button", { name: "Submit" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/2/chat_feedback",
        expect.objectContaining({
          method: "POST",
          body: JSON.stringify({ body: "Only applies to the second Job." })
        })
      )
    })
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/jobs/1/chat_feedback", expect.anything())
  })

  it("falls back to Summary for an unclaimed plugin tab URL", async () => {
    const payload = jobPayload({
      ui_tabs: [{ id: "coverage-plugin-tab", component: "coverage_plugin/coverage_tab", order: 1, key: "coverage", label: "Coverage" }]
    })
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1?tab=not-a-real-tab"]}>
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    expect(await screen.findByRole("button", { name: "Summary" })).toHaveClass("border-brand")
    expect(screen.getByRole("button", { name: "Coverage" })).not.toHaveClass("border-brand")
  })

  it("keeps a direct plugin tab URL selected once ui_tabs load", async () => {
    const payload = jobPayload({
      ui_tabs: [{ id: "coverage-plugin-tab", component: "coverage_plugin/coverage_tab", order: 1, key: "coverage", label: "Coverage" }]
    })
    let resolveDetail: (response: Response) => void = () => {}
    vi.spyOn(window, "fetch").mockImplementation(
      () =>
        new Promise<Response>((resolve) => {
          resolveDetail = resolve
        })
    )

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1?tab=coverage"]}>
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    expect(screen.getByText("Loading Job...")).toBeInTheDocument()
    resolveDetail(jsonResponse(payload))

    const coverageTab = await screen.findByRole("button", { name: "Coverage" })
    expect(coverageTab).toHaveClass("border-brand")
    expect(screen.getByRole("button", { name: "Summary" })).not.toHaveClass("border-brand")
  })

  it("selects and deep-links a plugin-contributed tab when clicked", async () => {
    const payload = jobPayload({
      ui_tabs: [{ id: "coverage-plugin-tab", component: "coverage_plugin/coverage_tab", order: 1, key: "coverage", label: "Coverage" }]
    })
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1"]}>
            <LocationProbe />
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    const coverageTab = await screen.findByRole("button", { name: "Coverage" })
    fireEvent.click(coverageTab)

    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/jobs/1?tab=coverage"))
    expect(await screen.findByRole("button", { name: "Coverage" })).toHaveClass("border-brand")
  })

  it("leaves the source subroute when another job detail tab is selected", async () => {
    const payload = jobPayload()
    const workflowsPayload = {
      current_intent: null,
      work_units: [],
      workflows: payload.workflows,
      workflows_pagination: payload.workflows_pagination,
      feature_flags: payload.feature_flags,
      actions: payload.actions,
      paths: payload.paths
    }
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const path = requestUrl(input)
      if (path === "/api/v1/app/jobs/1") return Promise.resolve(jsonResponse(payload))
      if (path === "/api/v1/app/jobs/1/workflows") return Promise.resolve(jsonResponse(workflowsPayload))
      return Promise.reject(new Error(`unexpected fetch ${path}`))
    })

    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/jobs/1/source"]}>
            <LocationProbe />
            <Routes>
              <Route element={<JobDetailRoute />} path="/jobs/:id/source" />
              <Route element={<JobDetailRoute />} path="/jobs/:id" />
            </Routes>
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    expect(await screen.findByRole("button", { name: "Source" })).toHaveClass("border-brand")

    fireEvent.click(screen.getByRole("button", { name: /Workflows/ }))

    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/jobs/1?tab=workflows"))
    expect(await screen.findByRole("button", { name: /Workflows/ })).toHaveClass("border-brand")
    expect(screen.getByRole("button", { name: "Source" })).not.toHaveClass("border-brand")
  })
})

describe("TestPlanPanel", () => {
  it("renders numbered steps and notes", () => {
    render(
      <TestPlanPanel
        testPlan={{
          workflow_id: 5,
          steps: ["Run bin/rspec spec/services/app/job_detail_payload_spec.rb", "Run bin/test-react"],
          notes: "Check the Summary tab."
        }}
      />
    )

    const panel = screen.getByRole("heading", { name: "Test plan" }).closest("section")
    expect(panel).not.toBeNull()
    const listItems = within(panel as HTMLElement).getAllByRole("listitem")
    expect(listItems.map((item) => item.textContent)).toEqual(["Run bin/rspec spec/services/app/job_detail_payload_spec.rb", "Run bin/test-react"])
    expect(screen.getByText("Check the Summary tab.")).toBeInTheDocument()
  })

  it("renders notes as markdown", () => {
    render(
      <TestPlanPanel
        testPlan={{
          workflow_id: 5,
          steps: [],
          notes: "Run `bin/rspec` and verify **all** pass."
        }}
      />
    )

    expect(screen.getByText("bin/rspec").tagName).toBe("CODE")
    expect(screen.getByText("all").tagName).toBe("STRONG")
  })

  it("renders nothing when no test plan is available", () => {
    render(<TestPlanPanel testPlan={null} />)

    expect(screen.queryByRole("heading", { name: "Test plan" })).not.toBeInTheDocument()
  })
})

describe("StepAdversarialReviewPanel", () => {
  it("renders skipped security reviews with their critique", () => {
    render(<StepSecurityReviewPanel iterations={[{ iteration: 1, verdict: "skipped", critique: "Reviewer unavailable." }]} onClose={() => {}} />)

    expect(screen.getByText("Security review")).toBeInTheDocument()
    expect(screen.getByText("Skipped")).toBeInTheDocument()
    expect(screen.getByText("Reviewer unavailable.")).toBeInTheDocument()
  })
  it("renders critique as markdown", () => {
    render(
      <StepAdversarialReviewPanel iterations={[{ iteration: 1, verdict: "approved", critique: "**Great** work with `clean` code." }]} onClose={() => {}} />
    )

    expect(screen.getByText("Great").tagName).toBe("STRONG")
    expect(screen.getByText("clean").tagName).toBe("CODE")
  })

  it("shows approved verdict badge on the final iteration", () => {
    render(<StepAdversarialReviewPanel iterations={[{ iteration: 1, verdict: "approved", critique: "Looks good." }]} onClose={() => {}} />)

    expect(screen.getByText("Approved")).toBeInTheDocument()
  })

  it("shows needs-work verdict badge on the final iteration", () => {
    render(<StepAdversarialReviewPanel iterations={[{ iteration: 1, verdict: "needs_work", critique: "Fix the tests." }]} onClose={() => {}} />)

    expect(screen.getByText("Needs work")).toBeInTheDocument()
  })

  it("renders multiple rounds with round labels", () => {
    render(
      <StepAdversarialReviewPanel
        iterations={[
          { iteration: 1, verdict: "needs_work", critique: "Not yet." },
          { iteration: 2, verdict: "approved", critique: "Now it is." }
        ]}
        onClose={() => {}}
      />
    )

    expect(screen.getByText("Round 1")).toBeInTheDocument()
    expect(screen.getByText("Round 2")).toBeInTheDocument()
  })

  it("renders a panel as one consensus round with expandable member verdicts", () => {
    render(
      <StepAdversarialReviewPanel
        iterations={[
          {
            iteration: 1,
            verdict: "approved",
            critique: "",
            aggregate: true,
            consensus: "majority",
            vote_breakdown: { approved: 1, needs_work: 1, skipped: 0, counted: 2, total: 2, required_approvals: 1, min_members: 2 },
            members: [
              { provider: "claude", model: "sonnet", verdict: "approved", critique: "Clean." },
              { provider: "codex", model: "gpt-5", verdict: "needs_work", critique: "Minor concern." }
            ],
            dropped_members: [{ provider: "gemini", model: null }],
            non_blocking_findings: [{ provider: "codex", model: "gpt-5", critique: "Minor concern." }]
          }
        ]}
        onClose={() => {}}
      />
    )

    expect(screen.getAllByText("Approved")).toHaveLength(2)
    expect(screen.getByText(/2 panel members/)).toBeInTheDocument()
    expect(screen.getByText(/Consensus: majority/)).toBeInTheDocument()
    expect(screen.getByText(/1 approved, 1 needs work, 0 skipped/)).toBeInTheDocument()
    expect(screen.getByText(/1 approval required/)).toBeInTheDocument()
    expect(screen.getByText("claude / sonnet")).toBeInTheDocument()
    expect(screen.getByText(/gemini was unavailable/)).toBeInTheDocument()
    expect(screen.getByText("Non-blocking notes")).toBeInTheDocument()
  })
})

describe("StepVisualReviewPanel", () => {
  it("renders critique as markdown", () => {
    render(
      <StepVisualReviewPanel
        iterations={[{ iteration: 1, verdict: "approved", critique: "**Clean** layout with `stable` spacing.", artifacts: [] }]}
        onClose={() => {}}
      />
    )

    expect(screen.getByText("Clean").tagName).toBe("STRONG")
    expect(screen.getByText("stable").tagName).toBe("CODE")
  })

  it("shows verdict badges for visual review rounds", () => {
    render(
      <StepVisualReviewPanel
        iterations={[
          { iteration: 1, verdict: "needs_work", critique: "Numbers need units.", artifacts: [] },
          { iteration: 2, verdict: "approved", critique: "Units are visible.", artifacts: [] }
        ]}
        onClose={() => {}}
      />
    )

    expect(screen.getByText("Round 1")).toBeInTheDocument()
    expect(screen.getByText("Needs work")).toBeInTheDocument()
    expect(screen.getByText("Round 2")).toBeInTheDocument()
    expect(screen.getByText("Approved")).toBeInTheDocument()
  })

  it("renders linked screenshots captured by that visual review run", () => {
    render(
      <StepVisualReviewPanel
        iterations={[
          {
            iteration: 1,
            verdict: "needs_work",
            critique: "The dashboard hero is blank.",
            artifacts: [
              {
                type: "visual_review_screenshot_run_99_1",
                title: "Blank dashboard",
                image_url: "/api/v1/app/workflows/5/visual_artifact?type=visual_review_screenshot_run_99_1",
                content_type: "image/jpeg",
                byte_size: 1234,
                created_at: "2026-08-22T12:00:00Z"
              }
            ]
          }
        ]}
        onClose={() => {}}
      />
    )

    const image = screen.getByRole("img", { name: "Blank dashboard" })
    expect(image).toHaveAttribute("src", "/api/v1/app/workflows/5/visual_artifact?type=visual_review_screenshot_run_99_1")
    expect(screen.getByRole("link", { name: "Blank dashboard" })).toHaveAttribute(
      "href",
      "/api/v1/app/workflows/5/visual_artifact?type=visual_review_screenshot_run_99_1"
    )
  })
})

describe("FeedbackHistoryPanel", () => {
  it("is absent when there are no feedback workflows", () => {
    renderFeedbackHistory([workflow({ id: 1, trigger_kind: "initial", created_at: "2026-06-01T10:00:00Z" })])

    expect(screen.queryByRole("heading", { name: "Feedback history" })).not.toBeInTheDocument()
  })

  it("renders chat feedback text for chat feedback workflows", () => {
    renderFeedbackHistory([
      workflow({
        id: 2,
        slug: "WF-2",
        path: "/workflows/2",
        trigger_kind: "chat_feedback",
        state: "succeeded",
        created_at: "2026-06-02T10:00:00Z",
        artifacts: { chat_feedback: "Please tighten the dashboard copy.\nKeep the button text short." }
      })
    ])

    expect(screen.getByRole("heading", { name: "Feedback history" })).toBeInTheDocument()
    expect(screen.getByText("Chat feedback")).toBeInTheDocument()
    expect(screen.getByText("succeeded").closest("[data-work-tone]")).toBeNull()
    expect(screen.getByText(/Please tighten the dashboard copy/)).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "WF-2" })).toHaveAttribute("href", "/app-shell/workflows/2")
  })

  it("renders markdown syntax in chat feedback text", () => {
    renderFeedbackHistory([
      workflow({
        id: 7,
        trigger_kind: "chat_feedback",
        created_at: "2026-06-02T10:00:00Z",
        artifacts: { chat_feedback: "Please **tighten** the copy.\n- Keep it short\n- Be direct" }
      })
    ])

    expect(screen.getByText("tighten").tagName).toBe("STRONG")
    expect(screen.getByText("Keep it short")).toBeInTheDocument()
    expect(screen.getByText("Be direct")).toBeInTheDocument()
  })

  it("shows the PR review note for PR comment workflows", () => {
    renderFeedbackHistory([
      workflow({
        id: 3,
        trigger_kind: "pr_comment",
        state: "running",
        created_at: "2026-06-03T10:00:00Z"
      })
    ])

    expect(screen.getByText("PR review")).toBeInTheDocument()
    expect(screen.getByText("PR review feedback")).toBeInTheDocument()
  })

  it("shows the PR review note for external PR feedback workflows", () => {
    renderFeedbackHistory([
      workflow({
        id: 8,
        trigger_kind: "external_pr_feedback",
        state: "running",
        created_at: "2026-06-03T10:00:00Z"
      })
    ])

    expect(screen.getByText("External PR feedback")).toBeInTheDocument()
    expect(screen.getByText("PR review feedback")).toBeInTheDocument()
  })

  it("shows multiple entries in newest-first order", () => {
    renderFeedbackHistory([
      workflow({
        id: 4,
        trigger_kind: "chat_feedback",
        created_at: "2026-06-01T10:00:00Z",
        artifacts: { chat_feedback: "Old feedback" }
      }),
      workflow({
        id: 5,
        trigger_kind: "pr_comment",
        created_at: "2026-06-03T10:00:00Z"
      }),
      workflow({
        id: 6,
        trigger_kind: "chat_feedback",
        created_at: "2026-06-02T10:00:00Z",
        artifacts: { chat_feedback: "Middle feedback" }
      })
    ])

    const panel = screen.getByRole("heading", { name: "Feedback history" }).closest("section")
    expect(panel).not.toBeNull()
    const text = (panel as HTMLElement).textContent || ""
    expect(text.indexOf("PR review feedback")).toBeLessThan(text.indexOf("Middle feedback"))
    expect(text.indexOf("Middle feedback")).toBeLessThan(text.indexOf("Old feedback"))
  })
})

describe("ArtifactsTab", () => {
  function ArtifactsTab({ artifacts }: { artifacts: TypedArtifact[] }) {
    if (artifacts.length === 0) return <p>No artifacts.</p>
    return <TypedArtifactPanel artifacts={artifacts} />
  }

  function renderArtifactsTab(artifacts: TypedArtifact[]) {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))
    return render(
      <QueryClientProvider client={queryClient}>
        <MemoryRouter>
          <ArtifactsTab artifacts={artifacts} />
        </MemoryRouter>
      </QueryClientProvider>
    )
  }

  it("shows a placeholder when there are no artifacts", () => {
    renderArtifactsTab([])
    expect(screen.getByText("No artifacts.")).toBeInTheDocument()
  })

  it("shows the artifact title on the artifact card", () => {
    renderArtifactsTab([{ type: "rails_schema_erd", title: "Schema ERD", payload: {}, created_at: "2026-08-06T10:00:00Z", renderer_type: "erd_diagram" }])
    expect(screen.getByText("Schema ERD")).toBeInTheDocument()
  })

  it("renders erd_diagram: table names and column lists", () => {
    renderArtifactsTab([
      {
        type: "rails_schema_erd",
        title: "Schema ERD",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: "erd_diagram",
        payload: {
          tables: [
            {
              name: "users",
              columns: [
                { name: "id", type: "bigint" },
                { name: "email", type: "string" }
              ]
            },
            {
              name: "posts",
              columns: [
                { name: "id", type: "bigint" },
                { name: "user_id", type: "bigint" }
              ],
              foreign_keys: [{ from_column: "user_id", to_table: "users", to_column: "id" }]
            }
          ]
        }
      }
    ])

    expect(screen.getByText("users")).toBeInTheDocument()
    expect(screen.getByText("posts")).toBeInTheDocument()
    expect(screen.getByText("email")).toBeInTheDocument()
    expect(screen.getByText(/users\.id/)).toBeInTheDocument()
    expect(screen.getAllByTitle("foreign key")).toHaveLength(1)
  })

  it("renders migration_diff: before and after column lists", () => {
    renderArtifactsTab([
      {
        type: "rails_migration_diff",
        title: "Migration Diff",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: "migration_diff",
        payload: {
          migration_name: "AddAdminToUsers",
          before: { table_name: "users", columns: [{ name: "id", type: "bigint" }] },
          after: {
            table_name: "users",
            columns: [
              { name: "id", type: "bigint" },
              { name: "admin", type: "boolean" }
            ]
          },
          changes: [{ type: "added", column: { name: "admin", type: "boolean" } }]
        }
      }
    ])

    expect(screen.getAllByText(/users/)).toHaveLength(2)
    expect(screen.getByText(/Before/)).toBeInTheDocument()
    expect(screen.getByText(/After/)).toBeInTheDocument()
    expect(screen.getAllByText("admin")).toHaveLength(2)
  })

  it("renders data_table: headers and rows", () => {
    renderArtifactsTab([
      {
        type: "coverage_summary",
        title: "Coverage Summary",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: "data_table",
        payload: {
          headers: ["File", "Lines", "Covered"],
          rows: [
            ["app/models/user.rb", "120", "95"],
            ["app/models/job.rb", "80", "72"]
          ]
        }
      }
    ])

    expect(screen.getByRole("columnheader", { name: "File" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Lines" })).toBeInTheDocument()
    expect(screen.getByRole("cell", { name: "app/models/user.rb" })).toBeInTheDocument()
    expect(screen.getByRole("cell", { name: "95" })).toBeInTheDocument()
  })

  it("renders before_after_diff: before and after text blocks", () => {
    renderArtifactsTab([
      {
        type: "config_diff",
        title: "Config Change",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: "before_after_diff",
        payload: {
          before: "adapter: sqlite3\ndatabase: dev.db",
          after: "adapter: postgresql\ndatabase: production_db"
        }
      }
    ])

    expect(screen.getByText("Before")).toBeInTheDocument()
    expect(screen.getByText("After")).toBeInTheDocument()
    expect(screen.getByText(/adapter: sqlite3/)).toBeInTheDocument()
    expect(screen.getByText(/adapter: postgresql/)).toBeInTheDocument()
  })

  it("renders image_diff: a linked screenshot image", () => {
    renderArtifactsTab([
      {
        type: "visual_review_screenshot",
        title: "Homepage after fix",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: "image_diff",
        payload: {
          image_url: "/api/v1/app/workflows/1/visual_artifact?type=visual_review_screenshot",
          content_type: "image/png",
          byte_size: 48213
        }
      }
    ])

    const image = screen.getByRole("img", { name: "Homepage after fix" })
    expect(image).toHaveAttribute("src", "/api/v1/app/workflows/1/visual_artifact?type=visual_review_screenshot")
    expect(image.closest("a")).toHaveAttribute("href", "/api/v1/app/workflows/1/visual_artifact?type=visual_review_screenshot")
  })

  it("renders image_diff provenance when visual artifacts include browser metadata", () => {
    renderArtifactsTab([
      {
        type: "visual_review_screenshot",
        title: "Credential store desktop",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: "image_diff",
        payload: {
          image_url: "/api/v1/app/workflows/1/visual_artifact?type=visual_review_screenshot",
          source: "current_browser",
          captured_at: "2026-10-08T15:04:05.123Z",
          page: {
            url: "http://127.0.0.1:3000/credential_store",
            path: "/credential_store",
            title: "Credential store"
          },
          viewport: {
            width: 1440,
            height: 900,
            device_scale_factor: 1
          }
        }
      }
    ])

    expect(screen.getByText("Path")).toBeInTheDocument()
    expect(screen.getByText("/credential_store")).toBeInTheDocument()
    expect(screen.getByText("Page title")).toBeInTheDocument()
    expect(screen.getByText("Credential store")).toBeInTheDocument()
    expect(screen.getByText("Viewport")).toBeInTheDocument()
    expect(screen.getByText("1440x900")).toBeInTheDocument()
    expect(screen.getByText("Source")).toBeInTheDocument()
    expect(screen.getByText("current_browser")).toBeInTheDocument()
  })

  it("makes auth-wall provenance visible even when the artifact title names the target surface", () => {
    renderArtifactsTab([
      {
        type: "visual_review_screenshot",
        title: "Credential store desktop",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: "image_diff",
        payload: {
          image_url: "/api/v1/app/workflows/1/visual_artifact?type=visual_review_screenshot",
          source: "current_browser",
          page: {
            url: "http://127.0.0.1:3000/session/new",
            path: "/session/new",
            title: "Sign in"
          },
          viewport: {
            width: 1440,
            height: 900,
            device_scale_factor: 1
          }
        }
      }
    ])

    expect(screen.getByRole("img", { name: "Credential store desktop" })).toBeInTheDocument()
    expect(screen.getByText("Path")).toBeInTheDocument()
    expect(screen.getByText("/session/new")).toBeInTheDocument()
    expect(screen.getByText("Page title")).toBeInTheDocument()
    expect(screen.getByText("Sign in")).toBeInTheDocument()
  })

  function renderVisualComparison() {
    renderArtifactsTab([
      {
        type: "visual_diff_comparison",
        title: "Before/after visual comparison",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: "before_after_visual_diff",
        payload: {
          pairs: [
            {
              title: "Dashboard",
              before: {
                title: "Dashboard",
                image_url: "/api/v1/app/workflows/2/visual_artifact?type=before"
              },
              after: {
                title: "Dashboard",
                image_url: "/api/v1/app/workflows/1/visual_artifact?type=after"
              }
            }
          ]
        }
      }
    ])
  }

  it("overlays the after image on the left and before image on the right", () => {
    renderVisualComparison()

    expect(screen.getByRole("img", { name: "After: Dashboard" })).toHaveAttribute("src", "/api/v1/app/workflows/1/visual_artifact?type=after")
    expect(screen.getByRole("img", { name: "Before: Dashboard" })).toHaveAttribute("src", "/api/v1/app/workflows/2/visual_artifact?type=before")
    expect(screen.getByTestId("visual-before-layer")).toHaveStyle({ clipPath: "inset(0 0 0 50%)" })
    expect(screen.getByTestId("visual-comparison")).toHaveClass("w-full", "touch-none")
  })

  it("moves the comparison divider with touch and keyboard input without opening after a drag", () => {
    renderVisualComparison()
    const comparison = screen.getByTestId("visual-comparison")
    vi.spyOn(comparison, "getBoundingClientRect").mockReturnValue({
      left: 0,
      width: 400,
      right: 400,
      top: 0,
      bottom: 200,
      height: 200,
      x: 0,
      y: 0,
      toJSON: () => ({})
    })

    fireEvent.pointerDown(comparison, { button: 0, clientX: 200, pointerId: 1, pointerType: "touch" })
    fireEvent.pointerMove(comparison, { clientX: 100, pointerId: 1, pointerType: "touch" })
    fireEvent.pointerUp(comparison, { clientX: 100, pointerId: 1, pointerType: "touch" })

    expect(screen.getByRole("slider", { name: "Before and after divider for Dashboard" })).toHaveAttribute("aria-valuenow", "25")
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()

    fireEvent.keyDown(screen.getByRole("slider"), { key: "ArrowRight" })
    expect(screen.getByRole("slider")).toHaveAttribute("aria-valuenow", "27")
    fireEvent.keyDown(screen.getByRole("slider"), { key: "End" })
    expect(screen.getByRole("slider")).toHaveAttribute("aria-valuenow", "100")
    expect(screen.getByTestId("visual-before-layer")).toHaveStyle({ clipPath: "inset(0 0 0 100%)" })
    expect(screen.getByTestId("visual-comparison-handle")).toHaveClass("left-[clamp(1.625rem,var(--comparison-position),calc(100%_-_1.625rem))]")
    expect(screen.getByTestId("visual-comparison-handle")).toHaveStyle({ "--comparison-position": "100%" })

    fireEvent.keyDown(screen.getByRole("slider"), { key: "Home" })
    expect(screen.getByRole("slider")).toHaveAttribute("aria-valuenow", "0")
    expect(screen.getByTestId("visual-before-layer")).toHaveStyle({ clipPath: "inset(0 0 0 0%)" })
    expect(screen.getByTestId("visual-comparison-handle")).toHaveStyle({ "--comparison-position": "0%" })
  })

  it("opens a preview on tap and cycles labeled images with controls, keyboard, and swipe", () => {
    renderVisualComparison()
    const comparison = screen.getByTestId("visual-comparison")

    fireEvent.pointerDown(comparison, { button: 0, clientX: 100, pointerId: 1 })
    fireEvent.pointerUp(comparison, { clientX: 102, pointerId: 1 })

    const dialog = screen.getByRole("dialog", { name: "Before and after preview: Dashboard" })
    expect(within(dialog).getByRole("img", { name: "After: Dashboard" })).toBeInTheDocument()
    fireEvent.click(within(dialog).getByRole("button", { name: "Next" }))
    expect(within(dialog).getByRole("img", { name: "Before: Dashboard" })).toBeInTheDocument()
    fireEvent.keyDown(document, { key: "ArrowRight" })
    expect(within(dialog).getByRole("img", { name: "After: Dashboard" })).toBeInTheDocument()

    const swipeArea = within(dialog).getByTestId("visual-preview-swipe-area")
    fireEvent.pointerDown(swipeArea, { clientX: 200, pointerId: 2, pointerType: "touch" })
    fireEvent.pointerUp(swipeArea, { clientX: 100, pointerId: 2, pointerType: "touch" })
    expect(within(dialog).getByRole("img", { name: "Before: Dashboard" })).toBeInTheDocument()
  })

  it("keeps the comparison in one responsive frame at a 402x812 viewport", () => {
    Object.defineProperty(window, "innerWidth", { configurable: true, value: 402 })
    Object.defineProperty(window, "innerHeight", { configurable: true, value: 812 })
    renderVisualComparison()

    const comparison = screen.getByTestId("visual-comparison")
    expect(comparison).toHaveClass("w-full", "overflow-hidden", "touch-none")
    expect(comparison.closest(".grid")).toBeNull()
  })

  it("falls back to raw JSON for image_diff artifacts with no image_url", () => {
    renderArtifactsTab([
      {
        type: "visual_review_screenshot",
        title: "Homepage after fix",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: "image_diff",
        payload: {}
      }
    ])

    expect(screen.queryByRole("img")).not.toBeInTheDocument()
    expect(screen.getByText("{}")).toBeInTheDocument()
  })

  it("falls back to raw JSON for unknown renderer_type", () => {
    renderArtifactsTab([
      {
        type: "unknown_type",
        title: "Unknown Artifact",
        created_at: "2026-08-06T10:00:00Z",
        renderer_type: null,
        payload: { custom_key: "custom_value" }
      }
    ])

    expect(screen.getByText(/custom_key/)).toBeInTheDocument()
    expect(screen.getByText(/custom_value/)).toBeInTheDocument()
  })
})

describe("Job detail tabs", () => {
  it("shows the Agent Conversation tab in the TabNav", () => {
    renderJobDetail(jobPayload())
    expect(screen.getByRole("button", { name: "Agent Conversation" })).toBeInTheDocument()
  })

  it("keeps mobile tabs compact while snapping the strip to whole tab boundaries", () => {
    // Tabs retain their content width instead of consuming half the viewport;
    // snap points keep a neighboring tab usable rather than partially clipped.
    renderJobDetail(jobPayload())
    const summaryTab = screen.getByRole("button", { name: "Summary" })
    expect(summaryTab.parentElement).toHaveClass("overflow-x-auto", "scroll-fade-x", "snap-x", "snap-mandatory", "scroll-px-2")
    expect(summaryTab).toHaveClass("snap-start", "scroll-ml-2", "px-4", "first:ml-2")
    expect(summaryTab).not.toHaveClass("w-1/2")
    expect(screen.getByRole("button", { name: "Source" })).toHaveClass("last:mr-2")
  })

  it("clips the mobile review page shell without disabling per-file diff scrolling", async () => {
    const restoreMobileViewport = mockMediaQuery(true)
    const originalInnerWidth = Object.getOwnPropertyDescriptor(window, "innerWidth")
    Object.defineProperty(window, "innerWidth", { configurable: true, value: 402 })
    try {
      mockReviewWorkspaceRequests([
        {
          additions: 1,
          deletions: 0,
          is_image: false,
          patch: "@@ -1,0 +1,1 @@\n+" + "x".repeat(240),
          path: "app/models/wide_review_line.rb",
          status: "modified"
        }
      ])

      renderJobDetail(jobPayload(), { activeTab: "review", wrapInPageRoot: true })

      const page = await screen.findByRole("main", { name: "Job" })
      const diffViewer = await screen.findByTestId("agent-diff-viewer")
      expect(page).toHaveClass("min-w-0", "max-w-[96rem]", "overflow-x-clip")
      expect(page).not.toHaveClass("max-w-full")
      expect(screen.getByTestId("job-header-title")).toHaveClass("break-words")
      expect(screen.getByTestId("job-header-toolbar")).toHaveClass("min-w-0", "flex-wrap")
      expect(screen.getByRole("button", { name: "Summary" }).parentElement).toHaveClass("overflow-x-auto")
      expect(diffViewer).toHaveClass("min-w-0", "max-w-full", "[contain:inline-size]")
      expect(screen.getByTestId("diff-file-scroll")).toHaveClass("overflow-x-scroll", "overscroll-x-contain")
    } finally {
      if (originalInnerWidth) Object.defineProperty(window, "innerWidth", originalInnerWidth)
      restoreMobileViewport()
    }
  })

  it("omits the Artifacts tab from the TabNav even when typed artifacts exist", () => {
    renderJobDetail(
      jobPayload({
        typed_artifacts: [{ type: "rails_schema_erd", title: "Schema ERD", payload: {}, created_at: "2026-08-06T10:00:00Z", renderer_type: "erd_diagram" }]
      })
    )
    expect(screen.queryByRole("button", { name: /Artifacts/ })).not.toBeInTheDocument()
  })

  it("does not render typed artifacts on Summary", () => {
    renderJobDetail(
      jobPayload({
        typed_artifacts: [
          { type: "rails_schema_erd", title: "Schema ERD", payload: { tables: [] }, created_at: "2026-08-06T10:00:00Z", renderer_type: "erd_diagram" }
        ]
      })
    )
    expect(screen.getByRole("heading", { name: "Details" })).toBeInTheDocument()
    expect(screen.queryByText("Schema ERD")).not.toBeInTheDocument()
  })
})

describe("ReportTab", () => {
  it("labels the primary tab Report and hides the Review tab for an investigation Job", () => {
    renderJobDetail(jobPayload({ job: { ...baseJob(), investigation: true } }))

    expect(screen.getByRole("button", { name: "Report" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Summary" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Review" })).not.toBeInTheDocument()
  })

  it("keeps the Summary and Review tabs for a non-investigation Job", () => {
    renderJobDetail(jobPayload({ job: { ...baseJob(), investigation: false } }))

    expect(screen.getByRole("button", { name: "Summary" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Review" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Report" })).not.toBeInTheDocument()
  })

  it("renders the submitted investigation report -- narrative, findings, and a referenced artifact -- instead of the PR-shaped Summary tab", () => {
    renderJobDetail(
      jobPayload({
        job: { ...baseJob(), investigation: true },
        typed_artifacts: [
          {
            type: "dashboard_screenshot",
            title: "Dashboard screenshot",
            payload: { image_url: "https://example.com/shot.png" },
            created_at: "2026-08-06T10:00:00Z",
            renderer_type: "image_diff"
          }
        ],
        report: {
          workflow_id: 9,
          title: "Dashboard slowness",
          narrative: "It's slow because of an **N+1 query**.",
          findings: ["N+1 query in DashboardController#index"],
          escalate: true,
          escalation_reason: "remediation_failed",
          references: [
            {
              type: "dashboard_screenshot",
              caption: "The offending screen",
              artifact: {
                type: "dashboard_screenshot",
                title: "Dashboard screenshot",
                payload: { image_url: "https://example.com/shot.png" },
                created_at: "2026-08-06T10:00:00Z",
                renderer_type: "image_diff"
              }
            }
          ]
        }
      })
    )

    expect(screen.getByRole("heading", { name: "Dashboard slowness" })).toBeInTheDocument()
    expect(screen.getByText("Escalated investigation")).toBeInTheDocument()
    expect(screen.getByText("Remediation failed")).toBeInTheDocument()
    expect(screen.getByText("N+1 query").tagName).toBe("STRONG")
    expect(screen.getByText("N+1 query in DashboardController#index")).toBeInTheDocument()
    expect(screen.getByText("The offending screen")).toBeInTheDocument()
    expect(screen.getByRole("img", { name: "Dashboard screenshot" })).toHaveAttribute("src", "https://example.com/shot.png")
  })

  it("shows a not-submitted placeholder on the Report view before submit_report runs", () => {
    renderJobDetail(jobPayload({ job: { ...baseJob(), investigation: true }, report: null }))

    expect(screen.getByText("No report submitted yet.")).toBeInTheDocument()
  })
})

describe("PrioritySelector", () => {
  it("renders a select with the current priority selected", () => {
    renderJobDetail(jobPayload({ job: { ...baseJob(), priority: "high" } }))

    const select = screen.getByRole("combobox", { name: "Priority" })
    expect(select).toHaveValue("high")
  })

  it("changes priority without a dialog for non-urgent values", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(jobPayload({ job: { ...baseJob(), priority: "low" } })))
    renderJobDetail(jobPayload({ job: { ...baseJob(), priority: "medium" } }))

    fireEvent.change(screen.getByRole("combobox", { name: "Priority" }), { target: { value: "low" } })

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/1/priority",
        expect.objectContaining({ method: "PATCH", body: JSON.stringify({ priority: "low" }) })
      )
    })
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
  })

  it("shows the urgent confirmation dialog when urgent is selected", () => {
    renderJobDetail(jobPayload({ job: { ...baseJob(), priority: "high" } }))

    fireEvent.change(screen.getByRole("combobox", { name: "Priority" }), { target: { value: "urgent" } })

    expect(screen.getByRole("dialog")).toBeInTheDocument()
    expect(screen.getByText(/pause all other jobs in this repository/)).toBeInTheDocument()
  })

  it("does not call the endpoint when the urgent dialog is cancelled", async () => {
    const fetchSpy = vi.spyOn(window, "fetch")
    renderJobDetail(jobPayload({ job: { ...baseJob(), priority: "high" } }))

    fireEvent.change(screen.getByRole("combobox", { name: "Priority" }), { target: { value: "urgent" } })
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }))

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/jobs/1/priority", expect.anything())
  })

  it("calls the priority endpoint when the urgent dialog is confirmed", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(jobPayload({ job: { ...baseJob(), priority: "urgent" } })))
    renderJobDetail(jobPayload({ job: { ...baseJob(), priority: "high" } }))

    fireEvent.change(screen.getByRole("combobox", { name: "Priority" }), { target: { value: "urgent" } })
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/1/priority",
        expect.objectContaining({ method: "PATCH", body: JSON.stringify({ priority: "urgent" }) })
      )
    })
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
  })

  it("closes the urgent dialog when Escape is pressed", () => {
    renderJobDetail(jobPayload({ job: { ...baseJob(), priority: "medium" } }))

    fireEvent.change(screen.getByRole("combobox", { name: "Priority" }), { target: { value: "urgent" } })
    expect(screen.getByRole("dialog")).toBeInTheDocument()

    fireEvent.keyDown(document, { key: "Escape" })
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
  })
})

describe("SourceTab", () => {
  it("keeps expanded directories open after selecting a file", async () => {
    mockJobSourceRequests()
    renderJobSource()

    const appButton = await screen.findByRole("button", { name: "app" })
    fireEvent.click(appButton)
    fireEvent.click(screen.getByRole("button", { name: "models" }))
    fireEvent.click(screen.getByRole("button", { name: "user.rb" }))

    const keyword = await screen.findByText("class")
    expect(keyword.closest("code")).toHaveTextContent("class User")
    expect(screen.getByRole("button", { name: "app" })).toHaveAttribute("aria-expanded", "true")
    expect(screen.getByRole("button", { name: "models" })).toHaveAttribute("aria-expanded", "true")
    expect(screen.getByRole("button", { name: "user.rb" })).toBeInTheDocument()
  })

  // The branch-divergence banner sends the operator here with an explicit ref
  // pair so they can read the actual diff between the two candidates before
  // choosing which branch survives. Opening in browse mode, or against default
  // refs, would show them a different comparison than the one they clicked.
  it("opens the linked diff when the banner supplies a ref pair", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = requestUrl(input)
      if (url.includes("source_diff")) {
        return Promise.resolve(
          jsonResponse({
            job_id: 1,
            base_ref: "28a75d2",
            head_ref: "6c4ddd6",
            merge_base_sha: "28a75d2",
            default_ref: "main",
            branch_commits: [],
            truncated: false,
            diff_error: null,
            files: [{ path: "app/models/widget.rb", status: "modified", additions: 1, deletions: 0, patch: "@@ -1 +1 @@\n+widget\n" }]
          })
        )
      }
      return Promise.resolve(jsonResponse(jobSourcePayload({})))
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/app-shell/jobs/1/source?diff_base=28a75d2&diff_head=6c4ddd6"]}>
            <JobDetailView
              activeTab="source"
              initialDiff={{ base: "28a75d2", head: "6c4ddd6" }}
              onSelectTab={() => {}}
              payload={jobPayload()}
              prefix="/app-shell"
              queryKey={["jobs", "1", "detail", ""]}
            />
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    expect(await screen.findByText("app/models/widget.rb")).toBeInTheDocument()
    const diffUrl = fetchSpy.mock.calls.map((call) => requestUrl(call[0])).find((url) => url.includes("source_diff"))
    expect(diffUrl).toContain("base=28a75d2")
    expect(diffUrl).toContain("head=6c4ddd6")
  })

  it("highlights supported source file languages", async () => {
    mockJobSourceRequests()
    renderJobSource()

    fireEvent.click(await screen.findByRole("button", { name: "app" }))
    fireEvent.click(screen.getByRole("button", { name: "models" }))
    fireEvent.click(screen.getByRole("button", { name: "user.rb" }))

    const keyword = await screen.findByText("class")
    expect(keyword.style.color).toBe("var(--shiki-token-keyword)")
    expect(screen.getByText("User").style.color).toBe("var(--shiki-token-function)")
  })

  it("falls back to plain source text for unsupported languages", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = requestUrl(input)
      if (url.includes("/source_file?")) {
        return Promise.resolve(
          jsonResponse({ file: { path: "README.unknownext", name: "README.unknownext", size: 20, language: "plaintext", content: "class User\n" } })
        )
      }
      return Promise.resolve(
        jsonResponse({
          ...jobSourcePayload(),
          tree_items: [{ path: "README.unknownext", name: "README.unknownext", size: 20, language: "plaintext", type: "file" }]
        })
      )
    })
    renderJobSource()

    fireEvent.click(await screen.findByRole("button", { name: "README.unknownext" }))

    const code = await screen.findByText("class User")

    expect(code.tagName).toBe("CODE")
    expect(code.querySelector("span")).toBeNull()
  })

  it("keeps coverage hit indicators alongside highlighted tokens", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = requestUrl(input)
      if (url.includes("/coverage_hit_map")) {
        return Promise.resolve(jsonResponse({ hit_map_attached: true, file: "app/models/user.rb", lines: { "1": 2, "2": 0 } }))
      }
      const withFile = url.includes("path=app%2Fmodels%2Fuser.rb") || url.includes("path=app/models/user.rb")
      return Promise.resolve(jsonResponse(jobSourcePayload({ withFile })))
    })

    renderJobSource(jobPayload({ coverage: { workflow_id: 5, coverage: { hit_map_attached: true } } }))

    fireEvent.click(await screen.findByRole("button", { name: "app" }))
    fireEvent.click(screen.getByRole("button", { name: "models" }))
    fireEvent.click(screen.getByRole("button", { name: "user.rb" }))

    const table = await screen.findByTestId("coverage-annotated-source")
    const keyword = await within(table).findByText("class")
    expect(keyword.style.color).toBe("var(--shiki-token-keyword)")
    expect(within(table).getByTitle("2 hits")).toBeInTheDocument()
    expect(within(table).getByTitle("Not covered")).toBeInTheDocument()
  })

  it("uses a rotating chevron for directory toggles", async () => {
    mockJobSourceRequests()
    renderJobSource()

    const appButton = await screen.findByRole("button", { name: "app" })
    const chevron = within(appButton).getByText(">")

    expect(chevron).not.toHaveClass("rotate-90")

    fireEvent.click(appButton)

    expect(chevron).toHaveClass("rotate-90")
    expect(appButton).toHaveAttribute("aria-expanded", "true")
  })
})

vi.mock("react-joyride", async (importOriginal) => ({
  ...(await importOriginal<typeof import("react-joyride")>()),
  Joyride: ({ run, onEvent }: { run: boolean; onEvent: (event: { status: string }) => void }) =>
    run ? <button onClick={() => onEvent({ status: "skipped" })}>Skip tour</button> : null
}))

describe("Job detail tour", () => {
  afterEach(() => vi.restoreAllMocks())

  function renderWithBootstrap(seenTours: string[] = []) {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(seenTours))
    return render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/app-shell/jobs/1"]}>
            <JobDetailView activeTab="summary" onSelectTab={() => {}} payload={jobPayload()} prefix="/app-shell" queryKey={["jobs", "1", "detail", ""]} />
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )
  }

  it("dismisses the job_detail tour independently of other tours", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ seen_tours: ["dashboard", "job_detail"] }))
    renderWithBootstrap(["dashboard"])
    fireEvent.click(screen.getByRole("button", { name: "Skip tour" }))
    await waitFor(() => expect(screen.queryByRole("button", { name: "Skip tour" })).not.toBeInTheDocument())
    const dismiss = fetchSpy.mock.calls.find(([path, init]) => path === "/api/v1/app/tours/dismiss" && init?.method === "POST")
    expect(JSON.parse(String(dismiss?.[1]?.body))).toMatchObject({ tour_id: "job_detail" })
  })

  it("shows the unseen job detail tour", () => {
    renderWithBootstrap([])
    expect(screen.getByRole("button", { name: "Skip tour" })).toBeInTheDocument()
  })

  it("hides the previously seen job detail tour", () => {
    renderWithBootstrap(["job_detail"])
    expect(screen.queryByRole("button", { name: "Skip tour" })).not.toBeInTheDocument()
  })

  it("renders the timeline tour target when the timeline is visible", () => {
    const p = jobPayload()
    renderJobDetail({ ...p, actions: { ...p.actions, can_view_timeline: true } })
    expect(document.querySelector("[data-tour='job-timeline']")).toBeInTheDocument()
  })

  it("renders the header actions tour target", () => {
    renderJobDetail(jobPayload())
    expect(document.querySelector("[data-tour='job-approve']")).toBeInTheDocument()
  })

  it("keeps header actions in the right side of the header area", () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))
    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2 } }), {
      initialEntry: "/app-shell/jobs/2?job_nav=nav-token"
    })

    const actionSlot = screen.getByTestId("job-header-actions")
    const header = screen.getByText("Add origin chat link").closest("header")
    const titleLine = screen.getByTestId("job-header-title")
    const secondLine = actionSlot.parentElement
    const metadata = screen.getByTestId("job-header-metadata")

    expect(header).toContainElement(actionSlot)
    expect(header?.firstElementChild).toBe(titleLine)
    expect(secondLine?.parentElement).toBe(header)
    expect(secondLine?.firstElementChild).toBe(metadata)
    expect(secondLine?.lastElementChild).toBe(actionSlot)
    expect(secondLine).toHaveClass("flex-row", "flex-wrap", "items-center", "justify-between")
    expect(metadata).toHaveClass("flex-1")
    expect(metadata).not.toHaveClass("w-full")
    expect(actionSlot).toHaveClass("w-auto", "justify-end", "shrink-0")
    expect(actionSlot).toContainElement(screen.getByRole("button", { name: "More actions" }))
    const navigation = screen.getByLabelText("Job navigation")
    expect(actionSlot).toContainElement(navigation)
    expect(navigation).toHaveClass("hidden", "sm:inline-flex")
  })

  it("renders the compact second-line metadata in the requested order", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          state: "implemented",
          summary_state: "implemented",
          credential_mode: "pat",
          workflows_count: 1,
          runs_count: 23,
          total_cost_usd: 0.5,
          source_chat: {
            chat_id: 435,
            chat_title: "Recurring Tasks Investigation",
            proposal_id: 9,
            proposal_kind: "syrus_issue",
            message_id: 12,
            path: "/chats/435#message-12",
            label: "Job proposal in Recurring Tasks Investigation"
          }
        }
      })
    )

    const titleLine = screen.getByTestId("job-header-title")
    const metadata = screen.getByTestId("job-header-metadata")
    const header = titleLine.closest("header")

    expect(titleLine.textContent).toMatch(/JOB-1\s*·\s*Add origin chat link/)
    expect(metadata.textContent).toMatch(/Awaiting review\s*·\s*acme\/widgets\s*·\s*codex\s*·\s*CHAT-435\s*Chat/i)
    expect(metadata).not.toHaveTextContent("Recurring Tasks Investigation")
    expect(within(metadata).getByRole("link", { name: "Chat" })).toHaveAttribute("href", "/app-shell/chats/435#message-12")
    expect(within(header!).queryByText("Direct Job")).not.toBeInTheDocument()
    expect(within(header!).queryByText("pat")).not.toBeInTheDocument()
    expect(within(header!).queryByText(/1 workflow/)).not.toBeInTheDocument()
    expect(within(header!).queryByText(/23 runs/)).not.toBeInTheDocument()
    expect(within(header!).queryByRole("link", { name: "$0.5000" })).not.toBeInTheDocument()
  })

  it("renders the details section tour target", () => {
    renderJobDetail(jobPayload())
    expect(document.querySelector("[data-tour='job-pr-link']")).toBeInTheDocument()
  })

  it("renders the feedback tour target when job is in implemented state", () => {
    renderJobDetail(jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented" } }))
    expect(document.querySelector("[data-tour='job-feedback']")).toBeInTheDocument()
  })
})

describe("Job detail navigation", () => {
  afterEach(() => {
    window.sessionStorage.clear()
    vi.restoreAllMocks()
  })

  it("does not show navigation controls without an activated context token", () => {
    renderJobDetail(jobPayload())

    expect(screen.queryByLabelText("Job navigation")).not.toBeInTheDocument()
  })

  it("does not inherit an unrelated stored context on a direct Job URL", () => {
    storeJobNavigationContext(jobNavigationContext({ token: "stored-context", currentJobId: 1 }))

    renderJobDetail(jobPayload())

    expect(screen.queryByLabelText("Job navigation")).not.toBeInTheDocument()
  })

  it("shows previous, next, position, and jump options from the activated snapshot", () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))

    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2, issue_title: "Changed after capture", summary_state: "approved" } }), {
      initialEntry: "/app-shell/jobs/2?job_nav=nav-token"
    })

    expect(screen.getByLabelText("Job navigation")).toBeInTheDocument()
    expect(screen.getByText("2 of 3")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Previous Job" })).toBeEnabled()
    expect(screen.getByRole("button", { name: "Next Job" })).toBeEnabled()
    expect(screen.getByRole("button", { name: "Jump to Job" })).toHaveTextContent("JOB-2")
    expect(screen.getByRole("button", { name: "Jump to Job" })).not.toHaveTextContent("Second snapshot title")
    fireEvent.click(screen.getByRole("button", { name: "Jump to Job" }))
    expect(screen.getByRole("option", { name: "2. JOB-2 — Second snapshot title" })).toBeInTheDocument()
  })

  it.each([
    ["pr_merged", "Merged", "success"],
    ["external_pr_merged", "Merged", "success"],
    ["cancelled", "Cancelled", "neutral"],
    ["external_pr_closed", "Closed", "neutral"],
    ["no_changes", "No change needed", "success"],
    ["too_many_failures", "Gave up", "danger"]
  ])("keeps %s consistent in the header, summary and jump list", (reason, label, tone) => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))
    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2, state: "closed", summary_state: "closed", closure_reason: reason } }), {
      initialEntry: "/app-shell/jobs/2?job_nav=nav-token"
    })
    fireEvent.click(screen.getByRole("button", { name: "Jump to Job" }))
    const details = screen.getByRole("heading", { name: "Details" }).closest("section")!
    const option = screen.getByRole("option", { name: "2. JOB-2 — Second snapshot title" })
    for (const region of [screen.getByTestId("job-header-metadata"), details, option]) {
      expect(within(region).getByText(label).closest("[data-work-tone]")).toHaveAttribute("data-work-tone", tone)
    }
  })

  it("shows each job's status under its slug in the jump list", () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))

    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2, state: "implemented", summary_state: "implemented" } }), {
      initialEntry: "/app-shell/jobs/2?job_nav=nav-token"
    })

    fireEvent.click(screen.getByRole("button", { name: "Jump to Job" }))

    expect(screen.getByRole("option", { name: "1. JOB-1 — First snapshot title" })).toHaveTextContent("Running")
    expect(screen.getByRole("option", { name: "2. JOB-2 — Second snapshot title" })).toHaveTextContent("Awaiting review")
    expect(screen.getByRole("option", { name: "3. JOB-3 — Third snapshot title" })).toHaveTextContent("Queued")
  })

  it("overrides the current job's stale snapshot status with its live state", () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))

    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2, state: "approved", summary_state: "approved" } }), {
      initialEntry: "/app-shell/jobs/2?job_nav=nav-token"
    })

    fireEvent.click(screen.getByRole("button", { name: "Jump to Job" }))

    const currentOption = screen.getByRole("option", { name: "2. JOB-2 — Second snapshot title" })
    expect(currentOption).toHaveTextContent("Approved")
    expect(currentOption).not.toHaveTextContent("Awaiting review")

    expect(readJobNavigationContext("nav-token")?.items.find((item) => item.id === 2)?.state).toBe("approved")
  })

  it("does not show a trailing index number in the jump list", () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))

    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2 } }), {
      initialEntry: "/app-shell/jobs/2?job_nav=nav-token"
    })

    fireEvent.click(screen.getByRole("button", { name: "Jump to Job" }))

    const option = screen.getByRole("option", { name: "2. JOB-2 — Second snapshot title" })
    expect(within(option).queryByText("2", { exact: true })).not.toBeInTheDocument()
  })

  it("shows the owner badge and relative update time under the slug when provided", () => {
    storeJobNavigationContext(
      jobNavigationContext({
        currentJobId: 2,
        items: [
          { id: 1, slug: "JOB-1", path: "/jobs/1", title: "First snapshot title", repository: "acme/widgets", state: "running" },
          {
            id: 2,
            slug: "JOB-2",
            path: "/jobs/2",
            title: "Second snapshot title",
            repository: "acme/widgets",
            state: "implemented",
            ownerBadge: { label: "jane@example.com", kind: "other_user" },
            updatedAt: "2026-09-11T11:00:00Z"
          },
          { id: 3, slug: "JOB-3", path: "/jobs/3", title: "Third snapshot title", repository: "acme/widgets", state: "queued" }
        ]
      })
    )

    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2 } }), {
      initialEntry: "/app-shell/jobs/2?job_nav=nav-token"
    })

    fireEvent.click(screen.getByRole("button", { name: "Jump to Job" }))

    const option = screen.getByRole("option", { name: "2. JOB-2 — Second snapshot title" })
    expect(within(option).getByText("jane@example.com")).toBeInTheDocument()

    const singleUserOption = screen.getByRole("option", { name: "1. JOB-1 — First snapshot title" })
    expect(within(singleUserOption).queryByText("jane@example.com")).not.toBeInTheDocument()
  })

  it("identifies a job created by another user", async () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          creator_user: { id: 2, display_name: "Julia", email_address: "julia@example.com" },
          created_by_current_user: false
        }
      })
    )

    const detailsSection = screen.getByRole("heading", { name: "Details" }).closest("section")
    expect(within(detailsSection!).getByText("Created by")).toBeInTheDocument()
    expect(within(detailsSection!).getByText("Julia")).toBeInTheDocument()
  })

  it("adds horizontal and vertical gaps between metadata chips so separators don't glue to text", () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))
    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2 } }), {
      initialEntry: "/app-shell/jobs/2?job_nav=nav-token"
    })

    fireEvent.click(screen.getByRole("button", { name: "Jump to Job" }))

    const option = screen.getByRole("option", { name: "2. JOB-2 — Second snapshot title" })
    const metadataLine = within(option).getByText("JOB-2").closest("div")
    expect(metadataLine).toHaveClass("gap-x-1.5", "gap-y-1")
  })

  it("uses the captured snapshot for previous and next navigation", () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))
    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2 } }), {
      initialEntry: "/app-shell/jobs/2?tab=workflows&job_nav=nav-token",
      showLocation: true
    })

    fireEvent.click(screen.getByRole("button", { name: "Next Job" }))
    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/3?tab=workflows&job_nav=nav-token")

    fireEvent.click(screen.getByRole("button", { name: "Previous Job" }))
    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/1?tab=workflows&job_nav=nav-token")
  })

  it("keeps path-based source tab navigation on the source route", () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))
    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2 } }), {
      activeTab: "source",
      initialEntry: "/app-shell/jobs/2/source?diff_base=aaa&diff_head=bbb&job_nav=nav-token",
      showLocation: true
    })

    fireEvent.click(screen.getByRole("button", { name: "Next Job" }))

    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/3/source?job_nav=nav-token")
  })

  it("navigates with N and P while ignoring form and editable focus", () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))
    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2 } }), {
      initialEntry: "/app-shell/jobs/2?job_nav=nav-token",
      showLocation: true
    })

    const input = document.createElement("input")
    document.body.appendChild(input)
    input.focus()
    fireEvent.keyDown(input, { key: "n" })
    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/2?job_nav=nav-token")
    input.remove()

    const editor = document.createElement("div")
    editor.setAttribute("contenteditable", "true")
    document.body.appendChild(editor)
    editor.focus()
    fireEvent.keyDown(editor, { key: "n" })
    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/2?job_nav=nav-token")
    editor.remove()

    fireEvent.keyDown(window, { key: "n" })
    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/3?job_nav=nav-token")

    fireEvent.keyDown(window, { key: "p" })
    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/1?job_nav=nav-token")
  })

  it("ignores navigation shortcuts while a dialog is open", () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))
    renderJobDetail(
      jobPayload({ job: { ...baseJob(), id: 2, state: "implemented", summary_state: "implemented" }, actions: { ...jobPayload().actions, can_approve: true } }),
      {
        initialEntry: "/app-shell/jobs/2?job_nav=nav-token",
        showLocation: true
      }
    )

    fireEvent.keyDown(window, { key: "a", altKey: true })
    expect(screen.getByRole("dialog")).toBeInTheDocument()

    fireEvent.keyDown(window, { key: "n" })
    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/2?job_nav=nav-token")
  })

  it("explains when chat feedback was cancelled before it was pushed", () => {
    renderJobDetail(
      jobPayload({
        job: {
          ...baseJob(),
          needs_attention: true,
          needs_attention_reason: "unapplied_chat_feedback",
          pending_chat_feedback: [{ id: 1, feedback: "Keep the fallback visible after recovery.", workflow_id: 42, created_at: "2026-12-26T12:00:00Z" }]
        }
      })
    )

    expect(screen.getByText("Chat feedback was cancelled before it was pushed. Review or reapply that feedback before approving this job.")).toBeInTheDocument()
    expect(screen.getByText("Keep the fallback visible after recovery.")).toBeInTheDocument()
  })

  it('renders to the right of the "..." overflow menu in the header', () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))
    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2 } }), {
      initialEntry: "/app-shell/jobs/2?job_nav=nav-token"
    })

    const overflowMenuButton = screen.getByRole("button", { name: "More actions" })
    const jumpButton = screen.getByRole("button", { name: "Jump to Job" })

    expect(overflowMenuButton.compareDocumentPosition(jumpButton) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  })

  it("opens the jump list right-anchored to the control so it extends leftward instead of off-screen", () => {
    storeJobNavigationContext(jobNavigationContext({ currentJobId: 2 }))
    renderJobDetail(jobPayload({ job: { ...baseJob(), id: 2 } }), {
      initialEntry: "/app-shell/jobs/2?job_nav=nav-token"
    })

    fireEvent.click(screen.getByRole("button", { name: "Jump to Job" }))

    const jumpList = screen.getByRole("listbox")
    expect(jumpList).toHaveClass("right-0")
    expect(jumpList).not.toHaveClass("left-8")
  })
})

describe("Job Detail keyboard shortcuts", () => {
  afterEach(() => vi.restoreAllMocks())

  it("does not register the approve shortcut when the job cannot be approved", () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "ok" }))
    renderJobDetail(jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented" } }))

    fireEvent.keyDown(window, { key: "a", altKey: true })

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    expectNoWrites(fetchSpy.mock.calls)
  })

  it("arms a confirmation before approving on the shortcut path and executes on confirm", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Job approved." }))
    const payload = jobPayload({ job: { ...baseJob(), entity_revision: 23, state: "implemented", summary_state: "implemented" } })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_approve: true } })

    fireEvent.keyDown(window, { key: "a", altKey: true })

    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())
    expect(screen.getByText("Approve this Job?")).toBeInTheDocument()
    expectNoWrites(fetchSpy.mock.calls)

    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/jobs/1/approve",
        expect.objectContaining({ method: "POST", body: JSON.stringify({ expected_revision: 23 }) })
      )
    })
  })

  it("does not approve from a plain letter shortcut even when approve is available", () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Job approved." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented" } })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_approve: true } })

    fireEvent.keyDown(window, { key: "a" })

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    expectNoWrites(fetchSpy.mock.calls)
  })

  it("cancels the armed approve confirmation on Escape without executing", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Job approved." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented" } })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_approve: true } })

    fireEvent.keyDown(window, { key: "a", altKey: true })
    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())

    fireEvent.keyDown(document, { key: "Escape" })

    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument())
    expectNoWrites(fetchSpy.mock.calls)
  })

  it("leaves the approve button's direct mouse-click behavior unchanged (no confirmation)", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Job approved." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented" } })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_approve: true } })

    fireEvent.click(screen.getByRole("button", { name: "Approve" }))

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/approve", expect.objectContaining({ method: "POST" }))
    })
  })

  it("shows only the actionable recovery message when approval encounters contention", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        {
          error: {
            code: "approval_retryable",
            message: "Approval could not acquire its database lock. Please retry the approval."
          }
        },
        503
      )
    )
    const payload = jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented" } })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_approve: true } })

    fireEvent.click(screen.getByRole("button", { name: "Approve" }))

    expect(await screen.findByText("Approval was blocked by temporary database contention. No landing work started; try approving again.")).toBeInTheDocument()
    expect(screen.queryByText("Job command failed.")).not.toBeInTheDocument()
  })

  it("routes the approve shortcut through the same preview-stop prompt the button's click path uses", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Job approved." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented" } })
    renderJobDetail({
      ...payload,
      actions: { ...payload.actions, can_approve: true },
      preview: { id: 1, state: "running", url: "http://localhost:3001", expires_at: null, error_message: null, error_reason: null }
    })

    fireEvent.keyDown(window, { key: "a", altKey: true })

    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())
    expect(screen.getByText("Approve this Job?")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    // Confirming the shortcut must fall through to the button's own click
    // path (onApprove -> withPreviewStop), which intercepts with the
    // preview-stop prompt instead of approving immediately.
    await waitFor(() => expect(screen.getByText("A preview environment is running")).toBeInTheDocument())
    expectNoWrites(fetchSpy.mock.calls)

    fireEvent.click(screen.getByRole("button", { name: "Keep running" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/approve", expect.objectContaining({ method: "POST" }))
    })
  })

  it("shows Close instead of Approve for a reviewable investigation job, and confirms before closing", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Investigation closed as reviewed." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented", investigation: true } })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_approve: false, can_close_investigation: true } })

    expect(screen.queryByRole("button", { name: "Approve" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Close" }))

    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())
    expect(screen.getByText("Close this investigation as reviewed?")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/close_investigation", expect.objectContaining({ method: "POST" }))
    })
  })

  it("arms a confirmation before reopening on the shortcut path and executes on confirm", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Job reopened." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "closed", summary_state: "closed" } })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_reopen: true } })

    fireEvent.keyDown(window, { key: "o", altKey: true })

    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())
    expect(screen.getByText("Reopen this Job?")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/reopen", expect.objectContaining({ method: "POST" }))
    })
  })

  it("leaves the reopen button's direct mouse-click behavior unchanged (no confirmation)", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Job reopened." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "closed", summary_state: "closed" } })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_reopen: true } })

    fireEvent.click(screen.getByRole("button", { name: "Reopen" }))

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/reopen", expect.objectContaining({ method: "POST" }))
    })
  })

  it("reuses the existing unapprove confirmation on the shortcut path", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Unapproved." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "approved", summary_state: "approved" } })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_unapprove: true } })

    fireEvent.keyDown(window, { key: "u", altKey: true })

    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())
    expect(screen.getByText("Move this Job back to implemented?")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/unapprove", expect.objectContaining({ method: "POST" }))
    })
  })

  it("reuses the existing cancel confirmation on the shortcut path", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Cancelled." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented" } })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_cancel: true } })

    fireEvent.keyDown(window, { key: "x", altKey: true })

    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())
    expect(screen.getByText("Cancel any running work and close this Job?")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/cancel", expect.objectContaining({ method: "POST" }))
    })
  })

  it("reuses the existing stop-landing confirmation on the shortcut path", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Landing stopped." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "landing", summary_state: "landing" } })
    renderJobDetail({ ...payload, actions: { ...payload.actions, can_stop_landing: true } })

    fireEvent.keyDown(window, { key: "s", altKey: true })

    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/stop_landing", expect.objectContaining({ method: "POST" }))
    })
  })

  it("prefers retry_failed_step_action over retry_implementation_action for the retry shortcut, confirming first", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Retrying." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "failed", summary_state: "failed" } })
    renderJobDetail({
      ...payload,
      actions: {
        ...payload.actions,
        retry_failed_step_action: { key: "retry_failed_step", label: "Retry failed step", path: "/api/v1/app/jobs/1/retry_failed_step" },
        retry_implementation_action: { key: "retry_implementation", label: "Retry", path: "/api/v1/app/jobs/1/retry_implementation" }
      }
    })

    fireEvent.keyDown(window, { key: "r", altKey: true })

    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())
    expect(screen.getByText("Retry this Job now?")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/retry_failed_step", expect.objectContaining({ method: "POST" }))
    })
  })

  it("opens the retry modal from the retry shortcut when no failed step is retryable", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Retrying." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "failed", summary_state: "failed" } })
    renderJobDetail({
      ...payload,
      actions: {
        ...payload.actions,
        retry_implementation_action: { key: "retry_implementation", label: "Retry", path: "/api/v1/app/jobs/1/retry_implementation" }
      }
    })

    fireEvent.keyDown(window, { key: "r", altKey: true })

    const dialog = await screen.findByRole("dialog")
    fireEvent.click(within(dialog).getByRole("button", { name: "Retry" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/retry_implementation", expect.objectContaining({ method: "POST", body: JSON.stringify({}) }))
    })
  })

  it("does not expose the failed-step header shortcut while active work blocks recovery", async () => {
    const fetchSpy = vi.spyOn(window, "fetch")
    const payload = jobPayload({ job: { ...baseJob(), state: "failed", summary_state: "failed" } })
    renderJobDetail({
      ...payload,
      actions: {
        ...payload.actions,
        retry_failed_step_action: null,
        retry_implementation_action: null,
        retry_failed_step_blocker: {
          reason_code: "active_work_lock",
          workflow_slug: "WF-987",
          message: "Available after WF-987 finishes."
        }
      }
    })

    fireEvent.keyDown(window, { key: "r", altKey: true })

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    expectNoWrites(fetchSpy.mock.calls)
  })

  it("does not register the retry shortcut when no retry action is available", () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "ok" }))
    renderJobDetail(jobPayload({ job: { ...baseJob(), state: "failed", summary_state: "failed" } }))

    fireEvent.keyDown(window, { key: "r", altKey: true })

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    expectNoWrites(fetchSpy.mock.calls)
  })

  it("toggles pin immediately on the shortcut path, without a confirmation dialog", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Pinned." }))
    renderJobDetail(jobPayload({ pinned: false }))

    fireEvent.keyDown(window, { key: "p", altKey: true })

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()
    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/pin", expect.objectContaining({ method: "POST" }))
    })
  })

  it("groups the header-action shortcuts under the Job Detail heading in the help modal", () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))
    const payload = jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented" } })
    const withActions = { ...payload, actions: { ...payload.actions, can_approve: true } }

    render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/app-shell/jobs/1"]}>
            <JobDetailView activeTab="summary" onSelectTab={() => {}} payload={withActions} prefix="/app-shell" queryKey={["jobs", "1", "detail", ""]} />
            <ShortcutsHelpModal onClose={() => {}} open />
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )

    const heading = screen.getByRole("heading", { name: "Job Detail", level: 3 })
    const group = heading.closest("div") as HTMLElement
    expect(within(group).getByText("Approve")).toBeInTheDocument()
    expect(within(group).getByText("Pin")).toBeInTheDocument()
    expect(within(group).getByText("Alt + A")).toBeInTheDocument()
    expect(within(group).getByText("Alt + P")).toBeInTheDocument()
  })
})

describe("Job Detail notification confirmations", () => {
  afterEach(() => vi.restoreAllMocks())

  it("opens an eligible approval confirmation without mutating on arrival", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Job approved." }))
    const payload = jobPayload({ job: { ...baseJob(), state: "implemented", summary_state: "implemented" } })
    renderJobDetail(
      { ...payload, actions: { ...payload.actions, can_approve: true } },
      {
        initialEntry: "/app-shell/jobs/1?notification_action=approve",
        showLocation: true
      }
    )

    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())
    expect(screen.getByText("Approve this Job?")).toBeInTheDocument()
    expectNoWrites(fetchSpy.mock.calls)
    expect(screen.getByTestId("location")).toHaveTextContent("/app-shell/jobs/1")
    expect(screen.getByTestId("location")).not.toHaveTextContent("notification_action")
  })

  it("opens the server-selected retry confirmation without mutating on arrival", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ message: "Retry started." }))
    const payload = jobPayload()
    renderJobDetail(
      {
        ...payload,
        actions: {
          ...payload.actions,
          retry_implementation_action: { key: "retry_implementation", label: "Retry", path: "/api/v1/app/jobs/1/retry_implementation" }
        }
      },
      { initialEntry: "/app-shell/jobs/1?notification_action=retry" }
    )

    await waitFor(() => expect(screen.getByRole("dialog")).toBeInTheDocument())
    expect(screen.getByText("Retry this Job from its currently eligible recovery point?")).toBeInTheDocument()
    expectNoWrites(fetchSpy.mock.calls)
  })
})

function renderFeedbackHistory(workflows: JobWorkflow[]) {
  const entries: JobDetailPayload["feedback_history"] = workflows.flatMap<JobDetailPayload["feedback_history"][number]>((workflow) => {
    if (workflow.trigger_kind === "chat_feedback") {
      const body = typeof workflow.artifacts?.chat_feedback === "string" ? workflow.artifacts.chat_feedback : ""
      if (!body) return []
      return [
        {
          kind: "chat_feedback" as const,
          body,
          created_at: workflow.created_at,
          state: workflow.state,
          feedback_source: typeof workflow.artifacts?.feedback_source === "string" ? workflow.artifacts.feedback_source : null,
          workflow_id: workflow.id,
          workflow_slug: workflow.slug,
          workflow_path: workflow.path
        }
      ]
    }
    if (workflow.trigger_kind === "pr_comment" || workflow.trigger_kind === "external_pr_feedback") {
      return [
        {
          kind: workflow.trigger_kind as "pr_comment" | "external_pr_feedback",
          body: "",
          created_at: workflow.created_at,
          state: workflow.state,
          feedback_source: null,
          workflow_id: workflow.id,
          workflow_slug: workflow.slug,
          workflow_path: workflow.path
        }
      ]
    }
    return []
  })

  return render(
    <MemoryRouter>
      <FeedbackHistoryPanel entries={entries} prefix="/app-shell" />
    </MemoryRouter>
  )
}

function expectNoWrites(requests: Parameters<typeof fetch>[]) {
  const writes = requests.filter(([input, init]) => {
    const method = init?.method ?? (input instanceof Request ? input.method : "GET")
    return !["GET", "HEAD", "OPTIONS"].includes(method.toUpperCase())
  })
  expect(writes).toEqual([])
}

function renderJobDetail(
  payload: JobDetailPayload,
  options: {
    activeTab?: "summary" | "review" | "workflows" | "conversation" | "timeline" | "attachments" | "source" | "tests"
    initialEntry?: string
    showLocation?: boolean
    wrapInPageRoot?: boolean
  } = {}
) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
  queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))
  seedJobPanelQueries(queryClient, payload)

  const detailView = (
    <JobDetailView
      activeTab={options.activeTab || "summary"}
      onSelectTab={() => {}}
      payload={payload}
      prefix="/app-shell"
      queryKey={["jobs", String(payload.job.id), "detail", ""]}
    />
  )

  const rendered = render(
    <QueryClientProvider client={queryClient}>
      <ShortcutsProvider>
        <MemoryRouter initialEntries={[options.initialEntry ?? "/app-shell/jobs/1"]}>
          {options.showLocation ? <LocationProbe /> : null}
          {options.wrapInPageRoot ? (
            <Page.Root aria-label="Job" gutter="responsive" size="wide">
              {detailView}
            </Page.Root>
          ) : (
            detailView
          )}
        </MemoryRouter>
      </ShortcutsProvider>
    </QueryClientProvider>
  )
  return { ...rendered, queryClient }
}

function seedJobPanelQueries(queryClient: QueryClient, payload: JobDetailPayload) {
  // JobDetailView tests exercise the server-provided snapshot. Keep the
  // always-fresh preview/deploy queries from consuming action-specific fetch
  // mocks; PreviewPanel.test.tsx covers their mount refetching and polling.
  const updatedAt = Date.now() + 60 * 60 * 1000
  queryClient.setQueryData(["job-preview", payload.job.id], { preview: payload.preview, preview_projects: payload.preview_projects ?? [] }, { updatedAt })
  queryClient.setQueryData(["job-deploy", payload.job.id], { deploy: payload.deploy ?? null }, { updatedAt })
}

function LocationProbe() {
  const location = useLocation()
  return (
    <div data-testid="location">
      {location.pathname}
      {location.search}
    </div>
  )
}

function NavigateToJob2() {
  const navigate = useNavigate()
  return <button onClick={() => navigate("/jobs/2?tab=workflows")}>Go to Job 2</button>
}

function NavigateToJob2Summary() {
  const navigate = useNavigate()
  return <button onClick={() => navigate("/jobs/2")}>Go to Job 2</button>
}

function jobNavigationContext(overrides: Partial<JobNavigationContext> = {}): JobNavigationContext {
  return {
    token: "nav-token",
    kind: "dashboard",
    label: "Dashboard",
    currentJobId: 2,
    capturedAt: "2026-09-11T12:00:00Z",
    sourcePath: "/app-shell/dashboard",
    items: [
      { id: 1, slug: "JOB-1", path: "/jobs/1", title: "First snapshot title", repository: "acme/widgets", state: "running" },
      { id: 2, slug: "JOB-2", path: "/jobs/2", title: "Second snapshot title", repository: "acme/widgets", state: "implemented" },
      { id: 3, slug: "JOB-3", path: "/jobs/3", title: "Third snapshot title", repository: "acme/widgets", state: "queued" }
    ],
    ...overrides
  }
}

function mockMediaQuery(matches: boolean) {
  const original = Object.getOwnPropertyDescriptor(window, "matchMedia")

  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn((query: string) => ({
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

  return () => {
    if (original) {
      Object.defineProperty(window, "matchMedia", original)
    } else {
      Reflect.deleteProperty(window, "matchMedia")
    }
  }
}

function renderJobSource(payload: JobDetailPayload = jobPayload()) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
  queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))

  return render(
    <QueryClientProvider client={queryClient}>
      <ShortcutsProvider>
        <MemoryRouter initialEntries={["/app-shell/jobs/1?tab=source"]}>
          <JobDetailView activeTab="source" onSelectTab={() => {}} payload={payload} prefix="/app-shell" queryKey={["jobs", "1", "detail", ""]} />
        </MemoryRouter>
      </ShortcutsProvider>
    </QueryClientProvider>
  )
}

function mockJobSourceRequests() {
  return vi.spyOn(window, "fetch").mockImplementation((input) => {
    const url = requestUrl(input)
    const withFile = url.includes("path=app%2Fmodels%2Fuser.rb") || url.includes("path=app/models/user.rb")

    return Promise.resolve(jsonResponse(jobSourcePayload({ withFile })))
  })
}

function mockReviewWorkspaceRequests(files: JobSourceDiffPayload["files"] = []) {
  return vi.spyOn(window, "fetch").mockImplementation((input) => {
    const url = requestUrl(input)
    if (url.includes("/diff_review_comments")) {
      return Promise.resolve(jsonResponse({ job_id: 1, diff_review_version_id: 100, latest_version_id: 100, comments: [] }))
    }

    return Promise.resolve(
      jsonResponse({
        job_id: 1,
        base_ref: "base-sha",
        head_ref: "head-sha",
        merge_base_sha: "base-sha",
        default_ref: "main",
        branch_commits: [],
        truncated: false,
        diff_error: null,
        version: { id: 100, version_index: 1, base_sha: "base-sha", head_sha: "head-sha", label: "Version 1", reason: "initial" },
        versions: [{ id: 100, version_index: 1, base_sha: "base-sha", head_sha: "head-sha", label: "Version 1", reason: "initial", created_at: null }],
        files
      })
    )
  })
}

function requestUrl(input: Parameters<typeof fetch>[0]) {
  if (typeof input === "string") return input
  if (input instanceof Request) return input.url
  return String(input)
}

function jobPathsFor(id: number): JobDetailPayload["paths"] {
  const paths = jobPayload().paths
  return Object.fromEntries(
    Object.entries(paths).map(([key, value]) => [key, typeof value === "string" ? value.replaceAll("/jobs/1", `/jobs/${id}`) : value])
  ) as JobDetailPayload["paths"]
}

function jobPayload(overrides: Partial<JobDetailPayload> = {}): JobDetailPayload {
  return {
    job: baseJob(),
    repository: {
      id: 2,
      slug: "acme/widgets",
      owner: "acme",
      name: "widgets",
      default_branch: "main",
      review_policy: "self",
      feedback_policy: "confirm",
      repository_path: "/repositories/2",
      edit_repository_path: "/repositories/2/edit",
      main_health: "unknown",
      landing_paused: false,
      main_branch_repair_blocks_work: true
    },
    epic: null,
    origin_chat: null,
    preview: null,
    deploy: null,
    pinned: false,
    tags: [],
    tag_options: [],
    dependencies: [],
    dependents: [],
    unsatisfied_dependencies: [],
    dependency_target_options: [],
    epic_dependency_target_options: [],
    attachments: [],
    pr_links: [],
    typed_artifacts: [],
    coverage: null,
    summary: null,
    test_plan: null,
    report: null,
    feedback_history: [],
    pending_feedback: [],
    landing_queue_entry: null,
    workflows: [],
    workflows_pagination: {
      page: 1,
      per_page: 10,
      total_workflows: 0,
      total_pages: 1,
      first_item: 0,
      last_item: 0,
      previous_path: null,
      next_path: null
    },
    feature_flags: { terminal: false },
    actions: {
      can_write: true,
      can_manage_execution: true,
      can_review: true,
      can_administer: false,
      can_start: false,
      can_release_from_backlog: false,
      can_poll_feedback: false,
      can_rebase: false,
      can_check_mergeability: false,
      can_recheck_pr_checks: false,
      can_retry_pr_ingestion: false,
      can_retry: false,
      can_retry_from_failed_step: false,
      can_restart: false,
      can_cancel: false,
      can_stop_landing: false,
      can_approve: false,
      can_unapprove: false,
      can_close_investigation: false,
      can_reopen: false,
      can_mark_valid: false,
      can_claim: false,
      can_unclaim: false,
      can_override_dependencies: false,
      can_view_timeline: false,
      can_view_resource_admission_diagnostics: false,
      can_manage_tags: false,
      can_open_in_coding_mode: false,
      can_start_chat: false,
      can_open_in_local_mode: false,
      can_cancel_local_mode: false,
      can_start_preview: false,
      can_deploy: false,
      can_run_visual_review: false,
      can_run_visual_diff: false,
      can_override_pr_checks_landing_blocker: false,
      can_override_inherited_pr_checks: false,
      can_send_job_upstream: false,
      linked_chat_id: null,
      feedback_agent_options: [],
      rebase_agent_options: [],
      retry_agent_options: []
    },
    paths: {
      job_path: "/jobs/1",
      source_path: "/jobs/1/source",
      app_detail_path: "/api/v1/app/jobs/1",
      app_source_path: "/api/v1/app/jobs/1/source",
      app_timeline_path: "/api/v1/app/jobs/1/timeline",
      app_start_path: "/api/v1/app/jobs/1/start",
      app_release_from_backlog_path: "/api/v1/app/jobs/1/release_from_backlog",
      app_run_again_path: "/api/v1/app/jobs/1/run_again",
      app_restart_path: "/api/v1/app/jobs/1/restart",
      app_cancel_path: "/api/v1/app/jobs/1/cancel",
      app_stop_landing_path: "/api/v1/app/jobs/1/stop_landing",
      app_approve_path: "/api/v1/app/jobs/1/approve",
      app_unapprove_path: "/api/v1/app/jobs/1/unapprove",
      app_close_investigation_path: "/api/v1/app/jobs/1/close_investigation",
      app_reopen_path: "/api/v1/app/jobs/1/reopen",
      app_unland_path: "/api/v1/app/jobs/1/unland",
      app_poll_feedback_path: "/api/v1/app/jobs/1/poll_feedback",
      app_rebase_path: "/api/v1/app/jobs/1/rebase",
      app_recheck_pr_checks_path: "/api/v1/app/jobs/1/recheck_pr_checks",
      app_check_mergeability_path: "/api/v1/app/jobs/1/check_mergeability",
      app_retry_pr_ingestion_path: "/api/v1/app/jobs/1/retry_pr_ingestion",
      app_resume_path: "/api/v1/app/jobs/1/resume",
      app_tags_path: "/api/v1/app/jobs/1/tags",
      app_claim_path: "/api/v1/app/jobs/1/claim",
      app_dependencies_path: "/api/v1/app/jobs/1/dependencies",
      app_dependency_override_path: "/api/v1/app/admin/jobs/1/dependencies/override",
      app_epic_dependencies_path: "/api/v1/app/jobs/1/epic_dependencies",
      app_stack_base_path: "/api/v1/app/jobs/1/stack_base",
      app_mark_valid_path: "/api/v1/app/jobs/1/mark_valid",
      app_attachments_path: "/api/v1/app/jobs/1/attachments",
      app_start_chat_path: "/api/v1/app/jobs/1/start_chat",
      app_pin_path: "/api/v1/app/jobs/1/pin",
      app_pending_feedback_path: "/api/v1/app/jobs/1/pending_feedback",
      app_open_in_coding_mode_path: "/api/v1/app/jobs/1/open_in_coding_mode",
      app_open_in_local_mode_path: "/api/v1/app/jobs/1/open_in_local_mode",
      app_cancel_local_mode_path: "/api/v1/app/jobs/1/cancel_local_mode",
      app_priority_path: "/api/v1/app/jobs/1/priority",
      app_preview_path: "/api/v1/app/jobs/1/preview",
      app_preview_logs_path: "/api/v1/app/jobs/1/preview/logs",
      app_deploy_path: "/api/v1/app/jobs/1/deploy",
      app_visual_review_path: "/api/v1/app/jobs/1/visual_review",
      app_visual_diff_path: "/api/v1/app/jobs/1/visual_diff",
      app_ref_movement_actions_path: "/api/v1/app/jobs/1/ref_movement_actions",
      admin_resource_admission_path: "/admin/resource_admission"
    },
    ...overrides
  }
}

function workflowPagination(totalWorkflows: number): JobDetailPayload["workflows_pagination"] {
  return {
    page: 1,
    per_page: 10,
    total_workflows: totalWorkflows,
    total_pages: 1,
    first_item: totalWorkflows > 0 ? 1 : 0,
    last_item: totalWorkflows,
    previous_path: null,
    next_path: null
  }
}

function baseJob(): JobDetailPayload["job"] {
  return {
    id: 1,
    kind: "direct",
    investigation: false,
    state: "running",
    summary_state: "running",
    priority: "medium",
    validity: "valid",
    credential_mode: "app",
    agent_provider: "codex",
    job_provider_setting: "default",
    job_provider_setting_options: [
      { value: "default", label: "Default", configured: true, models: [] },
      { value: "codex", label: "Codex", configured: true, models: [{ id: "gpt-5.2-codex", label: "GPT-5.2 Codex" }] },
      { value: "claude", label: "Claude", configured: true, models: [{ id: "claude-sonnet-4-6", label: "Claude Sonnet 4.6" }] }
    ],
    model: null,
    effort_level: null,
    provider_routing_options: {
      agent_providers: [
        { value: "codex", label: "Codex", configured: true, models: [{ id: "gpt-5.2-codex", label: "GPT-5.2 Codex" }] },
        { value: "claude", label: "Claude", configured: true, models: [{ id: "claude-sonnet-4-6", label: "Claude Sonnet 4.6" }] }
      ],
      effort_levels: [
        { value: "low", label: "Low" },
        { value: "medium", label: "Medium" },
        { value: "high", label: "High" }
      ],
      triggers: {
        step_kinds: [{ value: "implement", label: "Implement" }],
        chat_roles: [{ value: "chat:coding", label: "Coding" }]
      },
      conditions: {
        workflow_trigger_kinds: [{ value: "initial", label: "Initial" }]
      },
      action_strategies: [{ value: "fallback_order", label: "Fallback order" }],
      condition_keys: []
    },
    provider_routing_rules: [],
    inherited_provider_routing_context: [],
    provider_routing_resolution: {
      source_scope: "user_default_provider",
      source_id: 1,
      fallback: true,
      reason: "user_default_provider",
      matched_rule: null,
      condition_results: null,
      final_action: { strategy: "fallback_order", candidates: [{ provider: "codex" }] }
    },
    provider_failover: undefined,
    stack_base: "auto",
    effective_base_branch: "main",
    issue_number: null,
    issue_url: null,
    issue_title: "Add origin chat link",
    issue_body: null,
    branch_name: "syrus/direct-1",
    pr_number: null,
    pr_url: null,
    external_pr_number: null,
    external_pr_url: null,
    no_pr_reason: null,
    pr_mergeable: null,
    pr_mergeable_checked_at: null,
    pr_checks: null,
    closure_reason: null,
    emergency_landed_at: null,
    emergency_landed_by_user: null,
    emergency_landed_by_membership_tier: null,
    landing_failure_reason: null,
    retry_state: undefined,
    approved_at: null,
    approved_via: null,
    creator_user: { id: 1, display_name: "Owner", email_address: "owner@example.com" },
    created_by_current_user: true,
    owner_user_id: null,
    owner_user: null,
    job_approvals: [],
    approval_status: null,
    claimed_at: null,
    claimed_by_user: null,
    claimed_by_current_user: false,
    total_cost_usd: null,
    billed_runs_count: 0,
    source_chat: null,
    discussion_chat: null,
    workflows_count: 0,
    runs_count: 0,
    any_active_run: false,
    prepare_skipped: false,
    prepare_skip_reason: null,
    delivery_status: "waiting_for_local_approval",
    delivery_track: "default",
    delivery_target_ref: "main",
    needs_attention: false,
    needs_attention_reason: null,
    needs_attention_since: null,
    grace_period_expires_at: null,
    main_branch_repair: false,
    created_at: null,
    updated_at: null,
    started_at: null,
    finished_at: null,
    start_blocked_reason: null,
    start_blocked_at: null,
    start_blocked_next_check_at: null,
    start_blocked_count: null,
    start_blocked_details: null,
    start_blocked_breakdown: null,
    runaway_protection: null
  }
}

function jobSourcePayload(overrides: { withFile?: boolean; file?: NonNullable<JobSourcePayload["file"]> } = {}): JobSourcePayload {
  const file =
    overrides.file || (overrides.withFile ? { path: "app/models/user.rb", name: "user.rb", size: 15, language: "ruby", content: "class User\nend\n" } : null)

  return {
    job_id: 1,
    repository: { id: 2, slug: "acme/widgets", default_branch: "main", repository_path: "/repositories/2" },
    branch_name: "syrus/direct-1",
    default_ref: "main",
    selected_ref: "deadbeef12345678",
    selected_path: file?.path || null,
    tree_path: "",
    merge_base_sha: "aabbccdd1234567",
    branch_commits: [{ sha: "deadbeef12345678", short_sha: "deadbee", message: "Repair source browser", date: "2026-06-28T10:00:00Z" }],
    tree_items: [
      { path: "app/models/user.rb", name: "user.rb", size: 512, language: "ruby", type: "file" },
      { path: "README.md", name: "README.md", size: 128, language: "markdown", type: "file" }
    ],
    tree_truncated: false,
    file,
    source_error: null,
    file_error: null,
    paths: {
      job_path: "/jobs/1",
      source_path: "/jobs/1/source",
      app_source_path: "/api/v1/app/jobs/1/source"
    }
  }
}

function workflow(overrides: Partial<JobWorkflow>): JobWorkflow {
  const id = overrides.id ?? 1
  return {
    id,
    slug: `WF-${id}`,
    path: `/workflows/${id}`,
    trigger_kind: "initial",
    agent_provider: "codex",
    state: "succeeded",
    failure_count: 0,
    artifacts: {},
    cleaned_up_at: null,
    retry_available: false,
    started_at: null,
    finished_at: null,
    created_at: null,
    updated_at: null,
    app_retry_step_path: `/workflows/${id}/retry`,
    app_push_commits_path: `/workflows/${id}/push_commits`,
    app_force_push_branch_path: `/workflows/${id}/force_push_branch`,
    app_discard_branch_output_path: `/workflows/${id}/discard_branch_output`,
    steps: [],
    ...overrides
  }
}

function step(overrides: Partial<JobStep>): JobStep {
  const id = overrides.id ?? 1
  return {
    id,
    kind: "implement",
    display_name: "Implement",
    display_status: "succeeded",
    position: 1,
    iteration: null,
    loop_id: null,
    state: "succeeded",
    started_at: null,
    finished_at: null,
    created_at: null,
    updated_at: null,
    details: null,
    warnings: [],
    latest: true,
    runs: [],
    ...overrides
  }
}

function run(overrides: Partial<JobRun>): JobRun {
  const id = overrides.id ?? 1
  return {
    id,
    state: "succeeded",
    trigger_kind: "initial",
    agent_provider: "codex",
    agent_outcome: "success",
    agent_turns: 1,
    agent_pr_title: null,
    agent_summary: null,
    parent_session_id: null,
    skill_source: null,
    skill_resolved_path: null,
    skill_resolved_class: null,
    head_sha: null,
    iteration: null,
    started_at: null,
    last_heartbeat_at: null,
    finished_at: null,
    created_at: null,
    updated_at: null,
    cost_usd: null,
    input_tokens: null,
    output_tokens: null,
    agent_diff_present: false,
    agent_diff_bytes: 0,
    step_agent_diff_present: false,
    step_agent_diff_bytes: 0,
    step_diff_matches_diff: false,
    job_log_count: 0,
    rate_limited: false,
    failure_classification: null,
    run_diagnostic: null,
    health_snapshots: [],
    agent_session: null,
    can_stop: false,
    can_diagnose: false,
    can_resume: false,
    app_artifacts_path: `/api/v1/app/jobs/1/runs/${id}/artifacts`,
    app_stop_path: `/api/v1/app/jobs/1/runs/${id}/stop`,
    app_diagnose_path: `/api/v1/app/jobs/1/runs/${id}/diagnose`,
    app_resume_path: `/api/v1/app/jobs/1/runs/${id}/resume`,
    app_grade_log_path: null,
    ...overrides
  }
}

describe("Job unland controls", () => {
  afterEach(() => vi.restoreAllMocks())

  it("shows the dry-run audit plan before creating rollback work", async () => {
    const payload = jobPayload()
    payload.job = { ...payload.job, state: "closed", summary_state: "closed", unland: { state: "landed", rollback_job: null } }
    payload.actions = { ...payload.actions, can_unland: true }
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        subject: "JOB-1",
        affected: ["JOB-1"],
        base_sha: "base",
        commits: ["abc123"],
        files: ["app/a.rb"],
        dependents: ["JOB-9"],
        deployment_stages: { "JOB-1": ["production"] },
        warnings: ["Deployment reached"],
        graders: ["smoke"]
      })
    )

    renderJobDetail(payload)
    fireEvent.click(screen.getByRole("button", { name: "Unland Job" }))

    const dialog = await screen.findByRole("dialog")
    for (const detail of ["abc123", "app/a.rb", "JOB-9", "production", "smoke"]) {
      expect(
        within(dialog)
          .getAllByRole("listitem")
          .some((item) => item.textContent?.includes(detail)),
        detail
      ).toBe(true)
    }
    expect(dialog).toHaveTextContent("Deployment reached")
    expect(dialog).toHaveTextContent("does not automatically roll back")
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/jobs/1/unland", expect.anything())
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/jobs/1/unland", expect.objectContaining({ method: "POST" }))
  })

  it("links active rollback progress without presenting the original as active", () => {
    const payload = jobPayload()
    payload.job = {
      ...payload.job,
      state: "closed",
      summary_state: "closed",
      unland: { state: "in_progress", rollback_job: { id: 2, slug: "JOB-2", title: "Rollback", state: "running", path: "/jobs/2" } }
    }
    renderJobDetail(payload)

    expect(screen.getByText("Unland in progress. The original Job remains closed.")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "JOB-2" })).toHaveAttribute("href", "/app-shell/jobs/2")
  })

  it("hides the unland control when unlanding is unavailable but keeps rollback history visible", () => {
    const payload = jobPayload()
    payload.job = {
      ...payload.job,
      state: "closed",
      summary_state: "closed",
      unland: { available: false, state: "in_progress", rollback_job: { id: 2, slug: "JOB-2", title: "Rollback", state: "running", path: "/jobs/2" } }
    }
    payload.actions = { ...payload.actions, can_unland: false }
    payload.paths = { ...payload.paths, app_unland_path: null }
    renderJobDetail(payload)

    expect(screen.queryByRole("button", { name: "Unland Job" })).not.toBeInTheDocument()
    expect(screen.getByText("Unland in progress. The original Job remains closed.")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "JOB-2" })).toBeInTheDocument()
  })
})

describe("PrChecksBanner attribution", () => {
  function renderWithChecks(pr_checks: Record<string, unknown>, overrides: Partial<JobDetailPayload> = {}) {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: Infinity } } })
    queryClient.setQueryData(["bootstrap"], buildBootstrap(["job_detail"]))
    const payload = jobPayload(overrides)
    const withChecks = { ...payload, job: { ...payload.job, pr_checks } } as unknown as JobDetailPayload

    return render(
      <QueryClientProvider client={queryClient}>
        <ShortcutsProvider>
          <MemoryRouter initialEntries={["/app-shell/jobs/1"]}>
            <JobDetailView activeTab="summary" onSelectTab={() => {}} payload={withChecks} prefix="/app-shell" queryKey={["jobs", "1", "detail", ""]} />
          </MemoryRouter>
        </ShortcutsProvider>
      </QueryClientProvider>
    )
  }

  // The operator has to be able to check the verdict, not just read it, so the
  // banner shows both sides of the comparison and which base was used.
  it("shows the evidence behind an inherited verdict", async () => {
    renderWithChecks({
      state: "failing",
      sha: "abc1234567",
      base_sha: "basepayload1234",
      short_sha: "abc1234",
      checked_at: null,
      checks_url: "https://github.com/acme/widgets/pull/1/checks",
      attribution: {
        verdict: "inherited",
        failing_names: ["rspec"],
        base_failing_names: ["rspec", "react-tests"],
        own_names: [],
        base_sha: "basesha1234"
      }
    })

    expect(await screen.findByText("Already failing on the base")).toBeInTheDocument()
    expect(screen.getByText("Head abc1234567")).toBeInTheDocument()
    expect(screen.getByText("PR base basepayload1")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "View GitHub checks." })).toHaveAttribute("href", "https://github.com/acme/widgets/pull/1/checks")
    expect(screen.getByText("rspec")).toBeInTheDocument()
    expect(screen.getByText("rspec, react-tests")).toBeInTheDocument()
    expect(screen.getByText("Compared against base basesha")).toBeInTheDocument()
  })

  it("offers a one-shot land-through action for inherited check blockers", async () => {
    renderWithChecks(
      {
        state: "failing",
        sha: "abc1234567",
        short_sha: "abc1234",
        checked_at: null,
        checks_url: null,
        attribution: {
          verdict: "inherited",
          failing_names: ["rspec"],
          base_failing_names: ["rspec"],
          own_names: [],
          base_sha: "basesha1234"
        }
      },
      {
        actions: { ...jobPayload().actions, can_override_inherited_pr_checks: true },
        landing_queue_entry: {
          position: 1,
          blocked_reason: { key: "pr_checks_failing_inherited", params: { slug: "JOB-1", checks: "rspec" } },
          waiting_for_jobs: [],
          override_path: "/api/v1/app/jobs/1/override_landing_blocker"
        }
      }
    )

    expect(await screen.findByRole("button", { name: "Land anyway once" })).toBeInTheDocument()
  })

  it("offers a PR/base check recheck action for failing checks", async () => {
    renderWithChecks(
      {
        state: "failing",
        sha: "abc1234567",
        short_sha: "abc1234",
        checked_at: null,
        checks_url: null,
        attribution: {
          verdict: "unknown",
          failing_names: ["rspec"],
          base_failing_names: [],
          own_names: ["rspec"],
          base_sha: null
        }
      },
      {
        actions: { ...jobPayload().actions, can_recheck_pr_checks: true }
      }
    )

    expect(await screen.findByRole("button", { name: "Recheck checks" })).toBeInTheDocument()
  })

  it("names a failure the job introduced as its own", async () => {
    renderWithChecks({
      state: "failing",
      sha: "abc1234567",
      short_sha: "abc1234",
      checked_at: null,
      checks_url: null,
      attribution: {
        verdict: "own",
        failing_names: ["mine"],
        base_failing_names: [],
        own_names: ["mine"],
        base_sha: null
      }
    })

    expect(await screen.findByText("Introduced by this job")).toBeInTheDocument()
  })

  // Jobs whose checks were cached before names were recorded must still render.
  it("renders without an attribution block when none is present", async () => {
    renderWithChecks({ state: "failing", sha: "abc1234567", short_sha: "abc1234", checked_at: null, checks_url: null })

    expect(await screen.findByText(/PR checks are failing/)).toBeInTheDocument()
    expect(screen.queryByText("Already failing on the base")).not.toBeInTheDocument()
    expect(screen.queryByText("Introduced by this job")).not.toBeInTheDocument()
  })
})
