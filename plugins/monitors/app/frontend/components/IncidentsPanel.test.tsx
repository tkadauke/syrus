import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { incidentEntry } from "../monitorsFixtures"
import { IncidentsPanel } from "./IncidentsPanel"

function renderPanel(incidents: Parameters<typeof IncidentsPanel>[0]["incidents"]) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter>
        <IncidentsPanel incidents={incidents} monitorId={1} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

afterEach(() => vi.restoreAllMocks())

describe("IncidentsPanel", () => {
  it("shows an empty state without incidents", () => {
    renderPanel({ available: true, open: [], past: [] })

    expect(within(screen.getByRole("group", { name: "Failures" })).getByText(/No confirmed failures/)).toBeInTheDocument()
  })

  it("lists open incidents with their fingerprint, failures and the passes still needed", () => {
    renderPanel({ available: true, open: [incidentEntry({ failure_count: 3, consecutive_passes: 1 })], past: [] })

    const open = screen.getByRole("list", { name: "Open failures" })
    expect(within(open).getByText("health: Assertion failed")).toBeInTheDocument()
    expect(within(open).getByText("3 confirmed failures")).toBeInTheDocument()
    expect(within(open).getByText("1 of 2 passing runs in a row needed to close")).toBeInTheDocument()
  })

  it("shows the deploys between the last pass and the first failure", () => {
    const deploy = { id: 1, old_revision: "abc", new_revision: "def", source: "announced" as const, occurred_at: "2026-12-23T09:00:00Z" }
    renderPanel({ available: true, open: [incidentEntry({ deploys: [deploy] })], past: [] })

    const list = screen.getByRole("list", { name: "Deploys before the first failure" })
    expect(within(list).getByText("abc → def")).toBeInTheDocument()
    expect(within(list).getByText("announced")).toBeInTheDocument()
  })

  it("shows no deploys list for an incident without deploys", () => {
    renderPanel({ available: true, open: [incidentEntry()], past: [] })

    expect(screen.queryByTestId("deploys-list")).not.toBeInTheDocument()
  })

  it("lists closed incidents without a way to acknowledge them", () => {
    renderPanel({ available: true, open: [], past: [incidentEntry({ state: "closed", closed_at: "2026-12-23T12:00:00Z" })] })

    const past = screen.getByRole("list", { name: "Past failures" })
    expect(within(past).getByText("health: Assertion failed")).toBeInTheDocument()
    expect(within(past).getAllByText("Closed").length).toBeGreaterThan(0)
    expect(within(past).queryByRole("button", { name: "Acknowledge" })).toBeNull()
  })

  it("acknowledges an open incident with a reason", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ incident: incidentEntry({ acknowledged: true }) })))
    renderPanel({ available: true, open: [incidentEntry()], past: [] })

    fireEvent.click(screen.getByRole("button", { name: "Acknowledge" }))
    const form = screen.getByRole("form", { name: "Acknowledge failure" })
    const submit = within(form).getByRole("button", { name: "Acknowledge failure" })
    expect(submit).toBeDisabled()
    fireEvent.change(within(form).getByLabelText("Reason"), { target: { value: "known upstream outage" } })
    fireEvent.click(submit)

    await waitFor(() => expect(fetchSpy).toHaveBeenCalled())
    const [url, init] = fetchSpy.mock.calls[0]
    expect(String(url)).toContain("/monitors/1/incidents/7/acknowledge")
    expect(JSON.parse(String((init as RequestInit).body))).toEqual({ reason: "known upstream outage" })
  })

  it("shows the reason of an acknowledged incident instead of the acknowledge button", () => {
    renderPanel({
      available: true,
      open: [incidentEntry({ acknowledged: true, acknowledgement_reason: "known upstream outage" })],
      past: []
    })

    expect(screen.getByText("known upstream outage")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Acknowledge" })).toBeNull()
  })

  it("shows why an acknowledgement was refused", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse(
          {
            error: {
              code: "incident_not_open",
              message: "An incident that is closed cannot be acknowledged.",
              issues: [{ code: "incident_not_open", path: [], fields: { state: "closed" }, message: "An incident that is closed cannot be acknowledged." }]
            }
          },
          422
        )
      )
    )
    renderPanel({ available: true, open: [incidentEntry()], past: [] })

    fireEvent.click(screen.getByRole("button", { name: "Acknowledge" }))
    const form = screen.getByRole("form", { name: "Acknowledge failure" })
    fireEvent.change(within(form).getByLabelText("Reason"), { target: { value: "x" } })
    fireEvent.click(within(form).getByRole("button", { name: "Acknowledge failure" }))

    expect(await screen.findByText("An incident that is closed cannot be acknowledged.")).toBeInTheDocument()
  })
})
