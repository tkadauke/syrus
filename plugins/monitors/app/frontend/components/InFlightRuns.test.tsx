import { jsonResponse } from "@app/testSupport"
import { act, screen, waitFor, within } from "@testing-library/react"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import type { InFlightPayload, InFlightRun } from "../api/monitors"
import { applyLiveRun, InFlightRuns, type TimedRun } from "./InFlightRuns"
import { fakeConsumer, inFlightRun, renderWithProviders } from "./testHelpers"

const cable = vi.hoisted(() => ({ consumer: null as unknown }))
vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => cable.consumer }))

function mockFetch(runs: InFlightRun[]) {
  vi.spyOn(window, "fetch").mockImplementation(((input: RequestInfo | URL) => {
    const url = String(input)
    if (url === "/api/v1/app/monitors/in_flight") return Promise.resolve(jsonResponse({ runs, server_time: "2026-01-01T00:00:21Z" } satisfies InFlightPayload))
    return Promise.reject(new Error(`Unexpected fetch: ${url}`))
  }) as typeof window.fetch)
}

describe("InFlightRuns", () => {
  let subscriptions: ReturnType<typeof fakeConsumer>["subscriptions"]

  beforeEach(() => {
    const fake = fakeConsumer()
    cable.consumer = fake.consumer
    subscriptions = fake.subscriptions
    vi.useFakeTimers({ toFake: ["Date", "setInterval", "clearInterval"] })
    vi.setSystemTime(new Date("2026-01-01T00:00:21Z"))
  })
  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it("shows the step each run is on and its elapsed time against the deadline", async () => {
    mockFetch([inFlightRun()])
    renderWithProviders(<InFlightRuns />)

    const row = await screen.findByTestId("in-flight-run-21")
    expect(within(row).getByRole("link", { name: "checkout" })).toHaveAttribute("href", "/monitors/runs/21")
    expect(within(row).getByText("Step 2 of 3: pay")).toBeInTheDocument()
    expect(within(row).getByText("Running")).toBeInTheDocument()
    expect(within(row).getByText("20 s of 1 m 0 s")).toBeInTheDocument()
    expect(within(row).getByRole("progressbar")).toHaveAttribute("aria-valuenow", "20")
    expect(screen.getByText("1 run executing now")).toBeInTheDocument()
  })

  it("ticks the elapsed time every second and flags a run past its deadline", async () => {
    mockFetch([inFlightRun({ deadline_seconds: 25 })])
    renderWithProviders(<InFlightRuns />)
    const row = await screen.findByTestId("in-flight-run-21")
    expect(within(row).getByText("20 s of 25 s")).toBeInTheDocument()

    act(() => {
      vi.advanceTimersByTime(6000)
    })

    expect(within(row).getByText("26 s of 25 s")).toBeInTheDocument()
    expect(within(row).getByRole("progressbar")).toHaveAttribute("aria-valuenow", "25")
  })

  it("says so when nothing is running", async () => {
    mockFetch([])
    renderWithProviders(<InFlightRuns />)

    expect(await screen.findByText("No monitor is running right now.")).toBeInTheDocument()
  })

  it("moves a run to its next step when the channel reports progress", async () => {
    mockFetch([inFlightRun()])
    renderWithProviders(<InFlightRuns />)
    await screen.findByTestId("in-flight-run-21")
    expect(subscriptions).toHaveLength(1)
    expect(subscriptions[0].params).toEqual({ channel: "MonitorsChannel" })

    act(() => {
      subscriptions[0].received({ type: "run", run: inFlightRun({ current_step: { id: "receipt", type: "http", number: 3 }, steps_done: 2 }) })
    })

    expect(await screen.findByText("Step 3 of 3: receipt")).toBeInTheDocument()
    expect(screen.queryByText("Step 2 of 3: pay")).not.toBeInTheDocument()
  })

  it("adds a newly started run and drops one that ended", async () => {
    mockFetch([inFlightRun()])
    renderWithProviders(<InFlightRuns />)
    await screen.findByTestId("in-flight-run-21")

    act(() => {
      subscriptions[0].received({
        type: "run",
        run: inFlightRun({ id: 22, state: "queued", monitor: { id: 2, name: "login" }, current_step: null, steps_done: 0 })
      })
    })
    expect(await screen.findByTestId("in-flight-run-22")).toBeInTheDocument()
    expect(screen.getByText("Waiting for a runner")).toBeInTheDocument()

    act(() => {
      subscriptions[0].received({ type: "run", run: inFlightRun({ state: "passed", current_step: null }) })
    })
    await waitFor(() => expect(screen.queryByTestId("in-flight-run-21")).not.toBeInTheDocument())
    expect(screen.getByTestId("in-flight-run-22")).toBeInTheDocument()
  })

  it("unsubscribes when it unmounts", async () => {
    mockFetch([])
    const view = renderWithProviders(<InFlightRuns />)
    await screen.findByText("No monitor is running right now.")

    view.unmount()

    expect(subscriptions[0].unsubscribed).toBe(true)
  })
})

describe("applyLiveRun", () => {
  const timed = (run: InFlightRun): TimedRun => ({ ...run, received_at: 0 })

  it("keeps runs ordered and replaces a run instead of duplicating it", () => {
    const first = applyLiveRun(undefined, timed(inFlightRun({ id: 5 })))
    const second = applyLiveRun(first, timed(inFlightRun({ id: 3 })))
    const replaced = applyLiveRun(second, timed(inFlightRun({ id: 5, steps_done: 2 })))

    expect(replaced.runs.map((run) => run.id)).toEqual([3, 5])
    expect(replaced.runs.find((run) => run.id === 5)?.steps_done).toBe(2)
  })
})
