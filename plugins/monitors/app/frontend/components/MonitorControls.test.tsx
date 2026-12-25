import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { diffPayload, historyPayload, monitorDetail, refusalPayload, versionsPayload } from "../monitorsFixtures"
import MonitorsPage from "../routes/MonitorsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

type Call = { method: string; url: string; body: Record<string, unknown> | null }

function mockServer(handlers: Record<string, (call: Call) => Response>, detail = monitorDetail({ can_change: true })) {
  const calls: Call[] = []
  vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    const url = String(input)
    const method = (init?.method ?? "GET").toUpperCase()
    const call: Call = { method, url, body: typeof init?.body === "string" ? (JSON.parse(init.body) as Record<string, unknown>) : null }
    calls.push(call)
    const key = Object.keys(handlers).find((candidate) => {
      const [verb, suffix] = candidate.split(" ")
      return verb === method && url.endsWith(suffix)
    })
    if (key) return Promise.resolve(handlers[key](call))
    if (method !== "GET") return Promise.resolve(jsonResponse({}, 404))
    if (url.includes("/history")) return Promise.resolve(jsonResponse(historyPayload()))
    if (url.includes("/versions")) return Promise.resolve(jsonResponse(versionsPayload()))
    if (url.includes("/diff")) return Promise.resolve(jsonResponse(diffPayload()))
    return Promise.resolve(jsonResponse(detail))
  })
  return calls
}

