import { jsonResponse } from "../testSupport"
import { act, render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { resetEntityStoreForTest, upsertEntity } from "../lib/entityStore"
import { JobPreviewCard } from "./JobPreviewCard"
import { PrPreviewCard, PrPreviewSkeleton } from "./PrPreviewCard"

function client() {
  return new QueryClient({ defaultOptions: { queries: { retry: false } } })
}

function jobPayload(overrides: Record<string, unknown> = {}) {
  return {
    job: {
      id: 42,
      state: "implemented",
      issue_title: "Add dark mode",
      issue_body: "",
      pr_mergeable: true,
      pr_mergeable_checked_at: null,
      ...overrides
    }
  }
}

function renderCard(prUrl = "https://github.com/owner/repo/pull/99") {
  render(
    <QueryClientProvider client={client()}>
      <MemoryRouter>
        <PrPreviewCard jobId={42} prNumber={99} prUrl={prUrl} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("PrPreviewCard", () => {
  afterEach(() => {
    resetEntityStoreForTest()
    vi.restoreAllMocks()
  })

  it("shows skeleton while data is loading", () => {
    vi.spyOn(window, "fetch").mockReturnValue(new Promise(() => {}))
    renderCard()
    expect(document.querySelector(".animate-pulse")).toBeInTheDocument()
  })

  it("renders PR number slug, state pill, job title, and mergeability chip when data loads", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(jobPayload()))
    renderCard()
    await waitFor(() => expect(screen.getByText("Add dark mode")).toBeInTheDocument())
    expect(screen.getByRole("button", { name: "Copy PR #99 to clipboard" })).toBeInTheDocument()
    expect(screen.getByText("Awaiting review")).toBeInTheDocument()
    expect(screen.getByText("mergeable")).toBeInTheDocument()
  })

  it.each([
    { fields: {}, fetches: 1 },
    { fields: { pr_mergeable: null }, fetches: 1 },
    { fields: { pr_mergeable_checked_at: null }, fetches: 1 },
    { fields: { pr_mergeable: null, pr_mergeable_checked_at: null }, fetches: 0 }
  ])("checks PR field completeness after a Job hover seeded the cache with $fields", async ({ fields, fetches }) => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(jobPayload()))
    upsertEntity({
      kind: "jobs",
      id: 42,
      fields: {
        ...jobPayload({ pr_mergeable: undefined, pr_mergeable_checked_at: undefined }).job,
        work_status: { state: "implemented", effective_state: "implemented", outcome: null },
        title_pending: false,
        start_blocked_reason: null,
        start_blocked_count: null,
        start_blocked_details: null,
        start_blocked_next_check_at: null,
        start_blocked_at: null,
        ...fields
      }
    })
    const queryClient = client()
    const { rerender } = render(<JobPreviewCard id={42} />, {
      wrapper: ({ children }) => (
        <QueryClientProvider client={queryClient}>
          <MemoryRouter>{children}</MemoryRouter>
        </QueryClientProvider>
      )
    })
    expect(screen.getByText("Add dark mode")).toBeInTheDocument()
    expect(fetchSpy).not.toHaveBeenCalled()
    rerender(<PrPreviewCard jobId={42} prNumber={99} prUrl="https://github.com/owner/repo/pull/99" />)
    expect(await screen.findByText(fetches ? "mergeable" : "unknown")).toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalledTimes(fetches)
  })

  it("shows the linked Job outcome separately from PR mergeability", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        jobPayload({
          state: "closed",
          work_status: { state: "closed", effective_state: "merged", outcome: "merged" }
        })
      )
    )
    renderCard()
    expect(await screen.findByText("Merged")).toBeInTheDocument()
    act(() => {
      upsertEntity({ kind: "jobs", id: 42, fields: { work_status: { state: "closed", effective_state: "closed", outcome: "neutral" } } })
    })
    expect(screen.getByText("Closed")).toBeInTheDocument()
    expect(screen.getByText("mergeable")).toBeInTheDocument()
  })

  it("renders an external link to the PR URL", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(jobPayload()))
    renderCard()
    await waitFor(() => expect(screen.getByRole("link", { name: "Open PR #99 on GitHub" })).toBeInTheDocument())
    expect(screen.getByRole("link", { name: "Open PR #99 on GitHub" })).toHaveAttribute("href", "https://github.com/owner/repo/pull/99")
  })

  it("renders the job title as a link to the job detail page", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(jobPayload()))
    renderCard()
    await waitFor(() => expect(screen.getByRole("link", { name: "Add dark mode" })).toBeInTheDocument())
    expect(screen.getByRole("link", { name: "Add dark mode" })).toHaveAttribute("href", "/jobs/42")
  })

  it("renders unmergeable pill when pr_mergeable is false", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(jobPayload({ pr_mergeable: false })))
    renderCard()
    await waitFor(() => expect(screen.getByText("unmergeable")).toBeInTheDocument())
  })

  it("does not render when prUrl is empty", () => {
    vi.spyOn(window, "fetch").mockReturnValue(new Promise(() => {}))
    renderCard("")
    expect(document.querySelector(".animate-pulse")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: /Copy PR #/ })).not.toBeInTheDocument()
  })
})

describe("PrPreviewSkeleton", () => {
  it("renders a pulsing placeholder", () => {
    render(<PrPreviewSkeleton />)
    expect(document.querySelector(".animate-pulse")).toBeInTheDocument()
  })
})
