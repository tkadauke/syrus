import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { render, screen, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { monitorRow, monitorsPayload } from "../monitorsFixtures"
import { MonitorsList, listSearch } from "./MonitorsList"

function renderList(path = "/monitors") {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[path]}>
        <MonitorsList />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function mockMonitors(payload: ReturnType<typeof monitorsPayload>) {
  return vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(payload)))
}

afterEach(() => vi.restoreAllMocks())

describe("MonitorsList", () => {
  it("shows the flake count of a monitor that has flaked", async () => {
    mockMonitors(monitorsPayload({ monitors: [monitorRow({ state: "flaky", flake_count: 3 }), monitorRow({ id: 2, name: "login" })], total: 2 }))

    renderList()

    const rows = within(await screen.findByRole("table", { name: "Monitors" }))
      .getAllByRole("row")
      .slice(1)
    expect(within(rows[0]).getByText("Flaky")).toBeInTheDocument()
    expect(within(rows[0]).getByText("3 flakes")).toBeInTheDocument()
    expect(within(rows[1]).queryByText(/flake/)).toBeNull()
  })

  it("shows each monitor's state, last run, 30-day pass rate and duration sparkline", async () => {
    mockMonitors(
      monitorsPayload({
        monitors: [
          monitorRow(),
          monitorRow({
            id: 2,
            name: "login",
            state: "failing",
            pass_rate: 0.5,
            decided_runs: 2,
            last_run: { id: 12, state: "failed", trigger: "schedule", started_at: null, finished_at: null, duration_ms: null },
            durations_ms: []
          }),
          monitorRow({ id: 3, name: "search", state: "flaky" }),
          monitorRow({
            id: 4,
            name: "billing",
            state: "disabled",
            enabled: false,
            disabled_reason: "maintenance window",
            last_run: null,
            pass_rate: null,
            durations_ms: []
          })
        ],
        total: 4
      })
    )

    renderList()

    const table = await screen.findByRole("table", { name: "Monitors" })
    expect(table).toHaveClass("block", "sm:table")
    expect(table.parentElement).toHaveClass("overflow-visible", "sm:overflow-x-auto")
    const rows = within(table).getAllByRole("row").slice(1)
    expect(rows).toHaveLength(4)

    const [passing, failing, flaky, disabled] = rows
    expect(within(passing).getByText("30-day pass rate")).toHaveClass("sm:hidden")
    expect(within(passing).getByText("Duration")).toHaveClass("sm:hidden")
    expect(within(passing).getByText("checkout")).toBeInTheDocument()
    expect(within(passing).getByText("staging · every 5 min")).toBeInTheDocument()
    expect(within(passing).getByText("Passing")).toBeInTheDocument()
    expect(within(passing).getByText("97.5%")).toHaveAttribute("title", "40 runs in 30 days")
    expect(within(passing).getByRole("img", { name: "Duration of the last 4 runs of checkout" })).toBeInTheDocument()
<<<<<<< HEAD
    expect(within(passing).getByRole("link", { name: "checkout" })).toHaveAttribute("href", "/monitors/1")
    expect(within(passing).getAllByRole("link")[1]).toHaveAttribute("href", "/monitors/runs/11")
=======
    expect(within(passing).getByRole("link", { name: "checkout" })).toHaveAttribute("href", "/admin/monitors/1")
    expect(within(passing).getAllByRole("link")[1]).toHaveAttribute("href", "/admin/monitors/runs/11")
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)

    expect(within(failing).getByText("Failing")).toBeInTheDocument()
    expect(within(failing).getByText("50%")).toBeInTheDocument()
    expect(within(failing).queryByRole("img")).not.toBeInTheDocument()

    expect(within(flaky).getByText("Flaky")).toBeInTheDocument()

    expect(within(disabled).getByText("Disabled")).toBeInTheDocument()
    expect(within(disabled).getByText("maintenance window")).toBeInTheDocument()
    expect(within(disabled).getByText("Never run")).toBeInTheDocument()
    expect(within(disabled).getAllByText("—").length).toBeGreaterThan(0)
  })

  it("shows the filter bar with the state and name chips", async () => {
    mockMonitors(monitorsPayload())

    renderList()

    expect(await screen.findByRole("table", { name: "Monitors" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: /filter/i })).toBeInTheDocument()
  })

  it("sends the filter query to the API but never the page's tab parameter", async () => {
    const fetchMock = mockMonitors(monitorsPayload())

    renderList("/monitors?tab=monitors&q=abc")

    await screen.findByRole("table", { name: "Monitors" })
    expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/monitors?q=abc", expect.anything())
    expect(listSearch("?tab=in_flight")).toBe("")
  })

  it("tells an empty instance from an empty filter result", async () => {
    mockMonitors(monitorsPayload({ monitors: [], total: 0 }))
    renderList()
    expect(await screen.findByText("No monitors yet.")).toBeInTheDocument()
    vi.restoreAllMocks()

    mockMonitors(monitorsPayload({ monitors: [], total: 3 }))
    renderList("/monitors?q=x")
    expect(await screen.findByText("No monitors match this filter.")).toBeInTheDocument()
  })

  it("reports a load failure", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ error: { code: "boom", message: "boom" } }, 500)))

    renderList()

    expect(await screen.findByText("Unable to load monitors.")).toBeInTheDocument()
  })
})
