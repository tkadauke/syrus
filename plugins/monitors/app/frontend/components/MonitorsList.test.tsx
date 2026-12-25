import { jsonResponse } from "@app/testSupport"
import { screen, waitFor, within } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { MonitorsPayload } from "../api/monitors"
import { MonitorsList } from "./MonitorsList"
import { monitorRow, renderWithProviders, runSummary } from "./testHelpers"

function payload(overrides: Partial<MonitorsPayload> = {}): MonitorsPayload {
  return {
    monitors: [monitorRow()],
    filter: { and: [] },
    filter_schema: [
      { field: "name", label: "Name", bucket: "string", operators: ["contains", "equals"] },
      {
        field: "state",
        label: "State",
        bucket: "enum",
        operators: ["is", "is_one_of"],
        values: [
          { value: "passing", label: "Passing" },
          { value: "failing", label: "Failing" }
        ]
      }
    ],
    states: ["passing", "failing", "flaky", "disabled", "unknown"],
    pagination: { page: 1, per_page: 25, total: 1, total_pages: 1 },
    ...overrides
  }
}

function mockFetch(body: MonitorsPayload) {
  const calls: string[] = []
  vi.spyOn(window, "fetch").mockImplementation(((input: RequestInfo | URL) => {
    const url = String(input)
    calls.push(url)
    if (url.startsWith("/api/v1/app/monitors")) return Promise.resolve(jsonResponse(body))
    if (url.startsWith("/api/v1/app/filters/suggestions")) return Promise.resolve(jsonResponse({ suggestions: [] }))
    return Promise.reject(new Error(`Unexpected fetch: ${url}`))
  }) as typeof window.fetch)
  return calls
}

describe("MonitorsList", () => {
  afterEach(() => vi.restoreAllMocks())

  it("shows each monitor's state, last run, 30-day pass rate and duration sparkline", async () => {
    mockFetch(payload())
    renderWithProviders(<MonitorsList />)

    const row = await screen.findByTestId("monitor-row-1")
    expect(within(row).getByText("checkout")).toBeInTheDocument()
    expect(within(row).getByText("staging · every 5 min")).toBeInTheDocument()
    expect(within(row).getByText("Passing")).toBeInTheDocument()
    expect(within(row).getByText("Passed")).toBeInTheDocument()
    expect(within(row).getByRole("link", { name: /Passed/ })).toHaveAttribute("href", "/monitors/runs/7")
    expect(within(row).getByText("98%")).toHaveAttribute("title", "40 runs in the last 30 days")
    expect(within(row).getByTestId("duration-sparkline")).toHaveAttribute("aria-label", "Durations of the last 3 runs, latest 1.0 s")
  })

  it("labels failing, flaky, disabled and not-yet-run monitors", async () => {
    mockFetch(
      payload({
        monitors: [
          monitorRow({ id: 1, name: "a", state: "failing", last_run: runSummary({ id: 11, state: "failed" }) }),
          monitorRow({ id: 2, name: "b", state: "flaky" }),
          monitorRow({ id: 3, name: "c", state: "disabled", enabled: false, disabled_reason: "maintenance window" }),
          monitorRow({ id: 4, name: "d", state: "unknown", last_run: null, pass_rate_30d: null, runs_30d: 0, durations_ms: [] })
        ]
      })
    )
    renderWithProviders(<MonitorsList />)

    expect(within(await screen.findByTestId("monitor-row-1")).getByText("Failing")).toBeInTheDocument()
    expect(within(screen.getByTestId("monitor-row-2")).getByText("Flaky")).toBeInTheDocument()
    const disabled = screen.getByTestId("monitor-row-3")
    expect(within(disabled).getByText("Disabled")).toBeInTheDocument()
    expect(within(disabled).getByText("maintenance window")).toBeInTheDocument()
    const unknown = screen.getByTestId("monitor-row-4")
    expect(within(unknown).getByText("No result yet")).toBeInTheDocument()
    expect(within(unknown).getByText("Never run")).toBeInTheDocument()
    expect(within(unknown).queryByTestId("duration-sparkline")).not.toBeInTheDocument()
  })

  it("renders the shared filter bar from the schema and sends the filter in the query", async () => {
    const calls = mockFetch(payload())
    const tree = { and: [{ field: "state", op: "is", value: "failing" }] }
    const q = btoa(JSON.stringify(tree)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
    renderWithProviders(<MonitorsList />, { path: `/monitors?q=${q}` })

    await screen.findByTestId("monitor-row-1")
    await waitFor(() => expect(calls.some((url) => url.includes(`q=${q}`))).toBe(true))
    expect(screen.getByRole("button", { name: /add filter/i })).toBeInTheDocument()
  })

  it("says so when nothing matches", async () => {
    mockFetch(payload({ monitors: [], pagination: { page: 1, per_page: 25, total: 0, total_pages: 0 } }))
    renderWithProviders(<MonitorsList />)

    expect(await screen.findByText("No monitors match this filter.")).toBeInTheDocument()
  })

  it("pages through the list", async () => {
    mockFetch(payload({ pagination: { page: 1, per_page: 1, total: 2, total_pages: 2 } }))
    renderWithProviders(<MonitorsList />)

    expect(await screen.findByText("Page 1 of 2")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Next" })).toHaveAttribute("href", "/monitors?page=2")
    expect(screen.queryByRole("link", { name: "Previous" })).not.toBeInTheDocument()
  })

  it("shows the error when the list cannot be loaded", async () => {
    vi.spyOn(window, "fetch").mockImplementation((() =>
      Promise.resolve(jsonResponse({ error: { code: "boom", message: "Broken" } }, 500))) as typeof window.fetch)
    renderWithProviders(<MonitorsList />)

    expect(await screen.findByText(/Unable to load monitors/)).toBeInTheDocument()
  })
})
