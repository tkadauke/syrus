import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { failureListEntry } from "../monitorsFixtures"
import MonitorsPage from "./MonitorsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

const PAYLOAD = {
  open: [failureListEntry({ id: 1 })],
  acknowledged: [
    failureListEntry({ id: 2, status: "acknowledged", acknowledged: true, acknowledgement_reason: "Looking into it", monitor: { id: 4, name: "Checkout" } })
  ],
  closed: [failureListEntry({ id: 3, state: "closed", status: "closed", closed_at: "2026-12-23T12:00:00Z", first_run_id: 10, last_run_id: 12 })],
  closed_limit: 50
}

function renderPage(path = "/monitors/failures") {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[path]}>
        <MonitorsPage />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

afterEach(() => vi.restoreAllMocks())

describe("MonitorFailuresPage", () => {
  it.each(["/monitors/failures", "/monitors/incidents", "/admin/monitors/incidents"])("lists failures and their runs at %s", async (path) => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse(PAYLOAD)))
    renderPage(path)
    expect(screen.getByRole("heading", { name: "Monitor failures" })).toBeInTheDocument()

    const open = await screen.findByRole("list", { name: "Open, not acknowledged" })
    expect(vi.mocked(window.fetch).mock.calls.map(([url]) => String(url))).toContain("/api/v1/app/monitors/failures")
    expect(within(open).getByRole("link", { name: "Staging health" })).toHaveAttribute("href", "/monitors/3")
    expect(within(open).getByRole("link", { name: "First failed run" })).toHaveAttribute("href", "/monitors/runs/40")
    expect(within(open).getByRole("link", { name: "Latest failed run" })).toHaveAttribute("href", "/monitors/runs/44")
    expect(within(open).getByRole("button", { name: "Acknowledge" })).toBeInTheDocument()

    const acknowledged = screen.getByRole("list", { name: "Acknowledged failures" })
    expect(within(acknowledged).getByRole("link", { name: "Checkout" })).toHaveAttribute("href", "/monitors/4")
    expect(within(acknowledged).getByText("Looking into it")).toBeInTheDocument()
    expect(within(acknowledged).queryByRole("button", { name: "Acknowledge" })).toBeNull()

    const closed = screen.getByRole("list", { name: "Closed failures" })
    expect(within(closed).getByRole("link", { name: "First failed run" })).toHaveAttribute("href", "/monitors/runs/10")
    expect(within(closed).queryByRole("button", { name: "Acknowledge" })).toBeNull()
  })

  it("shows an empty state for a section without failures", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ ...PAYLOAD, open: [], acknowledged: [], closed: [] })))
    renderPage()

    for (const name of ["Open, not acknowledged", "Acknowledged failures", "Closed failures"]) {
      const section = await screen.findByRole("region", { name })
      expect(within(section).getByText("None.")).toBeInTheDocument()
    }
  })

  it("acknowledges an open failure of its own monitor with a reason", async () => {
    const spy = vi
      .spyOn(window, "fetch")
      .mockImplementation((_input, init) => Promise.resolve(init?.method === "POST" ? jsonResponse({ failure: PAYLOAD.open[0] }) : jsonResponse(PAYLOAD)))
    renderPage()

    const open = await screen.findByRole("list", { name: "Open, not acknowledged" })
    fireEvent.click(within(open).getByRole("button", { name: "Acknowledge" }))
    const form = screen.getByRole("form", { name: "Acknowledge failure" })
    fireEvent.change(within(form).getByLabelText("Reason"), { target: { value: "On it" } })
    fireEvent.click(within(form).getByRole("button", { name: "Acknowledge failure" }))

    await waitFor(() => {
      const post = spy.mock.calls.find(([, init]) => init?.method === "POST")
      expect(post?.[0]).toBe("/api/v1/app/monitors/3/failures/1/acknowledge")
      expect(JSON.parse(String(post?.[1]?.body))).toMatchObject({ reason: "On it" })
    })
  })

  it("says so when the failures cannot be loaded", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ error: { code: "x", message: "x" } }, 500)))
    renderPage()

    expect(await screen.findByText("Unable to load the failures.")).toBeInTheDocument()
  })
})
