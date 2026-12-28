import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { diffPayload, historyPayload, monitorDetail, versionsPayload } from "../monitorsFixtures"
import MonitorsPage from "./MonitorsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

type Write = (url: string, init: RequestInit) => Response | undefined

function renderDetail(detail: ReturnType<typeof monitorDetail> | (() => ReturnType<typeof monitorDetail>) = monitorDetail(), write: Write = () => undefined) {
  const spy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    const url = String(input)
    if (init?.method && init.method !== "GET") return Promise.resolve(write(url, init) ?? jsonResponse({}))
    if (url.includes("/history")) return Promise.resolve(jsonResponse(historyPayload()))
    if (url.includes("/versions")) return Promise.resolve(jsonResponse(versionsPayload()))
    if (url.includes("/diff")) return Promise.resolve(jsonResponse(diffPayload()))
    return Promise.resolve(jsonResponse(typeof detail === "function" ? detail() : detail))
  })
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={["/monitors/1"]}>
        <MonitorsPage />
      </MemoryRouter>
    </QueryClientProvider>
  )
  return spy
}

const writes = (spy: ReturnType<typeof renderDetail>) =>
  spy.mock.calls.filter(([, init]) => init?.method && init.method !== "GET") as Array<[string, RequestInit]>

afterEach(() => vi.restoreAllMocks())

describe("monitor controls", () => {
  it("links to the editor and runs the monitor now, opening the new run", async () => {
    const spy = renderDetail(monitorDetail(), (url) => (url.endsWith("/run_now") ? jsonResponse({ run: { id: 99 } }, 201) : undefined))

    const controls = await screen.findByRole("group", { name: "Monitor controls" })
    expect(within(controls).getByRole("link", { name: "Edit monitor" })).toHaveAttribute("href", "/monitors/1/edit")
    fireEvent.click(within(controls).getByRole("button", { name: "Run now" }))

    await waitFor(() => expect(writes(spy)).toHaveLength(1))
    expect(writes(spy)[0][0]).toBe("/api/v1/app/monitors/1/run_now")
  })

  it("shows the refusal when a run is already in flight", async () => {
    renderDetail(monitorDetail(), () =>
      jsonResponse(
        {
          error: {
            code: "run_in_flight",
            message: "Another run is in flight (run 90).",
            issues: [{ code: "run_in_flight", path: [], fields: { run_id: 90 }, message: "Another run is in flight (run 90)." }]
          }
        },
        409
      )
    )

    fireEvent.click(await screen.findByRole("button", { name: "Run now" }))

    expect(await screen.findByText("Another run is in flight (run 90).")).toBeInTheDocument()
  })

  it("disables the monitor with a required reason and an optional expiry", async () => {
    const spy = renderDetail(monitorDetail(), (url) =>
      url.endsWith("/disable")
        ? jsonResponse({
            monitor_id: 1,
            version: { number: 4, approval_state: "pending", pending: true, loosening: true, current: false },
            held_for_approval: true,
            changes: []
          })
        : undefined
    )
    fireEvent.click(await screen.findByRole("button", { name: "Disable monitor" }))

    const form = screen.getByRole("form", { name: "Disable this monitor" })
    expect(within(form).getByRole("button", { name: "Disable" })).toBeDisabled()
    expect(within(form).getByText("Disabling this monitor waits for an operator's approval, with or without an expiry.")).toBeInTheDocument()
    fireEvent.change(within(form).getByLabelText("Reason"), { target: { value: "maintenance" } })
    fireEvent.change(within(form).getByLabelText("Expires (optional)"), { target: { value: "2030-01-01T10:00" } })
    fireEvent.click(within(form).getByRole("button", { name: "Disable" }))

    await waitFor(() => expect(writes(spy)).toHaveLength(1))
    expect(writes(spy)[0][0]).toBe("/api/v1/app/monitors/1/disable")
    expect(JSON.parse(String(writes(spy)[0][1].body))).toEqual({ reason: "maintenance", until: new Date("2030-01-01T10:00").toISOString() })
    expect(await screen.findByText("Approval requested. The monitor stays enabled until version 4 is approved.")).toBeInTheDocument()
  })

  it("enables a disabled monitor", async () => {
    const detail = monitorDetail()
    const spy = renderDetail({ ...detail, monitor: { ...detail.monitor, state: "disabled", enabled: false, disabled_reason: "maintenance" } })

    fireEvent.click(await screen.findByRole("button", { name: "Enable monitor" }))

    await waitFor(() => expect(writes(spy)).toHaveLength(1))
    expect(writes(spy)[0][0]).toBe("/api/v1/app/monitors/1/enable")
    expect(screen.queryByRole("button", { name: "Disable monitor" })).not.toBeInTheDocument()
  })

  it("clears the disable-approval notice after enabling", async () => {
    let detail = monitorDetail()
    const spy = renderDetail(
      () => detail,
      (url) => {
        if (url.endsWith("/disable")) {
          detail = { ...detail, monitor: { ...detail.monitor, state: "disabled", enabled: false, disabled_reason: "maintenance" } }
          return jsonResponse({
            monitor_id: 1,
            version: { number: 4, approval_state: "pending", pending: true, loosening: true, current: false },
            held_for_approval: true,
            changes: []
          })
        }
        return url.endsWith("/enable") ? jsonResponse({ monitor_id: 1, held_for_approval: false }) : undefined
      }
    )

    fireEvent.click(await screen.findByRole("button", { name: "Disable monitor" }))
    const form = screen.getByRole("form", { name: "Disable this monitor" })
    fireEvent.change(within(form).getByLabelText("Reason"), { target: { value: "maintenance" } })
    fireEvent.click(within(form).getByRole("button", { name: "Disable" }))
    expect(await screen.findByText(/Approval requested/)).toBeInTheDocument()
    fireEvent.click(await screen.findByRole("button", { name: "Enable monitor" }))

    await waitFor(() => expect(writes(spy)).toHaveLength(2))
    expect(screen.queryByText(/Approval requested/)).not.toBeInTheDocument()
  })

  it("disables one step with a reason and no expiry and says that the change is held for approval", async () => {
    const spy = renderDetail(monitorDetail(), (url) =>
      url.endsWith("/steps/health/disable")
        ? jsonResponse({
            monitor_id: 1,
            version: { number: 4, approval_state: "pending", pending: true, loosening: true, current: false },
            held_for_approval: true,
            changes: []
          })
        : undefined
    )
    fireEvent.click(await screen.findByRole("button", { name: "Disable step health" }))

    const form = screen.getByRole("form", { name: "Disable step health" })
    expect(
      within(form).getByText("Without an expiry, disabling this step loosens the check, so the change waits for an operator's approval.")
    ).toBeInTheDocument()
    fireEvent.change(within(form).getByLabelText("Reason"), { target: { value: "flaky upstream" } })
    fireEvent.click(within(form).getByRole("button", { name: "Disable" }))

    expect(await screen.findByText("This change loosens the check, so version 4 waits for an operator's approval.")).toBeInTheDocument()
    expect(writes(spy)[0][0]).toBe("/api/v1/app/monitors/1/steps/health/disable")
    expect(JSON.parse(String(writes(spy)[0][1].body))).toEqual({ reason: "flaky upstream" })
  })

  it("enables a disabled step", async () => {
    const spy = renderDetail()

    fireEvent.click(await screen.findByRole("button", { name: "Enable step login" }))

    await waitFor(() => expect(writes(spy)).toHaveLength(1))
    expect(writes(spy)[0][0]).toBe("/api/v1/app/monitors/1/steps/login/enable")
  })
})

