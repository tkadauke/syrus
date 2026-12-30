import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { MonitorRunEvent } from "../api/monitors"
import { inFlightPayload, monitorsPayload, runSummary } from "../monitorsFixtures"
import { MonitorsOverview } from "../routes/MonitorsOverview"

// The live channel: capture the subscription so a spec can push run updates.
const cable = vi.hoisted(() => {
  const state: { received: ((data: unknown) => void) | null; params: unknown; unsubscribed: boolean } = { received: null, params: null, unsubscribed: false }
  const create = vi.fn((params: unknown, callbacks: { received: (data: unknown) => void }) => {
    state.params = params
    state.received = callbacks.received
    state.unsubscribed = false
    return { unsubscribe: () => (state.unsubscribed = true), perform: vi.fn() }
  })
  return { state, create }
})

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: cable.create } }) }))

function renderOverview(path = "/monitors?tab=in_flight") {
  return render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[path]}>
        <MonitorsOverview />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function mockApi(runs = [runSummary()]) {
  vi.spyOn(window, "fetch").mockImplementation((input) => {
    const url = String(input)
    if (url.startsWith("/api/v1/app/monitors/in_flight")) return Promise.resolve(jsonResponse(inFlightPayload(runs)))
    return Promise.resolve(jsonResponse(monitorsPayload()))
  })
}

function push(event: MonitorRunEvent) {
  act(() => cable.state.received?.(event))
}

afterEach(() => {
  vi.useRealTimers()
  vi.restoreAllMocks()
  cable.state.received = null
})

