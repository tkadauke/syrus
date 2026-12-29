import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import { jsonResponse } from "@app/testSupport"
import { resetApiClientStateForTests } from "@app/api/clientTestState"
import propose from "./propose_incident"
import revise from "./revise_incident_proposal"
import withdraw from "./withdraw_incident_proposal"
import status from "./incident_proposal_status"

afterEach(() => {
  vi.restoreAllMocks()
  resetApiClientStateForTests()
})

it("resolves each card for the signed-in viewer and shares a single reasoned dismissal", async () => {
  const cards = [propose, revise, withdraw, status]
  expect(cards.map((card) => card.toolName)).toEqual(["propose_incident", "revise_incident_proposal", "withdraw_incident_proposal", "incident_proposal_status"])
  let denied = false
  const actor = { actor_kind: "agent", user_id: 4, created_at: "2026-01-01T12:00:00Z" }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).endsWith("/decide")) {
      denied = true
      return jsonResponse({})
    }
    return jsonResponse({
      decision: {
        id: 12,
        revision: "latest",
        action: "file",
        proposal: { title: "Probe failed" },
        requester: actor,
        rationale: "Check",
        evidence: "No response",
        can_decide: !denied,
        decision: denied ? { ...actor, actor_kind: "human", outcome: "denied", reason: "Test traffic" } : null
      }
    })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>
        {cards.map((card) => (
          <div key={card.toolName}>
            {card.renderExpanded({ toolName: card.toolName, resultBody: "", resultError: false, parsedResult: { proposal_id: 12 } })}
          </div>
        ))}
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findAllByText("Probe failed")).toHaveLength(4)
  expect(screen.getAllByRole("button", { name: "Dismiss" })[0]).toBeDisabled()
  fireEvent.change(screen.getAllByRole("textbox")[0], { target: { value: "Test traffic" } })
  fireEvent.click(screen.getAllByRole("button", { name: "Dismiss" })[0])
  await waitFor(() => expect(screen.getAllByText("Denied")).toHaveLength(4))
  const calls = fetch.mock.calls.filter(([url]) => String(url).endsWith("/12/decide"))
  expect(calls).toHaveLength(1)
  expect(JSON.parse(String(calls[0][1]?.body))).toEqual({ revision: "latest", reason: "Test traffic", outcome: "denied" })
})
