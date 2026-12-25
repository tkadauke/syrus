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
        <InvestigationPanel incident={incident} monitorId={3} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

afterEach(() => vi.restoreAllMocks())

describe("InvestigationPanel", () => {
  it("offers to start an investigation for an open incident that has none", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ incident: incidentEntry() })))
    renderPanel(incidentEntry())

    fireEvent.click(screen.getByRole("button", { name: "Investigate" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalled())
    const [url, init] = fetchSpy.mock.calls[0]
    expect(String(url)).toContain("/monitors/3/incidents/7/investigate")
    expect((init as RequestInit).method).toBe("POST")
  })

  it("offers nothing when the incident cannot be investigated or is closed", () => {
    renderPanel(incidentEntry({ can_investigate: false }))
    expect(screen.queryByRole("button", { name: "Investigate" })).toBeNull()
  })

  it("shows why an investigation could not start", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse(
          {
            error: {
              code: "target_repository_missing",
              message: "The target is not linked to a repository.",
              issues: [{ code: "target_repository_missing", path: [], fields: {}, message: "The target is not linked to a repository." }]
            }
          },
          422
        )
      )
    )
    renderPanel(incidentEntry())

    fireEvent.click(screen.getByRole("button", { name: "Investigate" }))

    expect(await screen.findByText("The target is not linked to a repository.")).toBeInTheDocument()
  })

  it("shows the verdict, the evidence and the proposed fix with accept and reject", () => {
    renderPanel(incidentEntry({ investigation: investigationEntry(), can_investigate: false }))

    const panel = screen.getByRole("region", { name: "Investigation" })
    expect(within(panel).getByText("Product regression")).toBeInTheDocument()
    expect(within(panel).getByText("The health endpoint answers 500 since the last deploy.")).toBeInTheDocument()
    expect(within(panel).getByText("Step result 90")).toBeInTheDocument()
    const proposal = within(panel).getByRole("group", { name: "Proposed fix" })
    expect(within(proposal).getByText("Fix the health endpoint")).toBeInTheDocument()
    expect(within(proposal).getByRole("button", { name: "Accept" })).toBeInTheDocument()
    expect(within(proposal).getByRole("button", { name: "Reject" })).toBeInTheDocument()
  })

  it("accepts the proposal", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ incident: incidentEntry() })))
    renderPanel(incidentEntry({ investigation: investigationEntry() }))

    fireEvent.click(screen.getByRole("button", { name: "Accept" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalled())
    expect(String(fetchSpy.mock.calls[0][0])).toContain("/monitors/3/incidents/7/investigation/accept")
  })

  it("rejects the proposal with a reason", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ incident: incidentEntry() })))
    renderPanel(incidentEntry({ investigation: investigationEntry() }))

    fireEvent.click(screen.getByRole("button", { name: "Reject" }))
    const form = screen.getByRole("form", { name: "Reject the proposed fix" })
    fireEvent.change(within(form).getByLabelText("Reason (optional)"), { target: { value: "Known issue" } })
    fireEvent.click(within(form).getByRole("button", { name: "Reject proposal" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalled())
    const [url, init] = fetchSpy.mock.calls[0]
    expect(String(url)).toContain("/monitors/3/incidents/7/investigation/reject")
    expect(JSON.parse(String((init as RequestInit).body))).toEqual({ reason: "Known issue" })
  })

  it("shows a decided proposal without the buttons, linking the filed Job", () => {
    renderPanel(incidentEntry({ investigation: investigationEntry({ proposal_state: "filed_automatically", filed_job_id: 555 }), can_investigate: false }))

    expect(screen.getByText("Filed automatically")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Open the fix Job" })).toHaveAttribute("href", "/jobs/555")
    expect(screen.queryByRole("button", { name: "Accept" })).toBeNull()
  })

  it("describes a monitor change and a rollback proposal", () => {
    renderPanel(
      incidentEntry({
        investigation: investigationEntry({
          proposal: { kind: "rollback", deploy_event_id: 2, old_revision: "abc", new_revision: "def", reason: "It broke after def." }
        })
      })
    )

    expect(screen.getByText("Roll back to def (from abc)")).toBeInTheDocument()
    expect(screen.getByText("It broke after def.")).toBeInTheDocument()
  })

  it("asks the operator to decide after an inconclusive or failed investigation, with nothing to accept", () => {
    renderPanel(
      incidentEntry({
        investigation: investigationEntry({
          verdict: "inconclusive",
          proposal: null,
          proposal_state: null,
          needs_decision: true,
          escalation_reason: "inconclusive"
        })
      })
    )

    expect(screen.getByRole("status")).toHaveTextContent("could not name a cause")
    expect(screen.queryByRole("button", { name: "Accept" })).toBeNull()
  })

  it("shows a failed investigation as failed and not retryable", () => {
    renderPanel(
      incidentEntry({
        investigation: investigationEntry({
          state: "failed",
          verdict: null,
          summary: null,
          evidence: [],
          proposal: null,
          proposal_state: null,
          needs_decision: true,
          escalation_reason: "failed",
          failure_reason: "job_failed"
        })
      })
    )

    expect(screen.getByText("Failed")).toBeInTheDocument()
    expect(screen.getByRole("status")).toHaveTextContent("It is not retried")
    expect(screen.queryByRole("button", { name: "Investigate" })).toBeNull()
  })
})
