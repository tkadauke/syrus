import { jsonResponse } from "@app/testSupport"
import { render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { afterEach, describe, expect, it, vi } from "vitest"
import CoverageSparkline from "./CoverageSparkline"

function renderSparkline(repositoryId = 42) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const view = () => (
    <QueryClientProvider client={queryClient}>
      <CoverageSparkline repository={{ id: repositoryId }} />
    </QueryClientProvider>
  )
  const result = render(view())
  async function waitForTrend(status: "success" | "error") {
    await waitFor(() =>
      expect(
        queryClient
          .getQueryCache()
          .getAll()
          .map((query) => query.state.status)
      ).toContain(status)
    )
    // Read the settled result even if React Query has batched its notification.
    result.rerender(view())
  }
  return { container: result.container, waitForTrend }
}

describe("CoverageSparkline", () => {
  afterEach(() => vi.restoreAllMocks())

  it("renders the sparkline when at least 2 data points with non-null lines_pct are present", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        repository_id: 42,
        days: 30,
        points: [
          { date: "2026-07-01", lines_pct: 80.0, branches_pct: 70.0, functions_pct: null, branch: "main" },
          { date: "2026-07-05", lines_pct: 85.5, branches_pct: 75.0, functions_pct: null, branch: "main" }
        ]
      })
    )

    renderSparkline()

    expect(await screen.findByRole("img", { name: /coverage trend/i })).toBeInTheDocument()
    expect(screen.getByText("85.5%")).toBeInTheDocument()
  })

  it("renders nothing when there is only one valid data point", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        repository_id: 42,
        days: 30,
        points: [{ date: "2026-07-05", lines_pct: 85.5, branches_pct: null, functions_pct: null, branch: "main" }]
      })
    )

    const { container, waitForTrend } = renderSparkline()

    await waitForTrend("success")
    expect(screen.queryByRole("img")).not.toBeInTheDocument()
    expect(container).toBeEmptyDOMElement()
  })

  it("renders nothing when there are no data points", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        repository_id: 42,
        days: 30,
        points: []
      })
    )

    const { container, waitForTrend } = renderSparkline()

    await waitForTrend("success")
    expect(screen.queryByRole("img")).not.toBeInTheDocument()
    expect(container).toBeEmptyDOMElement()
  })

  it("renders nothing while the request is pending", () => {
    vi.spyOn(window, "fetch").mockReturnValue(new Promise(() => {}))

    const { container } = renderSparkline()

    expect(screen.queryByRole("img")).not.toBeInTheDocument()
    expect(container).toBeEmptyDOMElement()
  })

  it("renders nothing when the request errors", async () => {
    vi.spyOn(window, "fetch").mockRejectedValue(new Error("network error"))

    const { container, waitForTrend } = renderSparkline()

    await waitForTrend("error")
    expect(screen.queryByRole("img")).not.toBeInTheDocument()
    expect(container).toBeEmptyDOMElement()
  })

  it("ignores points with null lines_pct when counting valid points", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        repository_id: 42,
        days: 30,
        points: [
          { date: "2026-07-01", lines_pct: null, branches_pct: null, functions_pct: null, branch: "main" },
          { date: "2026-07-05", lines_pct: 85.5, branches_pct: null, functions_pct: null, branch: "main" }
        ]
      })
    )

    const { container, waitForTrend } = renderSparkline()

    await waitForTrend("success")
    expect(screen.queryByRole("img")).not.toBeInTheDocument()
    expect(container).toBeEmptyDOMElement()
  })
})
