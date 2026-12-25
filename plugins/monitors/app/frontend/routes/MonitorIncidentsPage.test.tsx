import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { incidentListEntry } from "../monitorsFixtures"
import { MonitorIncidentsPage } from "./MonitorIncidentsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

const PAYLOAD = {
  open: [incidentListEntry({ id: 1 })],
  acknowledged: [
    incidentListEntry({ id: 2, status: "acknowledged", acknowledged: true, acknowledgement_reason: "Looking into it", monitor: { id: 4, name: "Checkout" } })
  ],
  closed: [incidentListEntry({ id: 3, state: "closed", status: "closed", closed_at: "2026-12-23T12:00:00Z", first_run_id: 10, last_run_id: 12 })],
  closed_limit: 50
}

function renderPage() {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={["/monitors/incidents"]}>
        <MonitorIncidentsPage />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

afterEach(() => vi.restoreAllMocks())

describe("MonitorIncidentsPage", () => {
  it("lists open, acknowledged and closed incidents of every monitor, each linked to its runs", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(PAYLOAD)))
    renderPage()

    const open = await screen.findByRole("list", { name: "Open, not acknowledged" })
    expect(within(open).getByRole("link", { name: "Staging health" })).toHaveAttribute("href", "/admin/monitors/3")
    expect(within(open).getByRole("link", { name: "First run" })).toHaveAttribute("href", "/admin/monitors/runs/40")
    expect(within(open).getByRole("link", { name: "Latest run" })).toHaveAttribute("href", "/admin/monitors/runs/44")
    expect(within(open).getByRole("button", { name: "Acknowledge" })).toBeInTheDocument()

    const acknowledged = screen.getByRole("list", { name: "Acknowledged incidents" })
    expect(within(acknowledged).getByRole("link", { name: "Checkout" })).toHaveAttribute("href", "/admin/monitors/4")
    expect(within(acknowledged).getByText("Looking into it")).toBeInTheDocument()
    expect(within(acknowledged).queryByRole("button", { name: "Acknowledge" })).toBeNull()

    const closed = screen.getByRole("list", { name: "Closed incidents" })
    expect(within(closed).getByRole("link", { name: "First run" })).toHaveAttribute("href", "/admin/monitors/runs/10")
    expect(within(closed).getByRole("link", { name: "Latest run" })).toHaveAttribute("href", "/admin/monitors/runs/12")
    expect(within(closed).queryByRole("button", { name: "Acknowledge" })).toBeNull()
  })

  it("shows only the first-run link when an incident spans a single run", async () => {
    const singleRun = incidentListEntry({ id: 5, first_run_id: 20, last_run_id: 20 })
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ ...PAYLOAD, open: [singleRun], acknowledged: [], closed: [] })))
    renderPage()

    const open = await screen.findByRole("list", { name: "Open, not acknowledged" })
    expect(within(open).getByRole("link", { name: "First run" })).toHaveAttribute("href", "/admin/monitors/runs/20")
    expect(within(open).queryByRole("link", { name: "Latest run" })).toBeNull()
  })

  it("shows an empty state for a section without incidents", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ ...PAYLOAD, open: [], acknowledged: [], closed: [] })))
    renderPage()

    expect(await screen.findAllByText("None.")).toHaveLength(3)
  })

  it("acknowledges an open incident of its own monitor with a reason", async () => {
    const spy = vi
      .spyOn(window, "fetch")
      .mockImplementation((_input, init) => Promise.resolve(init?.method === "POST" ? jsonResponse({ incident: PAYLOAD.open[0] }) : jsonResponse(PAYLOAD)))
    renderPage()

    const open = await screen.findByRole("list", { name: "Open, not acknowledged" })
    fireEvent.click(within(open).getByRole("button", { name: "Acknowledge" }))
    const form = screen.getByRole("form", { name: "Acknowledge incident" })
    fireEvent.change(within(form).getByLabelText("Reason"), { target: { value: "On it" } })
    fireEvent.click(within(form).getByRole("button", { name: "Acknowledge incident" }))

    await waitFor(() => {
      const post = spy.mock.calls.find(([, init]) => init?.method === "POST")
      expect(post?.[0]).toBe("/api/v1/app/monitors/3/incidents/1/acknowledge")
    })
  })

  it("says so when the incidents cannot be loaded", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ error: { code: "x", message: "x" } }, 500)))
    renderPage()

    expect(await screen.findByText("Unable to load the incidents.")).toBeInTheDocument()
  })
})