function renderMonitor() {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={["/monitors/1"]}>
        <MonitorsPage />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

const settings = monitorDetail().monitor
const changeOutcome = (held: boolean) =>
  jsonResponse({
    monitor: {
      id: 1,
      name: "checkout",
      target_id: 1,
      enabled: true,
      interval_minutes: 5,
      after_deploy: false,
      alert_policy: "investigate",
      notification_channels: [],
      product_regression_handling: "offer_fix"
    },
    version: { number: 4, approval_state: held ? "pending" : "not_required", pending: held, loosening: held, current: !held, decision_reason: null },
    held_for_approval: held,
    changes: []
  })

afterEach(() => vi.restoreAllMocks())

describe("monitor controls", () => {
  it("offers no control to someone who cannot change monitors", async () => {
    mockServer({}, monitorDetail())
    renderMonitor()

    expect(await screen.findByRole("heading", { name: "checkout" })).toBeInTheDocument()
    await screen.findByRole("list", { name: "Versions" })
    expect(screen.queryByRole("button", { name: "Run now" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Disable monitor" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: /Disable step/ })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: /Approve version/ })).not.toBeInTheDocument()
  })

  it("disables the monitor with a reason and an expiry", async () => {
    const calls = mockServer({ "POST /monitors/1/disable": () => jsonResponse({ monitor: {} }) })
    renderMonitor()
    fireEvent.click(await screen.findByRole("button", { name: "Disable monitor" }))

    fireEvent.change(screen.getByLabelText("Reason"), { target: { value: "maintenance window" } })
    fireEvent.change(screen.getByLabelText("Expires (optional)"), { target: { value: "2030-01-02T03:04" } })
    fireEvent.click(screen.getByRole("button", { name: "Disable" }))

    await waitFor(() => expect(calls.some((call) => call.url.endsWith("/disable"))).toBe(true))
    const body = calls.find((call) => call.url.endsWith("/disable"))?.body as { reason: string; until: string }
    expect(body.reason).toBe("maintenance window")
    expect(new Date(body.until).getFullYear()).toBe(2030)
  })

  it("enables a disabled monitor", async () => {
    const disabled = monitorDetail({ can_change: true, monitor: { ...settings, enabled: false, disabled_reason: "maintenance" } })
    const calls = mockServer({ "POST /monitors/1/enable": () => jsonResponse({ monitor: {} }) }, disabled)
    renderMonitor()

    fireEvent.click(await screen.findByRole("button", { name: "Enable monitor" }))

    await waitFor(() => expect(calls.some((call) => call.url.endsWith("/enable"))).toBe(true))
    expect(screen.queryByRole("button", { name: "Disable monitor" })).not.toBeInTheDocument()
  })

  it("shows the refusal naming the run in the way when run now is refused", async () => {
    const refused = refusalPayload([{ code: "run_in_flight", fields: { run_id: 12 }, message: "Run 12 is already in flight." }], 409)
    mockServer({ "POST /monitors/1/run_now": () => jsonResponse(refused.body, refused.status) })
    renderMonitor()

    fireEvent.click(await screen.findByRole("button", { name: "Run now" }))

    const list = await screen.findByRole("list", { name: "Reasons the change was refused" })
    expect(within(list).getByRole("listitem")).toHaveAttribute("data-refusal-code", "run_in_flight")
    expect(within(list).getByText("Run 12 is already in flight.")).toBeInTheDocument()
  })

  it("disables one step with a reason, and says when that loosens the check and waits for approval", async () => {
    const calls = mockServer({ "POST /monitors/1/steps/health/disable": () => changeOutcome(true) })
    renderMonitor()
    fireEvent.click(await screen.findByRole("button", { name: "Disable step health" }))

    fireEvent.change(screen.getByLabelText("Reason"), { target: { value: "flaky upstream" } })
    fireEvent.click(screen.getByRole("button", { name: "Disable" }))

    expect(await screen.findByText(/version 4 waits for approval/)).toBeInTheDocument()
    expect(calls.find((call) => call.url.endsWith("/steps/health/disable"))?.body).toEqual({ reason: "flaky upstream", until: null })
  })

  it("enables a disabled step", async () => {
    const calls = mockServer({ "POST /monitors/1/steps/login/enable": () => changeOutcome(false) })
    renderMonitor()

    fireEvent.click(await screen.findByRole("button", { name: "Enable step login" }))

    await waitFor(() => expect(calls.some((call) => call.url.endsWith("/steps/login/enable"))).toBe(true))
  })

  it("shows the typed refusal when a step cannot be disabled without a reason", async () => {
    const refused = refusalPayload([{ code: "disable_reason_required", path: ["steps", "0"], message: "A reason is required." }])
    mockServer({ "POST /monitors/1/steps/health/disable": () => jsonResponse(refused.body, refused.status) })
    renderMonitor()
    fireEvent.click(await screen.findByRole("button", { name: "Disable step health" }))

    fireEvent.click(screen.getByRole("button", { name: "Disable" }))

    expect(await screen.findByText("A reason is required.")).toBeInTheDocument()
  })
})

describe("loosening approval controls", () => {
  it("shows the pending version with approve and reject, and approves it", async () => {
    const calls = mockServer({
      "POST /monitors/1/versions/3/approve": () =>
        jsonResponse({ version: { number: 3, approval_state: "approved", pending: false, loosening: true, current: true, decision_reason: null } })
    })
    renderMonitor()

    const list = await screen.findByRole("list", { name: "Versions" })
    const pending = within(list).getByText("Version 3").closest("li") as HTMLElement
    expect(within(pending).getByText("Pending approval")).toBeInTheDocument()
    expect(within(list).getByText("Version 2").closest("li")?.querySelector("[data-pending-decision]")).toBeNull()
    fireEvent.click(within(pending).getByRole("button", { name: "Approve version 3" }))

    await waitFor(() => expect(calls.some((call) => call.url.endsWith("/versions/3/approve"))).toBe(true))
  })

  it("rejects a pending version with a reason", async () => {
    const calls = mockServer({
      "POST /monitors/1/versions/3/reject": () =>
        jsonResponse({ version: { number: 3, approval_state: "rejected", pending: false, loosening: true, current: false, decision_reason: "keep it" } })
    })
    renderMonitor()
    const list = await screen.findByRole("list", { name: "Versions" })
    const pending = within(list).getByText("Version 3").closest("li") as HTMLElement

    fireEvent.click(within(pending).getByRole("button", { name: "Reject version 3" }))
    fireEvent.change(within(pending).getByLabelText("Reason (optional)"), { target: { value: "keep it" } })
    fireEvent.click(within(pending).getByRole("button", { name: "Reject version 3 now" }))

    await waitFor(() => expect(calls.some((call) => call.url.endsWith("/versions/3/reject"))).toBe(true))
    expect(calls.find((call) => call.url.endsWith("/versions/3/reject"))?.body).toEqual({ reason: "keep it" })
  })

  it("shows the refusal when a version is no longer pending", async () => {
    const refused = refusalPayload([{ code: "version_not_pending", fields: { state: "approved" }, message: "Version is not pending (approved)." }], 409)
    mockServer({ "POST /monitors/1/versions/3/approve": () => jsonResponse(refused.body, refused.status) })
    renderMonitor()
    const list = await screen.findByRole("list", { name: "Versions" })

    fireEvent.click(within(list).getByRole("button", { name: "Approve version 3" }))

    expect(await screen.findByText("Version is not pending (approved).")).toBeInTheDocument()
  })

  it("lets the operator look at what a pending version changes before deciding", async () => {
    const calls = mockServer({})
    renderMonitor()
    const list = await screen.findByRole("list", { name: "Versions" })

    fireEvent.click(within(list).getByRole("button", { name: "Show changes" }))

    await waitFor(() => expect(calls.some((call) => call.url.includes("/diff?from=2&to=3"))).toBe(true))
  })
})
