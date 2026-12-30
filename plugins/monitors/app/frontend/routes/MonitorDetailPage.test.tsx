import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { diffPayload, historyPayload, historyRun, monitorDetail, versionsPayload } from "../monitorsFixtures"
import type { MonitorHistory } from "../api/monitors"
import MonitorsPage from "./MonitorsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

function renderAt(path: string) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[path]}>
        <MonitorsPage />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function mockApi(history: MonitorHistory | ((url: string) => MonitorHistory) = historyPayload(), detail = monitorDetail()) {
  return vi.spyOn(window, "fetch").mockImplementation((input) => {
    const url = String(input)
    if (url.includes("/history")) return Promise.resolve(jsonResponse(typeof history === "function" ? history(url) : history))
    if (url.includes("/versions")) return Promise.resolve(jsonResponse(versionsPayload()))
    if (url.includes("/diff")) return Promise.resolve(jsonResponse(diffPayload()))
    return Promise.resolve(jsonResponse(detail))
  })
}

afterEach(() => vi.restoreAllMocks())

describe("MonitorDetailPage", () => {
  it("requests the specific historical failure from the monitor link", async () => {
    const fetch = mockApi()
    renderAt("/monitors/1#failure-63")
    await screen.findByRole("heading", { name: "checkout" })
    expect(fetch.mock.calls.map(([url]) => String(url))).toContain("/api/v1/app/monitors/1?failure_id=63")
  })

  it("shows the steps with their assertions, the schedule, alert policy and enabled state", async () => {
    mockApi()

    renderAt("/monitors/1")

    expect(await screen.findByRole("heading", { name: "checkout" })).toBeInTheDocument()
    expect(screen.getByText("Enabled")).toBeInTheDocument()
    expect(screen.getByText("Every 5 min · after each deploy")).toBeInTheDocument()
    expect(screen.getByText("Investigate a confirmed failure")).toBeInTheDocument()
    expect(screen.getByText("ops")).toBeInTheDocument()
    expect(screen.getByText("97.5%")).toBeInTheDocument()
    expect(screen.getByText("1 version awaiting approval")).toBeInTheDocument()

    const steps = screen.getByRole("list", { name: "Steps" })
    const health = within(steps).getByText("health").closest("li") as HTMLElement
    const assertions = within(health).getByRole("list", { name: "Assertions of step health" })
    expect(
      within(assertions)
        .getAllByRole("listitem")
        .map((item) => item.getAttribute("data-assertion-id"))
    ).toEqual(["status_ok", "fast"])
    const login = within(steps).getByText("login").closest("li") as HTMLElement
    expect(within(login).getByText("disabled: upstream outage")).toBeInTheDocument()
    expect(within(login).getByText("No assertions.")).toBeInTheDocument()
  })

  it("shows a disabled monitor with its reason", async () => {
    const detail = monitorDetail()
    mockApi(historyPayload(), { ...detail, monitor: { ...detail.monitor, state: "disabled", enabled: false, disabled_reason: "maintenance window" } })

    renderAt("/monitors/1")

    expect(await screen.findByText("Disabled: maintenance window")).toBeInTheDocument()
  })

  it("shows the run history timeline and the duration chart of each step", async () => {
    mockApi()

    renderAt("/monitors/1")

    expect(await screen.findByTestId("run-timeline")).toBeInTheDocument()
    expect(within(screen.getByTestId("run-timeline")).getAllByRole("link")).toHaveLength(4)
    expect(screen.getByRole("img", { name: "Duration of step health over the last 3 runs" })).toBeInTheDocument()
  })

  it("loads older runs and folds their step durations in oldest first", async () => {
    const older = historyPayload({
      runs: [historyRun({ id: 40 })],
      step_durations: [{ step_id: "health", points: [{ run_id: 40, at: null, duration_ms: 90, outcome: "passed" }] }],
      next_before_id: null
    })
    const fetchSpy = mockApi((url) => (url.includes("before_id=50") ? older : historyPayload({ next_before_id: 50 })))

    renderAt("/monitors/1")

    fireEvent.click(await screen.findByRole("button", { name: "Load older runs" }))
    await waitFor(() => expect(within(screen.getByTestId("run-timeline")).getAllByRole("link")).toHaveLength(5))
    expect(fetchSpy).toHaveBeenCalledWith(expect.stringContaining("/monitors/1/history?before_id=50"), expect.anything())
    const dots = Array.from(screen.getByTestId("step-duration-chart").querySelectorAll("circle"))
    expect(dots.map((dot) => dot.getAttribute("data-outcome"))).toHaveLength(4)
    expect(dots[0].querySelector("title")).toHaveTextContent("#40")
    expect(screen.queryByRole("button", { name: "Load older runs" })).toBeNull()
  })

  it("shows an empty failures panel until failures exist", async () => {
    mockApi()

    renderAt("/monitors/1")

    const panel = await screen.findByRole("group", { name: "Failures" })
    expect(within(panel).getByText(/No confirmed failures/)).toBeInTheDocument()
  })

  it("lists the versions and the diff between the newest two", async () => {
    mockApi()

    renderAt("/monitors/1")

    expect(await screen.findByRole("list", { name: "Versions" })).toBeInTheDocument()
    expect(
      await within(await screen.findByRole("group", { name: "Compare versions" })).findByRole("region", { name: "Changes from version 2 to version 3" })
    ).toBeInTheDocument()
  })

  it("reports a monitor that cannot be loaded", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ error: "missing" }, 404)))

    renderAt("/app-shell/monitors/9")

    expect(await screen.findByText("Unable to load this monitor.")).toBeInTheDocument()
  })
})