describe("In flight", () => {
  // jsdom cannot measure breakpoints. Keep the responsive styles isolated from the data checks.
  it("uses a stacked layout with inline labels on small screens and a scrollable table on larger screens", async () => {
    mockApi()
    renderOverview()

    const table = await screen.findByRole("table", { name: "Runs in flight" })
    const row = within(table).getByRole("row", { name: /checkout/ })
    expect(table).toHaveClass("block", "sm:table")
    expect(table.closest(".overflow-visible")).toHaveClass("overflow-visible", "sm:overflow-x-auto")
    expect(within(row).getByText("Elapsed (run)")).toHaveClass("sm:hidden")
    expect(within(row).getByText("Elapsed (step)")).toHaveClass("sm:hidden")
    expect(within(row).getByText("Started")).toHaveClass("sm:hidden")
  })

  it("lists runs executing now with the current step and elapsed time against the deadline", async () => {
    mockApi()

    renderOverview()

    const table = await screen.findByRole("table", { name: "Runs in flight" })
    const row = within(table).getByRole("row", { name: /checkout/ })
    expect(within(row).getByRole("link", { name: "checkout" })).toHaveAttribute("href", "/monitors/runs/21")
    expect(within(row).getByText("Running")).toBeInTheDocument()
    expect(within(row).getByText("create_order")).toBeInTheDocument()
    expect(within(row).getByText("Step 2 of 3")).toBeInTheDocument()

    const runBar = within(row).getByRole("progressbar", { name: "Elapsed time of the run of checkout against its deadline" })
    expect(runBar).toHaveAttribute("aria-valuenow", "20000")
    expect(runBar).toHaveAttribute("aria-valuemax", "60000")
    expect(within(row).getByText("of 1 m 00 s")).toBeInTheDocument()
    const stepBar = within(row).getByRole("progressbar", { name: "Elapsed time of step create_order against its deadline" })
    expect(stepBar).toHaveAttribute("aria-valuenow", "5000")
    expect(stepBar).toHaveAttribute("aria-valuemax", "10000")
  })

  it("counts the runs on the tab and says so when nothing is running", async () => {
    mockApi([])
    const empty = renderOverview()
    expect(await screen.findByText("No runs are executing right now.")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: /In flight/ })).toHaveTextContent(/^In flight$/)
    empty.unmount()
    vi.restoreAllMocks()

    mockApi([runSummary(), runSummary({ id: 22, monitor: { id: 2, name: "login" } })])
    renderOverview()
    const tab = screen.getByRole("link", { name: /In flight/ })
    expect(await within(tab).findByText("2")).toBeInTheDocument()
  })

  it("visually separates the rounded count badge from the tab label", async () => {
    mockApi()
    renderOverview()

    const tab = screen.getByRole("link", { name: /In flight/ })
    expect(await within(tab).findByText("1")).toHaveClass("ml-2", "rounded-[var(--radius-control)]")
  })

  it("shows a queued run waiting for a worker", async () => {
    mockApi([runSummary({ state: "queued", started_at: null, elapsed_ms: null, current_step: null, completed_steps: 0 })])

    renderOverview()

    expect(await screen.findByText("Queued")).toBeInTheDocument()
    expect(screen.getByText("Waiting for a worker")).toBeInTheDocument()
  })

  it("counts the elapsed time up between updates", async () => {
    // Only the clock and interval are faked, so queries and findBy still settle.
    vi.useFakeTimers({ toFake: ["setInterval", "clearInterval", "Date"] })
    mockApi()
    renderOverview()
    const runBar = await screen.findByRole("progressbar", { name: /run of checkout/ })
    expect(runBar).toHaveAttribute("aria-valuenow", "20000")

    const elapsedMs = 3_000
    act(() => {
      vi.advanceTimersByTime(elapsedMs)
    })

    expect(screen.getByRole("progressbar", { name: /run of checkout/ }).getAttribute("aria-valuenow")).toBe(String(20_000 + elapsedMs))
  })

  it("marks a run that has outlived its deadline", async () => {
    mockApi([runSummary({ elapsed_ms: 75_000, deadline_ms: 60_000 })])

    renderOverview()

    const bar = await screen.findByRole("progressbar", { name: /run of checkout/ })
    expect(bar).toHaveAttribute("aria-valuenow", "60000")
    expect(screen.getByText("1 m 15 s")).toHaveClass("text-danger-text")
  })

  describe("live over Action Cable", () => {
    it("subscribes to the monitors channel while mounted and unsubscribes on leaving", async () => {
      mockApi()
      const view = renderOverview()
      await screen.findByRole("table", { name: "Runs in flight" })

      expect(cable.state.params).toMatchObject({ channel: "MonitorsChannel" })
      expect(cable.state.unsubscribed).toBe(false)
      view.unmount()
      expect(cable.state.unsubscribed).toBe(true)
    })

    it("moves the current step as each step result is recorded", async () => {
      mockApi()
      renderOverview()
      const table = await screen.findByRole("table", { name: "Runs in flight" })
      expect(within(table).getByText("create_order")).toBeInTheDocument()

      push({
        type: "run",
        run: runSummary({
          completed_steps: 2,
          elapsed_ms: 31_000,
          current_step: { step_id: "confirm_order", type: "http", phase: "steps", position: 2, elapsed_ms: 1_000, deadline_ms: 10_000 }
        })
      })

      expect(await within(table).findByText("confirm_order")).toBeInTheDocument()
      expect(within(table).queryByText("create_order")).not.toBeInTheDocument()
      expect(within(table).getByText("Step 3 of 3")).toBeInTheDocument()
    })

    it("adds a run that starts and drops a run that ends", async () => {
      mockApi()
      renderOverview()
      const table = await screen.findByRole("table", { name: "Runs in flight" })
      expect(
        within(table)
          .getAllByRole("link")
          .map((link) => link.textContent)
      ).toEqual(["checkout"])

      push({
        type: "run",
        run: runSummary({
          id: 22,
          monitor: { id: 2, name: "login" },
          state: "queued",
          started_at: null,
          elapsed_ms: null,
          current_step: null,
          completed_steps: 0
        })
      })
      expect(await within(table).findByRole("link", { name: "login" })).toBeInTheDocument()

      push({ type: "run", run: runSummary({ state: "passed", current_step: null, completed_steps: 3, finished_at: "2026-12-23T10:00:30Z" }) })
      await waitFor(() => expect(within(table).queryByRole("link", { name: "checkout" })).not.toBeInTheDocument())
      expect(within(table).getByRole("link", { name: "login" })).toBeInTheDocument()
    })

    it("ignores messages that are not run updates", async () => {
      mockApi()
      renderOverview()
      const table = await screen.findByRole("table", { name: "Runs in flight" })

      push({ type: "other" } as unknown as MonitorRunEvent)
      await act(async () => {})

      expect(
        within(table)
          .getAllByRole("link")
          .map((link) => link.textContent)
      ).toEqual(["checkout"])
    })
  })
})
