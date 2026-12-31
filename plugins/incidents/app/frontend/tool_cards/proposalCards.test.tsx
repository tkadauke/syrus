import related from "./find_related_incidents"
import list from "./list_incidents"
import read from "./read_incident"
import search from "./search_incidents"
import participants from "./manage_incident_participants"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import { toolCardContextForExample } from "@app/pluginToolCards"
import { jsonResponse } from "@app/testSupport"
import { resetApiClientStateForTests } from "@app/api/clientTestState"
import { Decisions } from "../Decisions"
import propose, { examples } from "./propose_incident"
import revise from "./revise_incident_proposal"
import withdraw from "./withdraw_incident_proposal"
import status from "./incident_proposal_status"

afterEach(() => {
  vi.restoreAllMocks()
  resetApiClientStateForTests()
})

it.each([propose, revise, withdraw, status])("renders separate read-only catalog states for $toolName without fetching a decision", (card) => {
  const fetch = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({}))
  const client = new QueryClient()
  const preview = (id: string) => (
    <QueryClientProvider client={client}>
      <MemoryRouter>
        {card.renderExpanded(
          toolCardContextForExample(
            card.toolName,
            examples.find((example) => example.id === id)!
          )
        )}
      </MemoryRouter>
    </QueryClientProvider>
  )
  const { rerender } = render(preview("pending_review"))
  expect(fetch).not.toHaveBeenCalled()
  expect(screen.getByText("Awaiting a decision")).toBeInTheDocument()
  expect(screen.getByText("Checkout requests are timing out")).toBeInTheDocument()
  expect(screen.queryByRole("button")).not.toBeInTheDocument()
  rerender(preview("unavailable"))
  expect(screen.getByText("Incidents unavailable.")).toBeInTheDocument()
  expect(screen.queryByText("Awaiting a decision")).not.toBeInTheDocument()
  expect(fetch).not.toHaveBeenCalled()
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

it.each([
  { surface: "inbox", readers: 5, audience: /all 5 readers/ },
  { surface: "chat", readers: 1, audience: /the only reader of this incident/i }
])("confirms only the selected evidence from the $surface", async ({ surface, readers, audience }) => {
  const row = {
    id: 12,
    action: "file",
    revision: "original",
    repository_ids: [3],
    proposal: { title: "Timeouts", impact: "Failed builds", level: "L2" },
    requester: { actor_kind: "agent", user_id: 4, created_at: "2026-01-01T12:00:00Z" },
    rationale: "Private context",
    evidence: "Probe failed with private details",
    can_decide: true,
    decision: null
  }
  const match = { display_id: "INC-7", title: "Delayed builds", web_path: "/incidents/INC-7" }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).endsWith("/options")) return jsonResponse({ user_id: 4, repositories: [{ id: 3, slug: "team/app" }] })
    if (String(url).endsWith("/preview"))
      return jsonResponse({
        revision: "filing",
        audience: { repositories: ["team/app"], readers: 2 },
        matches: [{ ...match, active_report: true, state: "active", reasons: ["title"] }]
      })
    if (String(url).endsWith("/preview_attachment")) return jsonResponse({ ...match, revision: "excerpt", readers })
    if (String(url).endsWith("/attach")) return jsonResponse({ event: { result_incident_id: 7 } })
    return jsonResponse({ decision: row, decisions: [row] })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>
        {surface === "inbox" ? (
          <Decisions />
        ) : (
          propose.renderExpanded({ toolName: "propose_incident", resultBody: "", resultError: false, parsedResult: { proposal_id: 12 } })
        )}
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.click(await screen.findByRole("button", { name: "Review and edit" }))
  fireEvent.click(await screen.findByRole("button", { name: "Preview filing" }))
  fireEvent.click(await screen.findByRole("button", { name: "Select evidence for INC-7" }))
  fireEvent.change(screen.getByLabelText(/Keep only/), { target: { value: "Probe failed" } })
  fireEvent.click(screen.getByRole("button", { name: "Preview evidence" }))
  expect(await screen.findByText(audience)).toBeInTheDocument()
  expect(fetch.mock.calls.some(([url]) => String(url).endsWith("/attach"))).toBe(false)
  fireEvent.click(screen.getByRole("button", { name: "Attach evidence" }))
  await waitFor(() => {
    const call = fetch.mock.calls.find(([url]) => String(url).endsWith("/attach"))
    expect(JSON.parse(String(call?.[1]?.body))).toEqual({
      incident_id: "INC-7",
      evidence: "Probe failed",
      replaces_id: 12,
      replaces_revision: "original",
      revision: "excerpt",
      idempotency_key: expect.any(String)
    })
  })
  expect(fetch.mock.calls.some(([url]) => String(url).endsWith("/file"))).toBe(false)
})