describe("loosening approval", () => {
  it("shows a pending version with its diff and approves it", async () => {
    const spy = renderDetail(monitorDetail(), (url) =>
      url.endsWith("/versions/3/approve")
        ? jsonResponse({ monitor_id: 1, version: { number: 3, approval_state: "approved", pending: false, loosening: true, current: true } })
        : undefined
    )

    const approvals = await screen.findByRole("region", { name: "Versions awaiting approval" })
    expect(within(approvals).getByText("Awaiting approval")).toBeInTheDocument()
    expect(await within(approvals).findByText("Assertion removed")).toBeInTheDocument()
    fireEvent.click(within(approvals).getByRole("button", { name: "Approve version 3" }))

    await waitFor(() => expect(writes(spy)).toHaveLength(1))
    expect(writes(spy)[0][0]).toBe("/api/v1/app/monitors/1/versions/3/approve")
  })

  it("rejects a pending version with a reason", async () => {
    const spy = renderDetail()
    const approvals = await screen.findByRole("region", { name: "Versions awaiting approval" })

    fireEvent.change(within(approvals).getByLabelText("Reason for rejecting version 3"), { target: { value: "too lax" } })
    fireEvent.click(within(approvals).getByRole("button", { name: "Reject version 3" }))

    await waitFor(() => expect(writes(spy)).toHaveLength(1))
    expect(writes(spy)[0][0]).toBe("/api/v1/app/monitors/1/versions/3/reject")
    expect(JSON.parse(String(writes(spy)[0][1].body))).toEqual({ reason: "too lax" })
  })

  it("shows the server's refusal when the version is no longer pending", async () => {
    renderDetail(monitorDetail(), () =>
      jsonResponse(
        {
          error: {
            code: "version_not_pending",
            message: "The version is already approved.",
            issues: [{ code: "version_not_pending", path: [], fields: { state: "approved" }, message: "The version is already approved." }]
          }
        },
        409
      )
    )
    const approvals = await screen.findByRole("region", { name: "Versions awaiting approval" })

    fireEvent.click(within(approvals).getByRole("button", { name: "Approve version 3" }))

    expect(await screen.findByText("The version is already approved.")).toBeInTheDocument()
  })
})
