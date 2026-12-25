import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { IncidentEntry } from "../api/monitors"
import { incidentEntry, investigationEntry } from "../monitorsFixtures"
import { InvestigationPanel } from "./InvestigationPanel"

function renderPanel(incident: IncidentEntry) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter>
        <InvestigationPanel incident={incident} monitorId={1} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

afterEach(() => vi.restoreAllMocks())

describe("InvestigationPanel", () => {
  it("offers to start the one investigation of an open incident, and posts to the incident", async () => {
    const fetchMock = vi.spyOn(globalThis, "fetch").mockResolvedValue(jsonResponse({ incident: incidentEntry() }, 201))
    renderPanel(incidentEntry())

    fireEvent.click(screen.getByRole("button", { name: "Investigate" }))

    await waitFor(() => expect(fetchMock).toHaveBeenCalled())
    const [url, init] = fetchMock.mock.calls[0]
    expect(String(url)).toBe("/api/v1/app/admin/monitors/1/incidents/7/investigate")
    expect(init?.method).toBe("POST")
  })

  it("shows the typed refusal when the investigation cannot start", async () => {
    vi.spyOn(globalThis, "fetch").mockResolvedValue(
      jsonResponse(
        {
          error: {
            code: "investigation_already_started",
            message: "Incident already has an investigation (5).",
            issues: [
              { code: "investigation_already_started", path: [], fields: { investigation_id: 5 }, message: "Incident already has an investigation (5)." }
            ]
          }
        },
        422
      )
    )
    renderPanel(incidentEntry())

    fireEvent.click(screen.getByRole("button", { name: "Investigate" }))

    expect(await screen.findByText("Incident already has an investigation (5).")).toBeInTheDocument()
  })

  it("explains that a target without a repository cannot be investigated, instead of offering the button", () => {
    renderPanel(incidentEntry({ can_investigate: false }))

    expect(screen.queryByRole("button", { name: "Investigate" })).toBeNull()
    expect(screen.getByText(/Link a repository/)).toBeInTheDocument()
  })

  it("offers nothing for a closed incident without an investigation", () => {
    renderPanel(incidentEntry({ state: "closed" }))

    expect(screen.queryByRole("region", { name: "Investigation" })).toBeNull()
    expect(screen.queryByRole("button", { name: "Investigate" })).toBeNull()
  })

  it("shows a running investigation with its Job", () => {
    renderPanel(
      incidentEntry({ investigation: investigationEntry({ state: "started", verdict: null, proposal: null, evidence: [], decision: null, can_decide: false }) })
    )

    const region = screen.getByRole("region", { name: "Investigation" })
    expect(within(region).getByText("Investigating")).toBeInTheDocument()
    expect(within(region).getByRole("link", { name: "Open the investigation Job" })).toHaveAttribute("href", "/jobs/812")
    expect(screen.queryByRole("button", { name: "Investigate" })).toBeNull()
  })

  it("shows the verdict, evidence and proposed fix Job with accept and reject", async () => {
    const fetchMock = vi.spyOn(globalThis, "fetch").mockResolvedValue(jsonResponse({ incident: incidentEntry() }))
    renderPanel(incidentEntry({ investigation: investigationEntry() }))

    const region = screen.getByRole("region", { name: "Investigation" })
    expect(within(region).getByText("Product regression")).toBeInTheDocument()
    expect(within(region).getByText("The deploy changed the health endpoint.")).toBeInTheDocument()
    expect(within(region).getByText(/step result 91/)).toBeInTheDocument()
    expect(within(region).getByText("Proposed fix: file a fix Job")).toBeInTheDocument()
    expect(within(region).getByText("Fix the health endpoint")).toBeInTheDocument()

    fireEvent.click(within(region).getByRole("button", { name: "Accept" }))

    await waitFor(() => expect(fetchMock).toHaveBeenCalled())
    expect(String(fetchMock.mock.calls[0][0])).toBe("/api/v1/app/admin/monitors/1/incidents/7/investigation/accept")
  })

  it("rejects a proposal", async () => {
    const fetchMock = vi.spyOn(globalThis, "fetch").mockResolvedValue(jsonResponse({ incident: incidentEntry() }))
    renderPanel(incidentEntry({ investigation: investigationEntry() }))

    fireEvent.click(screen.getByRole("button", { name: "Reject" }))

    await waitFor(() => expect(fetchMock).toHaveBeenCalled())
    expect(String(fetchMock.mock.calls[0][0])).toBe("/api/v1/app/admin/monitors/1/incidents/7/investigation/reject")
  })

  it("shows a rollback proposal as something the operator performs", () => {
    renderPanel(
      incidentEntry({ investigation: investigationEntry({ verdict: "environment", proposal: { kind: "rollback", deploy_event_id: 3, revision: "rev-2" } }) })
    )

    expect(screen.getByText("Proposed fix: roll back a deploy")).toBeInTheDocument()
    expect(screen.getByText(/Roll back the deploy to revision rev-2/)).toBeInTheDocument()
  })

  it("shows a monitor change proposal", () => {
    renderPanel(
      incidentEntry({
        investigation: investigationEntry({ verdict: "monitor_defect", proposal: { kind: "monitor_change", settings: { interval_minutes: 5 } } })
      })
    )

    expect(screen.getByText("Proposed fix: change the monitor")).toBeInTheDocument()
    expect(screen.getByText("changes the settings")).toBeInTheDocument()
  })

  it("shows what was decided, with the filed fix Job, and no buttons", () => {
    renderPanel(incidentEntry({ investigation: investigationEntry({ decision: "filed_automatically", fix_job_id: 900, can_decide: false }) }))

    expect(screen.getByText("Filed automatically")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Open the fix Job" })).toHaveAttribute("href", "/jobs/900")
    expect(screen.queryByRole("button", { name: "Accept" })).toBeNull()
  })

  it("hands an inconclusive verdict and a failed investigation to the operator as a decision", () => {
    renderPanel(
      incidentEntry({
        investigation: investigationEntry({
          verdict: "inconclusive",
          proposal: null,
          decision: null,
          can_decide: false,
          escalation_reason: "inconclusive",
          needs_decision: true
        })
      })
    )

    expect(screen.getByRole("alert")).toHaveTextContent("This needs your decision: the investigation was inconclusive.")
    expect(screen.getByText("Inconclusive")).toBeInTheDocument()
  })

  it("explains why an investigation failed, and offers no retry", () => {
    renderPanel(
      incidentEntry({
        investigation: investigationEntry({
          state: "failed",
          verdict: null,
          proposal: null,
          decision: null,
          can_decide: false,
          failure_code: "job_failed",
          escalation_reason: "failed",
          needs_decision: true
        })
      })
    )

    expect(screen.getByText("The investigation Job failed.")).toBeInTheDocument()
    expect(screen.getByRole("alert")).toHaveTextContent("the investigation failed and is not retried")
    expect(screen.queryByRole("button", { name: "Investigate" })).toBeNull()
  })
})