it("loads audience decisions for the current viewer instead of trusting a cached approval flag", async () => {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async () =>
    jsonResponse({
      decision: {
        id: 21,
        revision: "latest",
        action: "expand_audience",
        proposal: { repository: "team/app", before: 2, after: 5, new_readers: 3 },
        requester: { actor_kind: "agent", user_id: 4, created_at: "2026-01-01T12:00:00Z" },
        evidence: "Trace",
        rationale: "Shared dependency",
        can_decide: false,
        decision: null
      }
    })
  )
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>
        {participants.renderExpanded({
          toolName: participants.toolName,
          resultBody: "",
          resultError: false,
          parsedResult: { request_id: 21, can_decide: true }
        })}
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByText("team/app")).toBeInTheDocument()
  expect(screen.getByText(/earlier comments, reviews and uploads/)).toBeInTheDocument()
  expect(screen.queryByRole("button", { name: "Accept" })).toBeNull()
  expect(String(fetch.mock.calls[0][0])).toContain("/incident_decisions/21")
})

it("identifies the incident behind each otherwise identical expansion before approval", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    const id = String(url).endsWith("/21") ? 7 : 8
    return jsonResponse({
      decision: {
        id: id + 14,
        action: "expand_audience",
        source: { display_id: `INC-${id}`, title: id === 7 ? "Checkout" : "Builds", web_path: `/incidents/INC-${id}` },
        proposal: { repository: "team/app", before: 2, after: 5, new_readers: 3 },
        requester: { actor_kind: "agent", user_id: 4, coworker_id: id + 10, created_at: "2026-01-01T12:00:00Z" },
        evidence: "Trace",
        rationale: "Shared dependency",
        can_decide: true,
        decision: null
      }
    })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>
        {[21, 22].map((id) => (
          <div key={id}>
            {participants.renderExpanded({ toolName: participants.toolName, resultBody: "", resultError: false, parsedResult: { request_id: id } })}
          </div>
        ))}
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByRole("link", { name: "INC-7 · Checkout" })).toHaveAttribute("href", "/incidents/INC-7")
  expect(await screen.findByRole("link", { name: "INC-8 · Builds" })).toHaveAttribute("href", "/incidents/INC-8")
  expect(screen.getByText(/Coworker #17 · Chat agent · User #4/)).toBeInTheDocument()
  expect(screen.getByText(/Coworker #18 · Chat agent · User #4/)).toBeInTheDocument()
  expect(screen.getAllByRole("button", { name: "Accept" })).toHaveLength(2)
})

it("withholds approval when the server omits the source incident", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ decision: { action: "expand_audience", can_decide: true } }))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>
        {participants.renderExpanded({ toolName: participants.toolName, resultBody: "", resultError: false, parsedResult: { request_id: 21 } })}
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByText("Incidents unavailable.")).toBeInTheDocument()
  expect(screen.queryByRole("button", { name: "Accept" })).toBeNull()
})

it("approves the shared resolution in chat using the viewer's current decision revision", async () => {
  const { default: card } = await import("./request_incident_decision")
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async () =>
    jsonResponse({
      decision: {
        id: 34,
        action: "resolve",
        revision: "current",
        source: { display_id: "INC-7", title: "Checkout", web_path: "/incidents/INC-7" },
        proposal: { verification: "Probes passed" },
        requester: { actor_kind: "agent", user_id: 3, created_at: "2026-01-01T12:00:00Z" },
        rationale: "Recovered",
        evidence: "Trace",
        can_decide: true,
        decision: null
      }
    })
  )
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>{card.renderExpanded({ toolName: card.toolName, resultBody: "", resultError: false, parsedResult: { request_id: 34 } })}</MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByText("Probes passed")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Accept" }))
  await waitFor(() => expect(fetch.mock.calls.find(([url]) => String(url).endsWith("/34/decide"))?.[1]?.body).toContain('"revision":"current"'))
})

it.each([related, list, read, search])("keeps stored $toolName excerpts out of chat cards", (card) => {
  const context = { toolName: card.toolName, resultBody: "Restricted symptom", resultError: false, parsedResult: { snippet: "Restricted symptom" } }
  render(<>{card.renderExpanded(context)}</>)
  expect(screen.getByText("Incidents")).toBeVisible()
  expect(screen.queryByText(/Restricted symptom/)).toBeNull()
})
