import { jsonResponse } from "../testSupport"
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { applyAppEvent } from "../lib/appEvents"
import { resetEntityStoreForTest, upsertEntity } from "../lib/entityStore"
import { JobCompactCard, JobPreviewCard, JobPreviewSkeleton } from "./JobPreviewCard"

function client() {
  return new QueryClient({ defaultOptions: { queries: { retry: false } } })
}

function renderCard(id: number) {
  const queryClient = client()
  render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter>
        <JobPreviewCard id={id} />
      </MemoryRouter>
    </QueryClientProvider>
  )
  return queryClient
}

describe("JobPreviewCard", () => {
  afterEach(() => {
    resetEntityStoreForTest()
    vi.restoreAllMocks()
  })

  it("shows skeleton while data is loading", () => {
    vi.spyOn(window, "fetch").mockReturnValue(new Promise(() => {}))
    renderCard(42)
    expect(document.querySelector(".animate-pulse")).toBeInTheDocument()
  })

  it("renders slug label, state badge, and title after load", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 42, state: "open", issue_title: "Add dark mode", issue_body: "The app needs a dark mode." }
      })
    )
    renderCard(42)
    await waitFor(() => expect(screen.getByText("Add dark mode")).toBeInTheDocument())
    expect(screen.getByRole("button", { name: "Copy JOB-42 to clipboard" })).toBeInTheDocument()
    expect(screen.getByText("Unknown")).toBeInTheDocument()
  })

  it("renders from the normalized entity store without refetching when preview fields are already known", () => {
    const fetchSpy = vi.spyOn(window, "fetch")
    upsertEntity({
      kind: "jobs",
      id: 42,
      fields: {
        id: 42,
        state: "open",
        work_status: { state: "open", effective_state: "repairing", outcome: null },
        issue_title: "Already loaded",
        issue_body: "Loaded from the job detail route.",
        title_pending: false,
        start_blocked_reason: null,
        start_blocked_count: null,
        start_blocked_details: null,
        start_blocked_next_check_at: null,
        start_blocked_at: null,
        updated_at: "2026-09-01T00:00:00Z"
      },
      completeness: "detail",
      source: "test"
    })

    const queryClient = renderCard(42)
    expect(queryClient.getQueryData(["jobs", "42"])).toMatchObject({ job: { work_status: { effective_state: "repairing" } } })

    expect(screen.getByText("Repairing")).toBeInTheDocument()
    expect(screen.getByText("Already loaded")).toBeInTheDocument()
    expect(screen.getByText("Loaded from the job detail route.")).toBeInTheDocument()
    expect(fetchSpy).not.toHaveBeenCalled()
  })

  it("keeps an incomplete closed preview neutral, then responds to outcome-only and reason-only corrections", async () => {
    const fields = {
      id: 42,
      state: "closed",
      issue_title: "Release",
      title_pending: false,
      issue_body: "",
      start_blocked_reason: null,
      start_blocked_count: null,
      start_blocked_details: null,
      start_blocked_next_check_at: null,
      start_blocked_at: null
    }
    upsertEntity({ kind: "jobs", id: 42, fields })
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { ...fields, closure_reason: "pr_merged", work_status: { state: "closed", effective_state: "merged", outcome: "merged" } }
      })
    )
    renderCard(42)
    expect(screen.getByText("Closed").closest("[data-work-tone]")).toHaveAttribute("data-work-tone", "neutral")
    expect(await screen.findByText("Merged")).toBeInTheDocument()
    act(() => {
      upsertEntity({ kind: "jobs", id: 42, fields: { closure_reason: null } })
    })
    expect(screen.getByText("Closed")).toBeInTheDocument()
    act(() => {
      upsertEntity({ kind: "jobs", id: 42, fields: { work_status: { state: "closed", effective_state: "merged", outcome: "merged" } } })
    })
    expect(screen.getByText("Merged")).toBeInTheDocument()
  })

  it("refetches from a job event after the preview fields are already loaded", async () => {
    const fetchSpy = vi.spyOn(window, "fetch")
    fetchSpy.mockResolvedValueOnce(
      jsonResponse({
        job: {
          id: 42,
          entity_revision: 1,
          state: "queued",
          issue_title: "Initial title",
          issue_body: "Loaded once.",
          title_pending: false,
          start_blocked_reason: null,
          start_blocked_count: null,
          start_blocked_details: null,
          start_blocked_next_check_at: null,
          start_blocked_at: null
        }
      })
    )
    fetchSpy.mockResolvedValueOnce(
      jsonResponse({
        job: {
          id: 42,
          entity_revision: 2,
          state: "running",
          issue_title: "Updated title",
          issue_body: "Loaded once.",
          title_pending: false,
          start_blocked_reason: null,
          start_blocked_count: null,
          start_blocked_details: null,
          start_blocked_next_check_at: null,
          start_blocked_at: null
        }
      })
    )
    const queryClient = renderCard(42)
    await waitFor(() => expect(screen.getByText("Queued")).toBeInTheDocument())

    applyAppEvent(queryClient, {
      type: "job.updated",
      resource: "job",
      id: 42,
      revision: 2
    })

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledTimes(2))
    await waitFor(() => expect(screen.getByText("Running")).toBeInTheDocument())
    expect(screen.getByText("Updated title")).toBeInTheDocument()
  })

  it("shows detailed start-block context in the queued-job pill tooltip", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: {
          id: 42,
          state: "queued",
          issue_title: "Add stack support",
          issue_body: "",
          start_blocked_reason: "stack_fan_in_base_unavailable",
          start_blocked_details: {
            message: "multiple dependency branches are ready",
            dependencies: [{ slug: "JOB-874" }, { slug: "JOB-875" }]
          }
        }
      })
    )
    renderCard(42)

    await waitFor(() => expect(screen.getByText("Fan-in base unavailable")).toBeInTheDocument())
    expect(screen.getByText("Fan-in base unavailable").closest("[data-status-pill]")).toHaveAttribute(
      "title",
      expect.stringContaining("Dependencies: JOB-874, JOB-875")
    )
  })

  it("renders the authoritative dependency reason for a queued job", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: {
          id: 42,
          state: "queued",
          issue_title: "Wait for its parent",
          issue_body: "",
          start_blocked_reason: "stack_dependencies_not_ready"
        }
      })
    )
    renderCard(42)

    await waitFor(() => expect(screen.getByText("Waiting on dependency")).toBeInTheDocument())
    expect(screen.queryByText("Main branch broken")).not.toBeInTheDocument()
  })

  it("renders the issue body", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 1, state: "open", issue_title: "T", issue_body: "Some description here." }
      })
    )
    renderCard(1)
    await waitFor(() => expect(screen.getByText("Some description here.")).toBeInTheDocument())
  })

  it("clamps a long issue body to 6 lines instead of char-slicing it", async () => {
    const longBody = "a".repeat(600)
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 1, state: "open", issue_title: "T", issue_body: longBody }
      })
    )
    renderCard(1)
    await waitFor(() => expect(screen.getByText(longBody)).toBeInTheDocument())
    expect(screen.getByText(longBody).className).toContain("line-clamp-6")
    expect(screen.queryByText(/…$/)).not.toBeInTheDocument()
  })

  it("renders bold, italic, and inline code in the body preview", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 1, state: "open", issue_title: "T", issue_body: "Some **bold**, *italic*, and `code` text." }
      })
    )
    renderCard(1)
    await waitFor(() => expect(screen.getByText("bold", { selector: "strong" })).toBeInTheDocument())
    expect(screen.getByText("italic", { selector: "em" })).toBeInTheDocument()
    expect(screen.getByText("code", { selector: "code" })).toBeInTheDocument()
  })

  it("renders a See More link pointing to the job detail page", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 42, state: "implemented", issue_title: "T", issue_body: "" }
      })
    )
    renderCard(42)
    await waitFor(() => expect(screen.getByRole("link", { name: "See more" })).toBeInTheDocument())
    expect(screen.getByRole("link", { name: "See more" })).toHaveAttribute("href", "/jobs/42")
  })

  it("shows generating title text when issue_title is null and title_pending is true", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 5, state: "running", issue_title: null, title_pending: true, issue_body: null }
      })
    )
    renderCard(5)
    await waitFor(() => expect(screen.getByText("Generating title…")).toBeInTheDocument())
  })

  it("renders the title as a link to the job detail page", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 42, state: "open", issue_title: "Add dark mode", issue_body: "" }
      })
    )
    renderCard(42)
    await waitFor(() => expect(screen.getByRole("link", { name: "Add dark mode" })).toBeInTheDocument())
    expect(screen.getByRole("link", { name: "Add dark mode" })).toHaveAttribute("href", "/jobs/42")
  })

  it("renders markdown headings without raw ## syntax", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 1, state: "open", issue_title: "T", issue_body: "## Problem\nNeeds fixing." }
      })
    )
    renderCard(1)
    await waitFor(() => expect(screen.getByText("Problem")).toBeInTheDocument())
    expect(screen.queryByText(/## Problem/)).not.toBeInTheDocument()
  })

  it("does not render img elements from the body", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 1, state: "open", issue_title: "T", issue_body: '<img src="https://example.com/logo.png" alt="logo">' }
      })
    )
    renderCard(1)
    await waitFor(() => expect(screen.getByRole("link", { name: "See more" })).toBeInTheDocument())
    expect(document.querySelector("img")).not.toBeInTheDocument()
  })

  it("compact: applies line-clamp-1 to title and hides body and see-more link", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 42, state: "open", issue_title: "Add dark mode", issue_body: "The app needs a dark mode." }
      })
    )
    render(
      <QueryClientProvider client={client()}>
        <MemoryRouter>
          <JobPreviewCard compact id={42} />
        </MemoryRouter>
      </QueryClientProvider>
    )
    await waitFor(() => expect(screen.getByText("Add dark mode")).toBeInTheDocument())
    const titleLink = screen.getByRole("link", { name: "Add dark mode" })
    expect(titleLink.className).toContain("line-clamp-1")
    expect(screen.queryByText("The app needs a dark mode.")).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "See more" })).not.toBeInTheDocument()
  })

  it("compact: still shows slug and state badge", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 42, state: "landing", issue_title: "Add dark mode", issue_body: "" }
      })
    )
    render(
      <QueryClientProvider client={client()}>
        <MemoryRouter>
          <JobPreviewCard compact id={42} />
        </MemoryRouter>
      </QueryClientProvider>
    )
    await waitFor(() => expect(screen.getByRole("button", { name: "Copy JOB-42 to clipboard" })).toBeInTheDocument())
    expect(screen.getByText("Landing").closest(".shadow-lg")).toHaveClass("w-40")
    expect(document.querySelector("[data-work-motion=dock]")).toBeInTheDocument()
  })

  it("renders deployment stage pipeline when deployment_stages are present", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 42, state: "merged", issue_title: "T", issue_body: "" },
        deployment_stages: [
          { name: "staging", label: "On Staging", reached: true, reached_at: "2026-01-01T10:00:00Z", tag_sha: "abc123" },
          { name: "production", label: "In Production", reached: false, reached_at: null, tag_sha: null }
        ]
      })
    )
    renderCard(42)
    await waitFor(() => expect(screen.getByTestId("deployment-stage-pipeline")).toBeInTheDocument())
    expect(screen.getByText("On Staging")).toBeInTheDocument()
    expect(screen.getByText("In Production")).toBeInTheDocument()
  })

  it("does not render deployment stage pipeline when deployment_stages is absent", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 42, state: "open", issue_title: "T", issue_body: "" }
      })
    )
    renderCard(42)
    await waitFor(() => expect(screen.getByText("T")).toBeInTheDocument())
    expect(screen.queryByTestId("deployment-stage-pipeline")).not.toBeInTheDocument()
  })

  it("renders deployment stage pipeline after the title, not before the slug/badge row", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 42, state: "merged", issue_title: "My job", issue_body: "" },
        deployment_stages: [{ name: "staging", label: "On Staging", reached: true, reached_at: "2026-01-01T10:00:00Z", tag_sha: "abc123" }]
      })
    )
    renderCard(42)
    await waitFor(() => expect(screen.getByTestId("deployment-stage-pipeline")).toBeInTheDocument())
    const cardRoot = screen.getByTestId("deployment-stage-pipeline").closest(".shadow-lg")!
    const children = Array.from(cardRoot.children)
    const slugRow = children.findIndex((el) => el.querySelector("[aria-label='Copy JOB-42 to clipboard']"))
    const titleLink = children.findIndex((el) => el.matches("a") && el.textContent === "My job")
    const pipeline = children.findIndex((el) => el.querySelector("[data-testid='deployment-stage-pipeline']"))
    expect(slugRow).toBeLessThan(titleLink)
    expect(titleLink).toBeLessThan(pipeline)
  })

  it("compact: does not render deployment stage pipeline even when deployment_stages are present", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        job: { id: 42, state: "merged", issue_title: "T", issue_body: "" },
        deployment_stages: [{ name: "staging", label: "On Staging", reached: true, reached_at: "2026-01-01T10:00:00Z", tag_sha: null }]
      })
    )
    render(
      <QueryClientProvider client={client()}>
        <MemoryRouter>
          <JobPreviewCard compact id={42} />
        </MemoryRouter>
      </QueryClientProvider>
    )
    await waitFor(() => expect(screen.getByText("T")).toBeInTheDocument())
    expect(screen.queryByTestId("deployment-stage-pipeline")).not.toBeInTheDocument()
  })
})

