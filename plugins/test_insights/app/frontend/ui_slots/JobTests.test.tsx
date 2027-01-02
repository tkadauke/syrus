import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import i18n from "@app/i18n"
import { jsonResponse } from "@app/testSupport"
import JobTests from "./JobTests"

afterEach(async () => {
  vi.restoreAllMocks()
  await i18n.changeLanguage("en")
})

function payload(overrides: Record<string, unknown> = {}) {
  return {
    job_id: 42,
    workflow_id: 7,
    test_runs: [
      { id: 1, grader_name: "rspec", run_id: 9, total_count: 674, passed_count: 674, failed_count: 0, skipped_count: 0, error_count: 0, duration_ms: 1200 }
    ],
    suites: [
      {
        suite_name: "AlphaSpec",
        total_count: 75,
        passed_count: 75,
        failed_count: 0,
        skipped_count: 0,
        error_count: 0,
        visible_count: 50,
        test_cases: Array.from({ length: 50 }, (_, index) => ({
          id: index + 1,
          name: `case ${index + 1}`,
          suite_name: "AlphaSpec",
          file_path: "spec/alpha_spec.rb",
          status: "passed",
          duration_ms: 5,
          failure_message: null,
          failure_backtrace: null,
          output: null,
          flakiness_score: index === 0 ? 0.2 : null,
          flakiness_failed_count: index === 0 ? 1 : null,
          flakiness_total_count: index === 0 ? 5 : null,
          flakiness_run_statuses: index === 0 ? ["passed", "failed", "passed", "passed", "passed"] : null
        }))
      }
    ],
    available_suites: ["AlphaSpec", "OmegaSpec"],
    pagination: { page: 1, per_page: 50, filtered_total: 674, total_pages: 14 },
    filters: { search: null, statuses: [], suite: null },
    ...overrides
  }
}

function renderPanel(initialEntry = "/jobs/42?tab=tests") {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <MemoryRouter initialEntries={[initialEntry]}>
      <QueryClientProvider client={client}>
        <JobTests job={{ id: 42 }} />
      </QueryClientProvider>
    </MemoryRouter>
  )
}

describe("JobTests", () => {
  it("shows complete aggregates, a bounded page range, and partial-suite disclosure", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload()))
    renderPanel()
    expect(await screen.findByText("Showing 1–50 of 674 tests")).toBeInTheDocument()
    expect(screen.getByText("674 passed")).toBeInTheDocument()
    expect(screen.getByText("674 total")).toBeInTheDocument()
    expect(screen.getByText("50 on this page · 75 matching")).toBeInTheDocument()
    expect(screen.getByText("Partial page")).toBeInTheDocument()
    expect(screen.getAllByText(/^case /)).toHaveLength(50)
    const flakyBadge = screen.getByTitle("1 of 5 recent runs failed")
    expect(flakyBadge).toHaveTextContent("Flaky1/5")
    // The decorative dots have no accessible names. Keep the visual check until
    // the browser fixtures expose a Job Tests tab with a run history.
    expect(flakyBadge.querySelectorAll(".h-2.w-2")).toHaveLength(5)
    expect(screen.getByRole("link", { name: "Next" })).toBeInTheDocument()
    expect(screen.getByText("Previous")).toBeVisible()
    expect(screen.queryByRole("link", { name: "Previous" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Previous" })).not.toBeInTheDocument()
  })

  it("keeps pagination in the URL and fetches later pages", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const params = new URL(String(input), "http://test.host").searchParams
      const page = Number(params.get("page") ?? 1)
      return jsonResponse(payload({ pagination: { page, per_page: 50, filtered_total: 674, total_pages: 14 } }))
    })
    renderPanel("/jobs/42?tab=tests&page=2")
    expect(await screen.findByText("Showing 51–100 of 674 tests")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Previous" })).toHaveAttribute("href", "/jobs/42?tab=tests")
  })

  it("renders loading, error, and empty filtered states", async () => {
    let resolveRequest: ((value: Response) => void) | undefined
    vi.spyOn(window, "fetch").mockImplementation(
      () =>
        new Promise((resolve) => {
          resolveRequest = resolve
        })
    )
    const view = renderPanel()
    expect(screen.getByText("Loading...")).toBeInTheDocument()
    resolveRequest?.(
      jsonResponse(
        payload({
          suites: [],
          pagination: { page: 1, per_page: 50, filtered_total: 0, total_pages: 0 },
          filters: { search: "missing", statuses: [], suite: null }
        })
      )
    )
    expect(await screen.findByText("No tests match these filters.")).toBeInTheDocument()
    view.unmount()

    vi.spyOn(window, "fetch").mockRejectedValue(new Error("boom"))
    renderPanel()
    expect(await screen.findByText("Unable to load test results.")).toBeInTheDocument()
  })

  it("keeps controls responsive and exposes status and suite filters", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload()))
    renderPanel()
    await screen.findByText("Showing 1–50 of 674 tests")
    const addFilter = screen.getByRole("button", { name: /add filter/i })
    fireEvent.click(addFilter)
    expect(screen.getByText("Status")).toBeInTheDocument()
    expect(screen.getByText("Suite")).toBeInTheDocument()
    expect(addFilter.closest("div")?.parentElement?.className).toContain("min-w-0")
  })

  it("resets pagination when a filter changes", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const params = new URL(String(input), "http://test.host").searchParams
      if (params.get("status") === "passed" && (params.get("page") ?? "1") === "1") return jsonResponse(payload())
      return jsonResponse(payload({ pagination: { page: 2, per_page: 50, filtered_total: 674, total_pages: 14 } }))
    })
    renderPanel("/jobs/42?tab=tests&page=2")
    await screen.findByText("Showing 51–100 of 674 tests")

    fireEvent.click(screen.getByRole("button", { name: "+ Add filter" }))
    fireEvent.click(screen.getByRole("button", { name: "Status list" }))

    expect(await screen.findByText("Showing 1–50 of 674 tests")).toBeVisible()
  })
})

it("requires an explicit choice before switching away from a stale filtered revision", async () => {
  vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({}, 409))
  renderPanel("/jobs/42?tab=tests&status=failed&revision=old")
  expect(await screen.findByRole("link", { name: "View latest results" })).toHaveAttribute("href", "/jobs/42?tab=tests&status=failed")
})