describe("JobPreviewSkeleton", () => {
  it("renders a pulsing placeholder", () => {
    render(<JobPreviewSkeleton />)
    expect(document.querySelector(".animate-pulse")).toBeInTheDocument()
  })
})

describe("JobCompactCard", () => {
  it("extracts the job identifier and title from the backend label format", () => {
    // Backend emits "EPIC-N / source title"
    render(<JobCompactCard label="EPIC-2 / #123 Fix login bug" state="open" />)
    expect(screen.getByText("#123")).toBeInTheDocument()
    expect(screen.getByText("Fix login bug")).toBeInTheDocument()
  })

  it("handles epicless job labels with No Epic prefix", () => {
    render(<JobCompactCard epicId={null} label="No Epic / JOB-42 Dark mode" state="open" />)
    expect(screen.getByText("JOB-42")).toBeInTheDocument()
    expect(screen.getByText("Dark mode")).toBeInTheDocument()
  })

  it("handles labels with no slash separator", () => {
    render(<JobCompactCard label="JOB-42 Some title" state="open" />)
    expect(screen.getByText("JOB-42")).toBeInTheDocument()
    expect(screen.getByText("Some title")).toBeInTheDocument()
  })

  it("renders the state pill", () => {
    render(<JobCompactCard label="EPIC-1 / #1 T" state="merged" />)
    expect(screen.getByText("Merged")).toBeInTheDocument()
  })

  it("applies focal ring styling when isFocal is true", () => {
    render(<JobCompactCard isFocal label="EPIC-1 / #1 T" state="open" />)
    expect(screen.getByTestId("job-compact-card").className).toContain("ring-2")
  })

  it("does not apply ring styling when isFocal is false", () => {
    render(<JobCompactCard label="EPIC-1 / #1 T" state="open" />)
    expect(screen.getByTestId("job-compact-card").className).not.toContain("ring-2")
  })

  it("applies gray left accent when epicId is null", () => {
    render(<JobCompactCard epicId={null} label="No Epic / JOB-1 T" state="open" />)
    expect(screen.getByTestId("job-compact-card").className).toContain("border-l-4")
  })

  it("does not apply left accent when epicId is set", () => {
    render(<JobCompactCard epicId={7} label="EPIC-7 / #1 T" state="open" />)
    expect(screen.getByTestId("job-compact-card").className).not.toContain("border-l-4")
  })

  it("calls onClick when the card is clicked", () => {
    const onClick = vi.fn()
    render(<JobCompactCard label="EPIC-1 / #1 T" onClick={onClick} state="open" />)
    fireEvent.click(screen.getByTestId("job-compact-card"))
    expect(onClick).toHaveBeenCalledOnce()
  })

  it("calls onClick when Enter is pressed on the card", () => {
    const onClick = vi.fn()
    render(<JobCompactCard label="EPIC-1 / #1 T" onClick={onClick} state="open" />)
    fireEvent.keyDown(screen.getByRole("link", { name: "EPIC-1 / #1 T" }), { key: "Enter" })
    expect(onClick).toHaveBeenCalledOnce()
  })

  it("omits title paragraph when the job source has no following text", () => {
    render(<JobCompactCard label="No Epic / JOB-99" state="open" />)
    expect(screen.getByText("JOB-99")).toBeInTheDocument()
    expect(screen.queryByRole("paragraph")).not.toBeInTheDocument()
  })
})
