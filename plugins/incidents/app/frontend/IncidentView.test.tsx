import { mockViewportWidth } from "@app/test/app/viewport"
import { highlighterCacheStatsForTest, resetHighlighterCachesForTest } from "@app/lib/highlighter"
import { Timeline, useTimelineComposer } from "./Timeline"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { createMemoryRouter, Link, MemoryRouter, Route, RouterProvider, Routes } from "react-router-dom"
import { afterEach, expect, it, vi } from "vitest"
import { stubScrollIntoView } from "@app/test/app/domGlobals"
import { jsonResponse } from "@app/testSupport"
import { resetApiClientStateForTests } from "@app/api/clientTestState"
import Incidents from "./routes/Incidents"
import RepositoryIncidents from "./repo_tabs/RepositoryIncidents"
import IncidentPreviewCard from "./slugPreviewCards/INC.IncidentPreviewCard"

const incident = { display_id: "INC-7", title: "Delayed builds", level: "L2", web_path: "/incidents/INC-7" }

function TestTimeline() {
  const composer = useTimelineComposer()
  return <Timeline reference="INC-7" composer={composer} />
}

function visit(path: string) {
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={[path]}>
        <Routes>
          <Route path="/incidents" element={<Incidents />} />
          <Route path="/incidents/:id" element={<Incidents />} />
          <Route path="/repositories/:repositoryId/plugin/incidents" element={<RepositoryIncidents />} />
          <Route path="/preview" element={<IncidentPreviewCard id={7} />} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

afterEach(() => {
  vi.restoreAllMocks()
  resetApiClientStateForTests()
})

it("links the repository list to the stable reference", async () => {
  const fetch = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ incidents: [incident] }))
  visit("/repositories/3/plugin/incidents")
  expect(await screen.findByRole("link", { name: incident.title })).toHaveAttribute("href", incident.web_path)
  expect(String(fetch.mock.calls[0][0])).toContain("/api/v1/app/repositories/3/incidents")
})

it("shows the incident summary and returns from detail to the filtered repository page", async () => {
  const path = "/repositories/3/plugin/incidents?q=saved&offset=50"
  const row = { ...incident, state: "active", repository_slugs: ["acme/build"], lead_user_id: 8, last_activity_at: "2026-02-01T00:00:00Z" }
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    if (String(input).includes("/repositories/3/incidents")) return jsonResponse({ incidents: [row], next_offset: 100 })
    return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [], items: [] })
  })
  visit(path)
  const title = await screen.findByRole("link", { name: incident.title })
  expect(screen.getByText("Active")).toBeVisible()
  expect(screen.getByText("acme/build")).toBeVisible()
  expect(screen.getByText("Lead · User #8")).toBeVisible()
  expect(screen.getByText(/Last activity/)).toHaveAttribute("datetime", row.last_activity_at)
  expect(screen.getByRole("link", { name: "More results" })).toHaveAttribute("href", "/repositories/3/plugin/incidents?q=saved&offset=100")
  fireEvent.click(title)
  const back = await screen.findByRole("link", { name: "Incidents" })
  expect(back).toHaveAttribute("href", path)
  fireEvent.click(back)
  expect(await screen.findByRole("link", { name: incident.title })).toBeVisible()
})

it("returns from the repository report to the original list cursor", async () => {
  const path = "/repositories/3/plugin/incidents?before=94"
  const unknown = { seconds: null, unknown: 1 }
  const total = { incidents: 0, episodes: 0, recurrences: 0, impact: null, detection: unknown, recovery: unknown, mitigation: unknown }
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    if (!String(input).includes("report=1")) return jsonResponse({ incidents: [] })
    return jsonResponse({
      filter: { and: [] },
      group: "active",
      rows: [],
      counts: { active: 0 },
      offset: 0,
      page_size: 25,
      impact: { total, months: [], levels: [], areas: [] }
    })
  })
  visit(path)
  fireEvent.click(await screen.findByText("Incident views"))
  expect(screen.queryByRole("link", { name: "Filing requests" })).toBeNull()
  fireEvent.click(screen.getByRole("link", { name: "Response duties and impact" }))
  fireEvent.click(await screen.findByRole("link", { name: "Incidents" }))
  expect(await screen.findByRole("link", { name: "Latest" })).toBeVisible()
})

it("opens the source link form from a direct link", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ incidents: [] }))
  visit("/incidents?from=job&ref=4&link=1")
  expect(await screen.findByLabelText("Existing incident reference")).toBeVisible()
  expect(screen.queryByRole("button", { name: "File incident" })).toBeNull()
})

it("loads a readable alias and shows a planned objective", async () => {
  vi.spyOn(window, "fetch").mockResolvedValue(
    jsonResponse({
      incident: { ...incident, level: "L4", planned: true, objective: "Practice recovery", repositories: [] }
    })
  )
  visit("/incidents/practice")
  expect(await screen.findByText("Practice recovery")).toBeInTheDocument()
})

it("uses only the scoped preview endpoint and renders title markup as text", async () => {
  const title = "<b>Delayed builds</b>"
  const fetch = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse({ incident: { ...incident, title } }))
  visit("/preview")
  expect(await screen.findByText(title)).toBeInTheDocument()
  expect(String(fetch.mock.calls[0][0])).toContain("/api/v1/app/incidents/7/preview")
})

it("shows evidence to readers and sends only the displayed revision and decision for eligible humans", async () => {
  const scroll = stubScrollIntoView()
  const row = {
    id: 8,
    action: "resolve",
    revision: "checked",
    rationale: "Fixed",
    evidence: "Checks passed",
    requester: { user_id: 4, run_id: 22, created_at: "2026-01-01T00:00:00Z" },
    proposal: { verification: "Retested" },
    can_decide: true,
    can_withdraw: false,
    decision: null
  }
  const fetch = vi
    .spyOn(window, "fetch")
    .mockImplementation(async (url) =>
      jsonResponse(
        String(url).includes("incident_decisions")
          ? { decisions: [row, { ...row, id: 9, can_decide: false, evidence: "Read only" }], state: "active" }
          : { incident: { ...incident, repositories: [] } }
      )
    )
  visit("/incidents/INC-7#incident-decisions")
  const evidence = await screen.findByText("Checks passed")
  expect(scroll.mock.contexts).toContain(evidence.closest("section"))
  expect(screen.getByText("Read only")).toBeInTheDocument()
  expect(screen.getAllByRole("button", { name: /^(Accept|Deny)$/ })).toHaveLength(2)
  expect(screen.getByRole("button", { name: "Deny" })).toBeDisabled()
  fireEvent.click(screen.getByRole("button", { name: "Accept" }))
  await waitFor(() => {
    const call = fetch.mock.calls.find(([url]) => String(url).endsWith("/8/decide"))
    expect(JSON.parse(String(call?.[1]?.body))).toEqual({ outcome: "accepted", revision: "checked", reason: null })
  })
})

it("keeps pending filing actions available through the decisions anchor", async () => {
  stubScrollIntoView()
  const row = {
    id: 8,
    action: "file",
    revision: "pending",
    proposal: { title: "Delayed builds" },
    requester: { user_id: 4, actor_kind: "api_token", created_at: "2026-01-01T00:00:00Z" },
    can_decide: true
  }
  vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ decisions: [row] }))
  visit("/incidents#incident-decisions")
  expect(await screen.findByText("Delayed builds")).toBeVisible()
  expect(screen.getByText(/API token · User #4/)).toBeVisible()
  expect(screen.getByRole("button", { name: "Review and edit" })).toBeEnabled()
  expect(screen.getByRole("button", { name: "Dismiss" })).toBeDisabled()
})

it("pages through filing requests and resets the cursor for history", async () => {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (!String(url).includes("incident_decisions")) return jsonResponse({ incidents: [] })
    return jsonResponse({ decisions: [], next_before: String(url).includes("?") ? null : 17 })
  })
  visit("/incidents")
  expect(await screen.findByText("No incidents to show.")).toBeVisible()
  expect(screen.queryByRole("heading", { name: "Filing requests" })).toBeNull()
  fireEvent.click(screen.getByText("Incident views"))
  fireEvent.click(screen.getByRole("link", { name: "Filing requests" }))
  fireEvent.click(await screen.findByRole("button", { name: "Older requests" }))
  expect(await screen.findByRole("button", { name: "Latest" })).toBeInTheDocument()
  expect(fetch.mock.calls.some(([url]) => String(url).endsWith("incident_decisions?before=17"))).toBe(true)
  fireEvent.click(screen.getByRole("button", { name: "Filing history" }))
  expect(await screen.findByRole("heading", { name: "Filing history" })).toBeInTheDocument()
  expect(fetch.mock.calls.some(([url]) => String(url).endsWith("incident_decisions?history=1"))).toBe(true)
})

it("preselects the repository, previews matches, edits and files only the reviewed draft", async () => {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).endsWith("/options")) return jsonResponse({ user_id: 4, repositories: [{ id: 3, slug: "team/app" }] })
    if (String(url).endsWith("/preview"))
      return jsonResponse({
        revision: "checked",
        audience: { repositories: ["team/app"], readers: 8 },
        matches: [
          {
            ...incident,
            state: "active",
            active_report: true,
            reasons: ["symptom", "signed_lesson"],
            snippet: "Delayed runners",
            signed_lesson: "Check queue depth",
            review_path: incident.web_path + "?review=1#timeline"
          }
        ]
      })
    if (String(url).endsWith("/file")) return jsonResponse({ event: { result_incident_id: 7 } })
    return jsonResponse({ incidents: [], incident: { ...incident, repositories: [] } })
  })
  visit("/repositories/3/plugin/incidents")
  fireEvent.click(await screen.findByRole("button", { name: "File incident" }))
  expect(await screen.findByLabelText("team/app")).toBeChecked()
  fireEvent.change(screen.getByLabelText(/Title/), { target: { value: "Build delays" } })
  fireEvent.change(screen.getByLabelText(/Impact \*/), { target: { value: "Blocked" } })
  fireEvent.click(await screen.findByRole("button", { name: "Preview filing" }))
  expect(await screen.findByRole("link", { name: /INC-7/ })).toHaveAttribute("href", incident.web_path)
  expect(screen.getByText("Active report · Similar symptoms")).toBeVisible()
  expect(screen.getByText("Delayed runners")).toBeVisible()
  expect(screen.getByRole("link", { name: "Signed lesson" })).toHaveAttribute("href", incident.web_path + "?review=1#timeline")
  expect(screen.getByText(/Check queue depth/)).toBeVisible()
  expect(fetch.mock.calls.some(([url]) => String(url).endsWith("/file"))).toBe(false)
  fireEvent.click(screen.getByRole("button", { name: "Edit" }))
  fireEvent.change(screen.getByLabelText(/Title/), { target: { value: "Build queue stalled" } })
  fireEvent.click(await screen.findByRole("button", { name: "Preview filing" }))
  fireEvent.click(await screen.findByRole("button", { name: "File incident" }))
  await waitFor(() => {
    const call = fetch.mock.calls.find(([url]) => String(url).endsWith("/file"))
    expect(JSON.parse(String(call?.[1]?.body))).toMatchObject({
      revision: "checked",
      proposal: { title: "Build queue stalled", lead_user_id: 4, repository_ids: [3] }
    })
  })
})

it("switches to the scheduled migration and exercise fields", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ incidents: [], user_id: 4, repositories: [{ id: 3, slug: "team/app" }] }))
  visit("/incidents")
  fireEvent.click(await screen.findByRole("button", { name: "File incident" }))
  fireEvent.change(await screen.findByLabelText("Level"), { target: { value: "L4" } })
  expect(screen.getByText(/verify the cutover/)).toBeInTheDocument()
  fireEvent.change(screen.getByLabelText("Event type"), { target: { value: "exercise" } })
  expect(screen.getByText(/failure to simulate/)).toBeInTheDocument()
  expect(screen.queryByLabelText(/Impact \*/)).toBeNull()
  for (const label of [/Window opens/, /Window closes/, /Objective/, /Rollback plan/, /Success criteria/, /Abort conditions/]) {
    expect(screen.getByLabelText(label)).toBeRequired()
  }
})

it("shows prior history exposure and creates a shared request without approving it", async () => {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (String(url).includes("participants"))
      return jsonResponse(
        init?.method === "POST"
          ? { revision: "audience", before: 4, after: 6, new_readers: 2, repository: "example/web" }
          : {
              lead: "user-1",
              responders: [{ key: "user-1", name: "Alex" }],
              readers: 4,
              responding: true,
              subscribed: false,
              handovers: [],
              available: [{ id: 8, slug: "example/web" }]
            }
      )
    if (String(url).includes("incident_decisions")) return jsonResponse({ decisions: [] })
    return jsonResponse({ incident: { ...incident, repositories: [] } })
  })
  visit("/incidents/INC-7")
  fireEvent.click(await screen.findByRole("tab", { name: "Team" }))
  fireEvent.change(await screen.findByRole("combobox", { name: /Manage lead and repositories/ }), { target: { value: "expand_audience:8" } })
  fireEvent.change(screen.getByLabelText("Rationale"), { target: { value: "Shared API" } })
  fireEvent.change(screen.getByLabelText("Evidence"), { target: { value: "Trace" } })
  expect(screen.queryByText("Request confirmation")).not.toBeInTheDocument()
  fireEvent.click(screen.getByText("Preview audience"))
  expect(await screen.findByText(/4 → 6 readers · 2 new/)).toBeInTheDocument()
  expect(screen.getByText(/earlier comments, reviews and uploads/)).toBeInTheDocument()
  fireEvent.click(screen.getByText("Request confirmation"))
  await waitFor(() => {
    const request = fetch.mock.calls.find(([url, init]) => String(url).endsWith("incident_decisions") && init?.method === "POST")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({
      incident_id: "INC-7",
      preview_revision: "audience",
      operation: "expand_audience",
      proposal: { repository_id: 8 }
    })
  })
  expect(fetch.mock.calls.some(([url]) => String(url).endsWith("/decide"))).toBe(false)
})

it("links subscription updates to their incidents", async () => {
  const source = { ...incident, created_at: "2026-01-01T12:00:00Z" }
  const updates = [
    { ...source, action: "handover", outcome: null },
    { ...source, action: "resolve", outcome: "accepted" }
  ]
  vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ incidents: [], decisions: [], updates }))
  visit("/incidents?q=saved&offset=50")
  fireEvent.click(await screen.findByText("Incident views"))
  expect(screen.queryByText(/Lead changed/)).toBeNull()
  fireEvent.click(screen.getByRole("link", { name: "Recent updates" }))
  expect(await screen.findByText("Lead changed", { exact: false })).toBeInTheDocument()
  expect(screen.getByRole("link", { name: "Incidents" })).toHaveAttribute("href", "/incidents?q=saved&offset=50")
  expect(screen.getByText(/Resolve incident · Accepted/)).toBeInTheDocument()
  expect(screen.getAllByRole("link", { name: /INC-7 · Delayed builds/ })[0]).toHaveAttribute("href", incident.web_path)
})

it("pins findings separately from hypotheses and requests resolution against the displayed version", async () => {
  const live = {
    state: "mitigated",
    peak_level: "L1",
    version: 4,
    revision: "seen",
    readers: 3,
    responding: true,
    fields: { summary: "Rollback applied", hypotheses: "Stale cache" },
    intervals: [{ started_at: null }]
  }
  const fetch = vi
    .spyOn(window, "fetch")
    .mockImplementation(async (url) =>
      jsonResponse(String(url).includes("incident_decisions") ? { decisions: [] } : { incident: { ...incident, repositories: [], response: live } })
    )
  visit("/incidents/INC-7")
  expect(await screen.findByText(/Mitigated/)).toBeInTheDocument()
  expect(screen.getByText("Peak L1")).toBeVisible()
  expect(screen.getByText("Response revision 4")).toBeInTheDocument()
  expect(screen.getByText("Hypotheses").nextElementSibling).toHaveTextContent("Stale cache")
  expect(screen.getByText("Verified findings and current work").nextElementSibling).toHaveTextContent("Rollback applied")
  expect(screen.getByText(/Unknown time – Ongoing/)).toBeInTheDocument()
  fireEvent.click(await screen.findByLabelText("Response actions"))
  fireEvent.click(screen.getByRole("button", { name: "Resolve incident" }))
  for (const [label, value] of Object.entries({
    "Impact ended": "2026-01-01T12:00",
    Verification: "Retested",
    "Remaining risks": "None",
    Rationale: "Restored",
    Evidence: "Trace"
  })) {
    fireEvent.change(screen.getByLabelText(label), { target: { value } })
  }
  fireEvent.click(screen.getByRole("button", { name: "Request confirmation" }))
  await waitFor(() => {
    const call = fetch.mock.calls.find(([url]) => String(url).endsWith("/response"))
    expect(JSON.parse(String(call?.[1]?.body))).toMatchObject({ operation: "resolve", revision: "seen", proposal: { verification: "Retested", risks: "None" } })
  })
  expect(fetch.mock.calls.some(([url]) => String(url).endsWith("/decide"))).toBe(false)
})

it("edits findings without resending long mitigated impact or an invalid stored next update", async () => {
  const live = {
    state: "mitigated",
    peak_level: "L2",
    version: 2,
    revision: "seen",
    readers: 3,
    responding: true,
    fields: { next_update: "   " },
    intervals: []
  }
  const impact = "x".repeat(16001)
  const fetch = vi
    .spyOn(window, "fetch")
    .mockImplementation(async (url) =>
      jsonResponse(String(url).includes("incident_decisions") ? { decisions: [] } : { incident: { ...incident, impact, repositories: [], response: live } })
    )
  visit("/incidents/INC-7")
  fireEvent.click(await screen.findByRole("button", { name: "Update response" }))
  expect(screen.getByLabelText("Next update")).toHaveValue("")
  expect(screen.getByLabelText("Impact")).toHaveValue(impact)
  fireEvent.change(screen.getByLabelText("Verified findings and current work"), { target: { value: "Recovery confirmed" } })
  fireEvent.change(screen.getByLabelText("Rationale"), { target: { value: "New results" } })
  fireEvent.change(screen.getByLabelText("Evidence"), { target: { value: "Trace" } })
  fireEvent.click(screen.getByRole("button", { name: "Save response" }))
  await waitFor(() => {
    const call = fetch.mock.calls.find(([url]) => String(url).endsWith("/response"))
    expect(JSON.parse(String(call?.[1]?.body)).proposal).toEqual({ summary: "Recovery confirmed" })
  })
})

it("shows the audience, links evidence, and replies to a Markdown entry as a reader", async () => {
  const item = { entry_id: 11, version: 0, operation: "comment", body: "**Reproduced**", user_id: 4, occurred_at: "2026-01-01T12:00:00Z" }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).includes("/timeline")) return jsonResponse({ items: [item], readers: 3 })
    return jsonResponse({
      incident: { ...incident, repositories: [], response: { state: "active", fields: { evidence: "timeline:11" }, intervals: [] } },
      decisions: []
    })
  })
  visit("/incidents/INC-7")
  expect(await screen.findByText("Reproduced")).toHaveProperty("tagName", "STRONG")
  expect(screen.getByRole("link", { name: "timeline:11" })).toHaveAttribute("href", "?entry=11#timeline")
  expect(screen.queryByRole("button", { name: "Highlight" })).not.toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Reply" }))
  expect(screen.getByText(/all 3 readers/)).toBeInTheDocument()
  fireEvent.change(screen.getByLabelText(/Markdown/), { target: { value: "Investigating" } })
  fireEvent.click(screen.getByRole("button", { name: "Comment" }))
  await waitFor(() => expect(fetch.mock.calls.some(([, init]) => String(init?.body).includes('"parent_id":11'))).toBe(true))
})

it("keeps an unsent event and the current digest page when toggling a highlight", async () => {
  const item = { entry_id: 2, operation: "event", body: "Recovered", user_id: 4, occurred_at: "2026-01-01T12:00:00Z" }
  let version = 0
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (_, init) => {
    if (init?.method === "POST") return jsonResponse({ entry_id: 2, version: ++version })
    return jsonResponse({ readers: 2, responding: true, items: [{ ...item, version, highlighted: version === 1 }] })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={["/incidents/INC-7?digest=1&cursor=100/0/3"]}>
        <TestTimeline />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.click(await screen.findByRole("button", { name: /Record event/ }))
  const text = "Still checking payment retries"
  fireEvent.change(await screen.findByLabelText(/Markdown/), { target: { value: text } })
  for (const [action, next] of [
    ["Highlight", "Remove highlight"],
    ["Remove highlight", "Highlight"]
  ]) {
    fireEvent.click(screen.getByRole("button", { name: action }))
    expect(await screen.findByRole("button", { name: next })).toBeEnabled()
    expect(screen.getByLabelText(/Markdown/)).toHaveValue(text)
    expect(screen.getByRole("combobox", { name: "Timeline" })).toHaveValue("digest")
    expect(String(fetch.mock.calls.at(-1)?.[0])).toContain("digest=1&before=100%2F0%2F3")
  }
})

it.each([false, true])("locks only the edited reply's highlight control until cancel (highlighted %s)", async (highlighted) => {
  const client = new QueryClient()
  const parent = { entry_id: 2, version: 0, operation: "comment", body: "Parent", user_id: 4, occurred_at: "2026-01-01T12:00:00Z" }
  const reply = { ...parent, entry_id: 3, parent_id: 2, body: "Checking", editable: true, highlighted }
  let redacted = false
  vi.spyOn(window, "fetch").mockImplementation(async () =>
    jsonResponse({
      responding: true,
      readers: 2,
      items: [{ ...parent, highlighted: !highlighted }, redacted ? { ...reply, version: 1, body: null, editable: false } : reply]
    })
  )
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <TestTimeline />
      </MemoryRouter>
    </QueryClientProvider>
  )
  const toggle = () => screen.getByRole("button", { name: highlighted ? "Remove highlight" : "Highlight" })
  fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
  const text = "Checking. Follow-up in progress."
  fireEvent.change(screen.getByLabelText(/Markdown/), { target: { value: text } })
  expect(toggle()).toBeDisabled()
  expect(screen.getByRole("button", { name: highlighted ? "Highlight" : "Remove highlight" })).toBeEnabled()
  fireEvent.click(toggle())
  expect(screen.getByLabelText(/Markdown/)).toHaveValue(text)
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }))
  expect(toggle()).toBeEnabled()

  fireEvent.click(screen.getByRole("button", { name: "Edit" }))
  redacted = true
  await client.invalidateQueries({ queryKey: ["incidents", "timeline"] })
  expect(await screen.findByText("Content redacted")).toBeInTheDocument()
  expect(screen.queryByLabelText(/Markdown/)).not.toBeInTheDocument()
})

it("removes current and previous text from the page and query cache after confirmed redaction", async () => {
  const client = new QueryClient()
  resetHighlighterCachesForTest()
  const item = { entry_id: 12, version: 1, operation: "comment", user_id: 4, occurred_at: "2026-01-01T12:00:00Z" }
  let removed = false
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (_, init) => {
    if (init?.method === "POST") {
      removed = true
      return jsonResponse({ entry_id: 12, version: 2 })
    }
    return jsonResponse({
      readers: 2,
      can_redact: true,
      responding: true,
      items: removed
        ? [{ ...item, body: null }]
        : [
            { ...item, body: "```ruby\nSensitive text\n```" },
            { operation: "edit", target_id: 12, previous_body: "```js\nEarlier text\n```", user_id: 4, occurred_at: item.occurred_at }
          ]
    })
  })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <TestTimeline />
      </MemoryRouter>
    </QueryClientProvider>
  )
  expect(await screen.findByText("Sensitive text")).toBeInTheDocument()
  expect(screen.getByText("Earlier text").tagName).toBe("CODE")
  expect(highlighterCacheStatsForTest().entries).toBe(0)
  fireEvent.click(screen.getByRole("button", { name: "Redact" }))
  const confirmation = screen.getByRole("combobox", { name: /Permanently erase/ }).closest("form")
  expect(confirmation).toHaveTextContent("#12")
  expect(confirmation).toHaveTextContent(new Date(item.occurred_at).toLocaleString())
  expect(confirmation).not.toHaveTextContent(/Sensitive text|Earlier text/)
  fireEvent.change(screen.getByRole("combobox", { name: /Permanently erase/ }), { target: { value: "secret" } })
  fireEvent.click(screen.getAllByRole("button", { name: "Redact" })[0])
  expect(await screen.findByText("Content redacted")).toBeInTheDocument()
  expect(JSON.parse(String(fetch.mock.calls.find(([, init]) => init?.method === "POST")?.[1]?.body))).toEqual({
    operation: "redact",
    entry_id: 12,
    version: 1,
    reason: "secret"
  })
  expect(JSON.stringify(client.getQueriesData({ queryKey: ["incidents"] }))).not.toMatch(/Sensitive text|Earlier text/)
})

it("retains the pasted screenshot and retry key after an interrupted comment upload", async () => {
  const attempts: FormData[] = []
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (init?.method === "POST") {
      expect(String(url)).toContain("/INC-7/media")
      attempts.push(init.body as FormData)
      if (attempts.length === 1) return new Response("", { status: 503 })
    }
    return jsonResponse({ readers: 2, items: [] })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>
        <TestTimeline />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.click(await screen.findByRole("tab", { name: "Comments" }))
  const input = await screen.findByLabelText(/Markdown/)
  fireEvent.change(input, { target: { value: "Network trace" } })
  const screenshot = new File(["png"], "trace.png", { type: "image/png" })
  fireEvent.paste(input, { clipboardData: { files: [screenshot] } })
  expect(screen.getByText("trace.png")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Comment" }))
  expect(await screen.findByRole("alert")).toHaveTextContent("Could not attach")
  expect(input).toHaveValue("Network trace")
  fireEvent.click(screen.getByRole("button", { name: "Comment" }))
  await waitFor(() => expect(attempts).toHaveLength(2))
  expect(attempts[1].get("body")).toBe("Network trace")
  expect(attempts[1].get("payload")).toBe(screenshot)
  expect(attempts[1].get("idempotency_key")).toBeTruthy()
  expect(attempts[1].get("idempotency_key")).toBe(attempts[0].get("idempotency_key"))
})

it("shows one responsive media card per upload, links to its source and accepts a direct drop", async () => {
  const item = {
    id: 4,
    entry_id: 9,
    caption: "Observed spike",
    content_type: "image/png",
    filename: "x".repeat(150) + ".png",
    byte_size: 123,
    user_id: 1,
    recorded_at: "2026-01-01T12:00:00Z"
  }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => jsonResponse({ readers: 2, items: String(url).includes("/media") ? [item] : [] }))
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>
        <TestTimeline />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.change(await screen.findByRole("combobox", { name: "Timeline" }), { target: { value: "media" } })
  const image = await screen.findByRole("img")
  expect(screen.getByText("1 KiB")).toBeInTheDocument()
  expect(image).toHaveAttribute("src", "/api/v1/app/incidents/INC-7/media/4?preview=1")
  expect(image.closest("ol")).toHaveClass("grid-cols-1")
  expect(image.closest("li")).toHaveClass("min-w-0", "[overflow-wrap:anywhere]")
  expect(screen.getByText("Observed spike")).toBeInTheDocument()
  expect(screen.getByRole("link", { name: /Download/ })).toHaveAttribute("href", "/api/v1/app/incidents/INC-7/media/4")
  expect(screen.getByRole("link", { name: "View source entry" })).toHaveAttribute("href", "?entry=9#timeline")
  const caption = screen.getByLabelText("Caption")
  fireEvent.change(caption, { target: { value: "Recording" } })
  fireEvent.drop(caption, { dataTransfer: { files: [new File(["clip"], "recording.mp4")] } })
  fireEvent.click(screen.getByRole("button", { name: "Attach file" }))
  await waitFor(() => expect(fetch.mock.calls.some(([, init]) => init?.body instanceof FormData && init.body.get("body") === "Recording")).toBe(true))
})

it("scrolls to the source comment when its thread loads and stays put on refresh", async () => {
  const scroll = stubScrollIntoView()
  const client = new QueryClient()
  const source = { entry_id: 9, operation: "comment", body: "Observed spike", user_id: 1, occurred_at: "2026-01-01T12:00:00Z" }
  const reply = { ...source, entry_id: 10, parent_id: 9, body: "Investigating" }
  vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ readers: 2, items: [source, reply] }))
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/incidents/INC-7?entry=9#timeline"]}>
        <TestTimeline />
      </MemoryRouter>
    </QueryClientProvider>
  )
  const row = (await screen.findByText("Observed spike")).closest("li")
  expect(screen.getByRole("tab", { name: "Comments", selected: true })).toBeVisible()
  expect(scroll.mock.contexts).toEqual([row])
  await client.invalidateQueries({ queryKey: ["incidents"] })
  expect(scroll).toHaveBeenCalledTimes(1)
})

it("retries the same reply upload after a lost response and failed incident refreshes", async () => {
  const client = new QueryClient()
  const attempts: FormData[] = []
  const failed = new Set<string>()
  let offline = false
  let revoked = false
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    const path = String(url).split("?")[0]
    if (init?.method === "POST") {
      attempts.push(init.body as FormData)
      if (attempts.length === 1) {
        offline = true
        throw new TypeError("Response lost")
      }
      return jsonResponse({ media_id: 4, entry_id: 9 })
    }
    if (offline) {
      failed.add(path)
      throw new TypeError("Offline")
    }
    if (revoked) return new Response("", { status: 404 })
    if (path.endsWith("/timeline"))
      return jsonResponse({ readers: 2, items: [{ entry_id: 8, operation: "comment", body: "Original", user_id: 1, occurred_at: "2026-01-01T12:00:00Z" }] })
    return jsonResponse({ incident: { ...incident, repositories: [] } })
  })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[incident.web_path]}>
        <Routes>
          <Route path="/incidents/:id" element={<Incidents />} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.click(await screen.findByRole("button", { name: "Reply" }))
  const input = screen.getByLabelText(/Markdown/)
  const file = new File(["png"], "plot.png", { type: "image/png" })
  fireEvent.change(input, { target: { value: "Trace" } })
  fireEvent.paste(input, { clipboardData: { files: [file] } })
  fireEvent.click(screen.getByRole("button", { name: "Comment" }))
  await waitFor(() => expect(screen.queryByText(incident.title)).not.toBeInTheDocument())
  expect(failed.has("/api/v1/app/incidents/INC-7")).toBe(true)
  expect(failed.has("/api/v1/app/incidents/INC-7/timeline")).toBe(true)
  offline = false
  await client.invalidateQueries({ queryKey: ["incidents"] })
  expect(await screen.findByLabelText(/Markdown/)).toHaveValue("Trace")
  expect(screen.getByText("plot.png")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Comment" }))
  await waitFor(() => expect(attempts).toHaveLength(2))
  expect(attempts[1].get("payload")).toBe(file)
  expect(attempts[1].get("parent_id")).toBe("8")
  expect(attempts[1].get("body")).toBe("Trace")
  expect(attempts[1].get("idempotency_key")).toBeTruthy()
  expect(attempts[1].get("idempotency_key")).toBe(attempts[0].get("idempotency_key"))
  await waitFor(() => expect(screen.queryByText("plot.png")).not.toBeInTheDocument())
  revoked = true
  await client.invalidateQueries({ queryKey: ["incidents"] })
  await waitFor(() => expect(screen.queryByText(incident.title)).not.toBeInTheDocument())
  expect(screen.queryByText("Original")).not.toBeInTheDocument()
  expect(screen.queryByLabelText(/Markdown/)).not.toBeInTheDocument()
})

it("discards the pending attachment when navigating to a different incident", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    const id = String(url).includes("INC-8") ? "INC-8" : "INC-7"
    return jsonResponse({ incident: { ...incident, display_id: id, title: id, repositories: [] }, readers: 2, items: [] })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter initialEntries={[incident.web_path]}>
        <Link to="/incidents/INC-8">Next incident</Link>
        <Routes>
          <Route path="/incidents/:id" element={<Incidents />} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.click(await screen.findByRole("tab", { name: "Comments" }))
  const input = await screen.findByLabelText(/Markdown/)
  fireEvent.change(input, { target: { value: "Private trace" } })
  fireEvent.paste(input, { clipboardData: { files: [new File(["png"], "private.png")] } })
  expect(screen.getByText("private.png")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("link", { name: "Next incident" }))
  await screen.findByRole("heading", { name: "INC-8" })
  fireEvent.click(await screen.findByRole("tab", { name: "Comments" }))
  expect(await screen.findByLabelText(/Markdown/)).toHaveValue("")
  expect(screen.queryByText("private.png")).not.toBeInTheDocument()
})

it.each([
  [1, 0, /only reader of INC-7 \(0 outside the chat\)/],
  [5, 2, /5 readers of INC-7, including 2 outside/]
] as const)("previews a screenshot for %i readers and sends only identifiers and revision after confirmation", async (readers, outside, audience) => {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const url = String(input)
    if (url.endsWith("/chat")) return jsonResponse({ group_id: 8, title: "Operations" })
    if (url.endsWith("/messages")) return jsonResponse({ messages: [{ id: 3, excerpt: "Private note", images: [[4, "chart.png"]] }] })
    if (url.endsWith("/chat/preview"))
      return jsonResponse({
        body: "Author · chart.png",
        image: "data:image/png;base64,AA==",
        destination: "INC-7",
        revision: "current",
        readers,
        outside_chat: outside
      })
    if (url.endsWith("/promote")) return jsonResponse({ entry_id: 1 })
    return jsonResponse({ incident: { ...incident, repositories: [] }, items: [], decisions: [], responders: [], handovers: [] })
  })
  visit("/incidents/INC-7")
  fireEvent.click(await screen.findByRole("tab", { name: "Team" }))
  fireEvent.click(await screen.findByText("Group chat"))
  fireEvent.click(await screen.findByText("Select evidence"))
  fireEvent.click(await screen.findByText(/Preview evidence · chart.png/))
  expect(await screen.findByText(audience)).toBeInTheDocument()
  expect(screen.getByRole("img", { name: "Preview evidence" })).toHaveAttribute("src", "data:image/png;base64,AA==")
  expect(screen.queryByText("Private note")).not.toBeInTheDocument()
  const writes = () => fetch.mock.calls.filter(([url]) => String(url).endsWith("/promote"))
  expect(writes()).toHaveLength(0)
  fireEvent.click(screen.getByText("Confirm and share"))
  await waitFor(() => expect(writes()).toHaveLength(1))
  expect(JSON.parse(String(writes()[0][1]?.body))).toEqual({ message_id: 3, attachment_id: 4, revision: "current", confirmed: true })
})

it("separates suspected causes from investigations and sends only the selected link for removal", async () => {
  const author = { actor_kind: "human", user_id: 3 }
  const row = { author, created_at: "2026-01-01T00:00:00Z", target_type: "job", target: { title: "Change", path: "/jobs/3" } }
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    if (String(input).endsWith("/work"))
      return jsonResponse({
        responding: true,
        relations: { job: ["primary", "evidence"] },
        incoming: [],
        links: [
          { ...row, id: 42, relationship: "primary", certainty: "suspected" },
          { ...row, id: 43, relationship: "investigated" }
        ]
      })
    return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [], items: [] })
  })
  visit("/incidents/INC-7?work=1")
  expect(await screen.findByText(/Suspected/)).toBeInTheDocument()
  expect(screen.getByText(/Investigation/)).toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "Unlink Job · Change Primary cause" }))
  await waitFor(() =>
    expect(fetch.mock.calls.some(([url, init]) => String(url).endsWith("/work/unlink") && JSON.parse(String(init?.body)).link_id === 42)).toBe(true)
  )
})

it("distinguishes failures of the same step in links and unlink controls", async () => {
  const failures = [
    { id: 51, ref: 8, outcome: "timed out" },
    { id: 52, ref: 9, outcome: "assertion failed" }
  ]
  const links = failures.map(({ id, ref, outcome }) => ({
    id,
    author: { actor_kind: "human", user_id: 3 },
    created_at: "2026-01-01T00:00:00Z",
    target_type: "failure",
    target_ref: String(ref),
    relationship: "detected",
    target: { title: `#${ref} · Checkout health · health · ${outcome}`, path: `/monitors/4#failure-${ref}` }
  }))
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    if (String(input).endsWith("/work")) return jsonResponse({ responding: true, relations: { job: ["evidence"], failure: ["detected"] }, incoming: [], links })
    return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [], items: [] })
  })
  visit("/incidents/INC-7?work=1")
  for (const { target } of links) {
    const name = "Monitor Failure · " + target.title
    expect(await screen.findByRole("link", { name })).toHaveAttribute("href", target.path)
    expect(screen.getByRole("button", { name: `Unlink ${name} Detection` })).toBeEnabled()
  }
  fireEvent.click(screen.getByRole("button", { name: /Unlink Monitor Failure · #9 / }))
  await waitFor(() =>
    expect(fetch.mock.calls.some(([url, init]) => String(url).endsWith("/work/unlink") && JSON.parse(String(init?.body)).link_id === 52)).toBe(true)
  )
})

it("previews the selected incident and audience difference before explicit merge confirmation", async () => {
  const live = { state: "active", peak_level: "L2", version: 1, revision: "seen", readers: 3, responding: true, fields: {}, intervals: [] }
  const target = { display_id: "INC-8", title: "Build queue", web_path: "/incidents/INC-8" }
  const row = {
    id: 9,
    action: "merge",
    revision: "both",
    rationale: "Same outage",
    evidence: "Probe",
    requester: { user_id: 1, created_at: "2026-01-01T00:00:00Z" },
    proposal: { canonical: target.display_id, canonical_title: target.title, different_audience: true },
    can_decide: true
  }
  let requested = false
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).endsWith("/response")) {
      requested = true
      return jsonResponse({ request_id: 9 })
    }
    if (String(url).includes("incident_decisions"))
      return jsonResponse({ decisions: requested ? [{ ...row, id: 10, action: "resolve", proposal: {}, can_decide: false }, row] : [] })
    return jsonResponse({ incident: { ...incident, repositories: [], response: live, matches: [target] } })
  })
  visit(incident.web_path)
  fireEvent.click(await screen.findByLabelText("Response actions"))
  fireEvent.click(await screen.findByRole("button", { name: "Merge duplicate" }))
  expect(screen.getByRole("link", { name: "INC-8 · Build queue" })).toHaveAttribute("href", target.web_path)
  for (const [label, value] of Object.entries({ "Incident to keep": "INC-8", Rationale: "Same outage", Evidence: "Probe" })) {
    fireEvent.change(screen.getByLabelText(label), { target: { value } })
  }
  fireEvent.click(screen.getByRole("button", { name: "Request confirmation" }))
  const warning = await screen.findByText(/The audiences differ/)
  const preview = screen.getByRole("dialog", { name: "Decisions" })
  expect(preview).toContainElement(warning)
  expect(preview).toContainElement(screen.getByRole("button", { name: "Confirm merge" }))
  expect(fetch.mock.calls.some(([url]) => String(url).endsWith("/decide"))).toBe(false)
  fireEvent.click(screen.getByRole("button", { name: "Confirm merge" }))
  await waitFor(() => {
    const call = fetch.mock.calls.find(([url]) => String(url).endsWith("/9/decide"))
    expect(JSON.parse(String(call?.[1]?.body))).toMatchObject({ outcome: "accepted", revision: "both" })
  })
})

it("keeps All entries on the original incident after opening a merged thread link", async () => {
  stubScrollIntoView()
  const entry = { entry_id: 9, operation: "comment", user_id: 1, occurred_at: "2026-01-01T12:00:00Z", body: "Original thread" }
  vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    const path = String(url)
    if (path.endsWith("/old-name")) return jsonResponse({ redirect_to: incident.web_path })
    if (path.endsWith("/old-name?source=1")) {
      return jsonResponse({ incident: { ...incident, display_id: "INC-3", merged: true, canonical: incident, repositories: [], title: "Original report" } })
    }
    if (path.includes("/INC-3/timeline")) {
      const earlier = { ...entry, entry_id: 8, body: "Earlier observation" }
      return jsonResponse({ readers: 2, items: path.includes("entry_id=9") ? [entry] : [entry, earlier] })
    }
    return jsonResponse({ incident: { ...incident, repositories: [] }, items: [], decisions: [] })
  })
  visit("/incidents/old-name?entry=9#timeline")
  expect(await screen.findByText("Original thread")).toBeInTheDocument()
  fireEvent.click(screen.getByRole("button", { name: "All entries" }))
  expect(await screen.findByText("Earlier observation")).toBeInTheDocument()
  expect(screen.getByRole("heading", { name: "Original report" })).toBeInTheDocument()
})

it("replaces an old slug and keeps an explicit path back to the original history", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    if (String(url).endsWith("/old-name")) return jsonResponse({ redirect_to: incident.web_path })
    return jsonResponse({
      incident: { ...incident, repositories: [], sources: [{ display_id: "INC-3", title: "Earlier report", web_path: "/incidents/INC-3" }] }
    })
  })
  visit("/incidents/old-name")
  expect(await screen.findByRole("link", { name: /Earlier report/ })).toHaveAttribute("href", "/incidents/INC-3?source=1")
})

it("keeps cancelled preventive work visible and accepts a reasoned risk decision", async () => {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    if (String(input).endsWith("/work"))
      return jsonResponse({
        responding: true,
        relations: { job: ["evidence"] },
        incoming: [],
        links: [],
        owners: [[8, "Dana"]],
        follow_ups: [{ id: 2, link_id: 42, job_id: 77, owner_user_id: 8, status: "cancelled", due_on: "2026-01-03", overdue: true, decision_needed: true }]
      })
    return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [], items: [] })
  })
  visit("/incidents/INC-7?work=1")
  expect(await screen.findByText("Cancelled")).toBeInTheDocument()
  expect(screen.getByText(/Overdue/)).toBeInTheDocument()
  expect(screen.getByText(/Dana/, { selector: "p" })).toHaveTextContent("2026-01-03")
  fireEvent.click(screen.getByText("Edit follow-up"))
  const form = screen.getByText("Edit follow-up").parentElement!
  fireEvent.change(within(form).getByLabelText("Decision"), { target: { value: "accepted_risk" } })
  fireEvent.change(within(form).getByLabelText("Rationale"), { target: { value: "Limited exposure" } })
  fireEvent.click(within(form).getByText("Save decision"))
  await waitFor(() =>
    expect(fetch.mock.calls.find(([url]) => String(url).endsWith("/work/disposition"))?.[1]?.body).toEqual(
      JSON.stringify({ link_id: 42, disposition: "accepted_risk", rationale: "Limited exposure" })
    )
  )
})

it("links an already filed preventive Job before offering a replacement", async () => {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    if (String(input).endsWith("/work"))
      return jsonResponse({
        responding: true,
        relations: { job: ["prevents"] },
        incoming: [],
        links: [],
        owners: [],
        follow_ups: [{ id: 9, link_id: null, job_id: 77, status: "cancelled", decision_needed: true, needs_attachment: true }]
      })
    return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [], items: [] })
  })
  visit("/incidents/INC-7?work=1")
  const attach = await screen.findByRole("button", { name: "Link filed Job" })
  expect(screen.queryByText("Edit follow-up")).not.toBeInTheDocument()
  fireEvent.click(attach)
  await waitFor(() =>
    expect(fetch.mock.calls.find(([url]) => String(url).endsWith("/work/disposition"))?.[1]?.body).toEqual(
      JSON.stringify({ disposition: "attach", follow_up_id: 9 })
    )
  )
})

it("saves a prevention lesson and requests signature for the displayed draft and decision", async () => {
  const version = {
    id: 24,
    signed: false,
    fields: { lesson: "Exercise every path", safeguards: "Cap retries" },
    rationale: "Prevent overload",
    evidence: "Queue trace",
    actor: { user_id: 8, actor_kind: "human", created_at: "2026-01-01T12:00:00Z" }
  }
  let saved = false
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    if (String(input).endsWith("/review/request")) return jsonResponse({ request_id: 25 })
    if (String(input).endsWith("/review")) {
      if (init?.method === "POST") {
        saved = true
        return jsonResponse({ request_id: 24 })
      }
      return jsonResponse({
        revision: saved ? "next" : "first",
        editable: true,
        versions: saved ? [version] : [],
        current_id: saved ? 24 : null,
        required: ["lesson"],
        suggestions: [],
        readers: 2,
        choices: [4],
        owners: [],
        follow_ups: [{ id: 4, status: "no_action", rationale: "Already fixed" }]
      })
    }
    return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [], items: [] })
  })
  visit("/incidents/INC-7?review=1")
  fireEvent.click(await screen.findByRole("button", { name: "Review draft" }))
  for (const [name, value] of Object.entries({
    "Lesson for future changes": version.fields.lesson,
    Safeguards: version.fields.safeguards,
    Rationale: version.rationale,
    Evidence: version.evidence
  })) {
    fireEvent.change(screen.getByLabelText(new RegExp(name)), { target: { value } })
  }
  fireEvent.click(screen.getByRole("button", { name: "Save draft" }))
  expect(await screen.findByText(version.fields.lesson)).toBeInTheDocument()
  const body = (suffix: string) =>
    JSON.parse(String(fetch.mock.calls.find(([url, init]) => String(url).endsWith(suffix) && init?.method === "POST")?.[1]?.body))
  expect(body("/review").payload).toMatchObject({ revision: "first", fields: version.fields })
  fireEvent.change(screen.getByLabelText("Follow-up"), { target: { value: "4" } })
  fireEvent.click(screen.getByRole("button", { name: "Request sign-off for draft #24" }))
  await waitFor(() => expect(body("/review/request").payload).toMatchObject({ revision: "next", review_revision: 24, follow_up_id: 4 }))
})

it("requires acknowledgement of a restricted follow-up before signing the displayed revision", async () => {
  const row = {
    id: 84,
    action: "sign_off",
    revision: "saved",
    proposal: { follow_up: "restricted" },
    requester: { user_id: 8, actor_kind: "human", created_at: "2026-01-01T12:00:00Z" },
    can_decide: true,
    decision: null,
    rationale: "Review complete",
    evidence: "Trace"
  }
  const fetch = vi
    .spyOn(window, "fetch")
    .mockImplementation(async () => jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [row], items: [] }))
  visit("/incidents/INC-7")
  fireEvent.click(await screen.findByRole("button", { name: "Review request" }))
  const sign = await screen.findByRole("button", { name: "Sign off on review" })
  expect(screen.getByText(/Restricted follow-up\. Its details/)).toBeInTheDocument()
  expect(sign).toBeDisabled()
  fireEvent.click(screen.getByRole("checkbox", { name: /my signature also covers/ }))
  fireEvent.click(sign)
  await waitFor(() => {
    const request = fetch.mock.calls.find(([url]) => String(url).endsWith("/84/decide"))
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ revision: "saved", outcome: "accepted", acknowledge_restricted: true })
  })
})

it("identifies workflow runs and API token owners in review draft history", async () => {
  const draft = { signed: false, fields: { lesson: "Monitor the queue" } }
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    if (!String(input).endsWith("/review")) return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [], items: [] })
    return jsonResponse({
      current_id: 24,
      versions: [
        { ...draft, id: 24, actor: { user_id: 8, actor_kind: "agent", run_id: 51, created_at: "2026-01-01T12:00:00Z" } },
        { ...draft, id: 23, actor: { user_id: 4, actor_kind: "api_token", run_id: null, created_at: "2026-01-01T11:00:00Z" } }
      ],
      required: ["lesson"],
      owners: [],
      follow_ups: []
    })
  })
  visit("/incidents/INC-7?review=1#timeline")
  expect(await screen.findByText(/Review draft #23 · API token · User #4/)).toBeVisible()
  expect(screen.getByText(/Review draft #24 · Agent · Run #51 · User #8/)).toBeVisible()
})

it("opens older review versions on demand and returns to the latest draft", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const url = String(input)
    const older = url.endsWith("/review?before=24")
    if (!older && !url.endsWith("/review")) return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [], items: [] })
    return jsonResponse({
      current_id: 24,
      next_before: older ? null : 24,
      versions: [
        {
          id: older ? 19 : 24,
          signed: older,
          fields: { lesson: older ? "Check the original queue" : "Exercise every path" },
          actor: { user_id: 8, actor_kind: "human", created_at: "2026-01-01T12:00:00Z" }
        }
      ],
      required: ["lesson"],
      owners: [],
      follow_ups: []
    })
  })
  const scroll = stubScrollIntoView()
  visit("/incidents/INC-7?review=1#timeline")
  expect(await screen.findByText("Exercise every path")).toBeVisible()
  expect(scroll.mock.contexts).toContain(screen.getByRole("heading", { name: "Review" }).closest("section"))
  fireEvent.click(screen.getByRole("button", { name: "Older versions" }))
  expect(await screen.findByText("Check the original queue")).toBeVisible()
  expect(screen.queryByRole("button", { name: "Older versions" })).toBeNull()
  fireEvent.click(screen.getByRole("button", { name: "Latest" }))
  expect(await screen.findByText("Exercise every path")).toBeVisible()
})

it("keeps subscription settings off the incident list", async () => {
  const fetch = vi.spyOn(window, "fetch").mockImplementation(async () => jsonResponse({ incidents: [incident] }))
  visit("/incidents")
  expect(await screen.findByRole("link", { name: incident.title })).toBeVisible()
  expect(screen.queryByText("Incident notifications")).toBeNull()
  expect(fetch.mock.calls.some(([url]) => String(url).includes("/incident_preferences"))).toBe(false)
})

it("opens current preventive work from the daily digest", async () => {
  const work = { ...incident, overdue: 2, web_path: "/incidents/INC-7?work=1#timeline" }
  vi.spyOn(window, "fetch").mockImplementation(async (url) => jsonResponse({ incidents: String(url).endsWith("?overdue=1") ? [work] : [] }))
  visit("/incidents?overdue=1")
  expect(await screen.findByRole("link", { name: incident.title })).toHaveAttribute("href", work.web_path)
  expect(screen.getByText("Overdue · 2")).toBeVisible()
})

it("keeps repository filters when switching to personal duties and opening cancelled work", async () => {
  const unknown = { seconds: null, unknown: 1 }
  const total = { incidents: 2, episodes: 3, recurrences: 1, impact: null, detection: unknown, recovery: unknown, mitigation: { seconds: 90, unknown: 0 } }
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const url = new URL(String(input), location.origin)
    if (url.pathname !== "/api/v1/app/repositories/3/incidents" || url.searchParams.get("q") !== "saved") return jsonResponse({}, 404)
    const group = url.searchParams.get("group") ?? "active"
    const mine = url.searchParams.get("mine") === "1"
    return jsonResponse({
      filter: { and: [{ field: "level", op: "is", value: "L2" }] },
      group,
      counts: { active: 0, cancelled: mine ? 1 : 2 },
      page_size: 25,
      offset: 0,
      rows: group === "cancelled" ? [{ ...incident, state: "reviewed", status: "cancelled", job_id: 83 }] : [],
      impact: {
        total,
        months: [{ ...total, name: "2026-01", incidents: 1, episodes: 2, mitigation: unknown }],
        levels: [],
        areas: [{ ...total, name: "team/queue", incidents: 1, episodes: 1, recurrences: 0, mitigation: unknown }]
      }
    })
  })
  visit("/repositories/3/plugin/incidents?report=1&q=saved")
  fireEvent.click(await screen.findByRole("link", { name: "My duties" }))
  fireEvent.click(await screen.findByRole("link", { name: "Cancelled Jobs 1" }))
  expect(await screen.findByRole("link", { name: /Delayed builds/ })).toHaveAttribute("href", "/incidents/INC-7?work=1#timeline")
  expect(screen.getByRole("link", { name: "JOB-83" })).toHaveAttribute("href", "/jobs/83")
  expect(screen.getByText("1.5 min")).toBeVisible()
  expect(screen.getByText("2 incidents · 3 episodes · 1 linked recurrence")).toBeVisible()
  expect(screen.getByText("1 incident · 2 episodes · 1 linked recurrence")).toBeVisible()
  fireEvent.click(screen.getByText("Affected areas"))
  expect(screen.getByText("team/queue")).toBeVisible()
  expect(screen.getByText("1 incident · 1 episode · 0 linked recurrences")).toBeVisible()
})

it("searches the repository history with FilterBar and links the matching comment", async () => {
  const schema = [{ field: "search", label: "Search", bucket: "string", operators: ["contains"], values: [], free_text_search: true }]
  const path = incident.web_path + "?entry=12#timeline"
  vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    const query = new URL(String(url), location.origin).searchParams.get("q")
    return jsonResponse({
      filter_schema: schema,
      filter: query ? { and: [{ field: "search", op: "contains", value: "backlog" }] } : { and: [] },
      incidents: query ? [{ ...incident, web_path: path, snippet: "Backlog cleared" }] : []
    })
  })
  visit("/repositories/3/plugin/incidents")
  fireEvent.click(await screen.findByRole("button", { name: "+ Add filter" }))
  fireEvent.change(screen.getByPlaceholderText("Search filters..."), { target: { value: "backlog" } })
  fireEvent.click(screen.getByText("Search for backlog"))
  expect(await screen.findByText("Backlog cleared")).toBeInTheDocument()
  expect(screen.getByRole("link", { name: incident.title })).toHaveAttribute("href", path)
})

it("keeps the path editor open while the blank filter loads and then shows the matching work", async () => {
  const schema = [{ field: "path", label: "File path", bucket: "string", operators: ["contains"], values: [] }]
  vi.spyOn(window, "fetch").mockImplementation(async (url) => {
    const query = new URL(String(url), location.origin).searchParams.get("q")
    const filter = query ? JSON.parse(atob(query.replace(/-/g, "+").replace(/_/g, "/"))) : { and: [] }
    const filled = filter.and[0]?.value === "app/jobs"
    return jsonResponse({
      filter_schema: schema,
      filter,
      incidents: filled ? [{ ...incident, snippet: "app/jobs/send.rb", web_path: incident.web_path + "?work=1#timeline" }] : query ? [incident] : []
    })
  })
  visit("/repositories/3/plugin/incidents")
  fireEvent.click(await screen.findByRole("button", { name: "+ Add filter" }))
  fireEvent.click(screen.getByRole("button", { name: /File path/ }))
  expect(await screen.findByRole("link", { name: incident.title })).toBeVisible()
  const editor = screen.getByRole("textbox", { name: "Value" })
  fireEvent.change(editor, { target: { value: "app/jobs" } })
  fireEvent.keyDown(editor, { key: "Enter" })
  expect(await screen.findByText("app/jobs/send.rb")).toBeVisible()
  expect(screen.getByRole("link", { name: incident.title })).toHaveAttribute("href", incident.web_path + "?work=1#timeline")
})

const incidentFolders = [
  { id: 1, kind: "builtin", name: "All incidents", count: 6, path: "/incidents?smart_folder_id=1", filter: { and: [] } },
  { id: 2, kind: "builtin", name: "Critical", count: 3, path: "/incidents?smart_folder_id=2" }
]
const incidentSchema = [
  { field: "repository_id", bucket: "fk", label: "Repository", operators: ["is"], scoped_options: [{ value: 3, label: "team/queue" }] },
  {
    field: "responder",
    bucket: "string",
    typeahead: true,
    label: "Responder",
    operators: ["is"],
    scoped_options: [{ value: "coworker-7", label: "Coworker · Mira" }]
  }
]

it("opens the mobile folder selector above filters and drops both cursors when switching folders", async () => {
  const restore = mockViewportWidth(375)
  try {
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const params = new URL(String(input), location.origin).searchParams
      const id = Number(params.get("smart_folder_id"))
      return jsonResponse({
        filter_schema: incidentSchema,
        filter: { and: [] },
        smart_folders: incidentFolders,
        active_smart_folder_id: id,
        incidents: id === 2 && !params.has("offset") && !params.has("before") ? [incident] : []
      })
    })
    const router = createMemoryRouter([{ path: "/incidents", element: <Incidents /> }], {
      initialEntries: ["/incidents?smart_folder_id=1&offset=50&before=30"]
    })
    render(
      <QueryClientProvider client={new QueryClient()}>
        <RouterProvider router={router} />
      </QueryClientProvider>
    )
    const summary = (await screen.findAllByText("All incidents")).find((node) => node.closest("summary"))!
    const add = screen.getByRole("button", { name: "+ Add filter" })
    expect(summary.compareDocumentPosition(add) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
    expect(summary.closest("details")).not.toHaveAttribute("open")
    fireEvent.click(summary)
    fireEvent.click(screen.getByRole("link", { name: "Critical 3" }))
    expect(await screen.findByRole("link", { name: incident.title })).toBeVisible()
    expect(screen.getByText("Critical", { selector: "summary span" })).toBeVisible()
    await act(() => router.navigate(-1))
    expect(await screen.findByText("All incidents", { selector: "summary span" })).toBeVisible()
    expect(screen.getByRole("link", { name: "First results" })).toHaveAttribute("href", "/incidents?smart_folder_id=1")
    await act(() => router.navigate(1))
    expect(await screen.findByRole("link", { name: incident.title })).toBeVisible()
  } finally {
    restore()
  }
})

it.each([
  ["Repository", "queue", "team/queue", "3"],
  ["Responder", "mira", "Coworker · Mira", "coworker-7"]
])("searches scoped %s labels and refines a personal folder without stale pagination", async (field, term, label, value) => {
  const restore = mockViewportWidth(1280)
  try {
    const fetch = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const params = new URL(String(input), location.origin).searchParams
      const query = params.get("q")
      const filter = query ? JSON.parse(atob(query.replace(/-/g, "+").replace(/_/g, "/"))) : { and: [] }
      const selected = filter.and[0]?.value === value && params.get("smart_folder_id") === "4" && !params.has("offset")
      return jsonResponse({
        filter_schema: incidentSchema,
        filter,
        active_smart_folder_id: 4,
        smart_folders: [...incidentFolders, { id: 4, kind: "user_defined", name: "Watching", filter: { and: [] } }],
        incidents: selected ? [incident] : []
      })
    })
    visit("/incidents?smart_folder_id=4&offset=50")
    fireEvent.click(await screen.findByRole("button", { name: "+ Add filter" }))
    expect(screen.queryByText("Watching")).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: new RegExp(field) }))
    fireEvent.change(await screen.findByPlaceholderText("Search by name..."), { target: { value: term } })
    fireEvent.click(await screen.findByRole("button", { name: label }))
    expect(await screen.findByRole("link", { name: incident.title })).toBeVisible()
    expect(screen.getAllByText(label).length).toBeGreaterThan(0)
    expect(fetch.mock.calls.some(([input]) => String(input).includes("fk_options"))).toBe(false)
  } finally {
    restore()
  }
})

it("keeps comment uploads, event drafts and each page when switching activity tabs with the keyboard", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const url = new URL(String(input), window.location.origin)
    if (!url.pathname.endsWith("/timeline")) return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [] })
    const comments = url.searchParams.has("comments")
    const cursor = url.searchParams.get("before")
    return jsonResponse({
      readers: 2,
      responding: true,
      next_before: cursor ? null : comments ? "20/0/4" : "10/0/2",
      items: [
        {
          operation: comments ? "comment" : "event",
          user_id: 1,
          entry_id: 1,
          occurred_at: "2026-01-01T00:00:00Z",
          body: (comments ? "Discussion " : "Audit ") + (cursor ?? "latest")
        }
      ]
    })
  })
  visit(incident.web_path)
  await screen.findByText("Audit latest")
  fireEvent.click(screen.getByRole("button", { name: "Older entries" }))
  await screen.findByText("Audit 10/0/2")
  fireEvent.click(screen.getByRole("button", { name: /Record event/ }))
  fireEvent.change(screen.getByLabelText(/Markdown/), { target: { value: "Rolled back" } })
  fireEvent.change(screen.getByLabelText(/Occurred at/), { target: { value: "2026-01-01T08:30" } })
  const switchTab = () => fireEvent.keyDown(screen.getByRole("tab", { selected: true, name: /Timeline|Comments/ }), { key: "ArrowRight" })
  switchTab()
  await screen.findByText("Discussion latest")
  fireEvent.click(screen.getByRole("button", { name: "Older entries" }))
  await screen.findByText("Discussion 20/0/4")
  const input = screen.getByLabelText(/Markdown/)
  fireEvent.click(screen.getByRole("button", { name: "Mention a reader" }))
  expect(input).toHaveValue("@user-")
  fireEvent.change(input, { target: { value: "@user-2 trace" } })
  fireEvent.paste(input, { clipboardData: { files: [new File(["file"], "trace.txt")] } })
  switchTab()
  await screen.findByText("Audit 10/0/2")
  expect(screen.getByLabelText(/Markdown/)).toHaveValue("Rolled back")
  expect(screen.getByLabelText(/Occurred at/)).toHaveValue("2026-01-01T08:30")
  switchTab()
  await screen.findByText("Discussion 20/0/4")
  expect(screen.getByLabelText(/Markdown/)).toHaveValue("@user-2 trace")
  expect(screen.getByText("trace.txt")).toBeVisible()
})

it("separates pending verification from confirmed episodes and leaves readers without decision controls", async () => {
  const ended = "2026-01-01T05:00:00Z"
  const proposed = "2026-01-04T05:00:00Z"
  const row = {
    id: 5,
    action: "resolve",
    requester: { user_id: 4, created_at: proposed },
    proposal: { verification: "Checked probes", impact_ended_at: proposed },
    evidence: "Logs",
    can_decide: false,
    can_withdraw: false
  }
  const response = { state: "active", version: 3, fields: {}, readers: 2, intervals: [{ impact_ended_at: ended }, { started_at: "2026-01-02T05:00:00Z" }] }
  vi.spyOn(window, "fetch").mockImplementation(async (url) =>
    jsonResponse({
      incident: { ...incident, repositories: [], response },
      items: [],
      decisions: String(url).includes("pending=1") ? [row] : []
    })
  )
  visit(incident.web_path)
  expect(await screen.findByText("Resolution awaiting approval")).toBeVisible()
  expect(screen.getByText("Checked probes")).toBeVisible()
  expect(screen.getByText("Impact window 1").parentElement?.querySelector("time")).toHaveAttribute("datetime", ended)
  expect(screen.getByText("Impact window 2").parentElement?.querySelector(`time[datetime="${proposed}"]`)).toBeNull()
  expect(screen.queryByRole("button", { name: "Update response" })).toBeNull()
  fireEvent.click(screen.getByRole("button", { name: "Review request" }))
  const dialog = within(screen.getByRole("dialog"))
  expect(dialog.getByText(proposed)).toBeVisible()
  expect(dialog.queryByRole("button", { name: /Accept|Deny|Withdraw/ })).toBeNull()
})

it("clears only the submitted comment when its upload completes on the Timeline tab", async () => {
  let finish!: (value: Response) => void
  const upload = new Promise<Response>((resolve) => {
    finish = resolve
  })
  let sent = false
  vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
    if (init?.method === "POST") return upload
    return jsonResponse({
      readers: 2,
      responding: true,
      items: sent ? [{ operation: "comment", entry_id: 45, user_id: 1, body: "Shared trace", occurred_at: "2026-01-01T00:00:00Z" }] : []
    })
  })
  render(
    <QueryClientProvider client={new QueryClient()}>
      <MemoryRouter>
        <TestTimeline />
      </MemoryRouter>
    </QueryClientProvider>
  )
  fireEvent.click(await screen.findByRole("button", { name: "Record event" }))
  fireEvent.change(screen.getByLabelText(/Markdown/), { target: { value: "New finding" } })
  fireEvent.click(screen.getByRole("tab", { name: "Comments" }))
  const input = await screen.findByLabelText(/Markdown/)
  fireEvent.change(input, { target: { value: "Shared trace" } })
  fireEvent.paste(input, { clipboardData: { files: [new File(["log"], "trace.log")] } })
  fireEvent.click(screen.getByRole("button", { name: "Comment" }))
  await waitFor(() => expect(screen.getByRole("button", { name: "Comment" })).toBeDisabled())
  fireEvent.click(screen.getByRole("tab", { name: "Timeline" }))
  expect(await screen.findByLabelText(/Markdown/)).toHaveValue("New finding")
  sent = true
  finish(jsonResponse({ entry_id: 45 }))
  await screen.findByText("Shared trace")
  expect(screen.getByLabelText(/Markdown/)).toHaveValue("New finding")
  fireEvent.click(screen.getByRole("tab", { name: "Comments" }))
  expect(await screen.findByLabelText(/Markdown/)).toHaveValue("")
  expect(screen.queryByText("trace.log")).toBeNull()
})

it("keeps an unfinished Evidence link when paging the timeline", async () => {
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const url = new URL(String(input), window.location.origin)
    if (url.pathname.endsWith("/work")) return jsonResponse({ responding: true, relations: { job: ["evidence"] }, links: [], incoming: [] })
    if (url.pathname.endsWith("/timeline")) {
      const older = url.searchParams.has("before")
      return jsonResponse({
        next_before: older ? null : "20/0/4",
        items: [{ operation: "event", entry_id: 4, occurred_at: "2026-01-01T00:00:00Z", body: older ? "Earlier observation" : "New observation" }]
      })
    }
    return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [] })
  })
  visit(incident.web_path)
  fireEvent.click(await screen.findByRole("tab", { name: "Evidence" }))
  fireEvent.change(await screen.findByLabelText("Numeric ID"), { target: { value: "123" } })
  fireEvent.click(await screen.findByRole("button", { name: "Older entries" }))
  await screen.findByText("Earlier observation")
  expect(screen.getByLabelText("Numeric ID")).toHaveValue("123")
})

it("restores the older reply being edited when returning to a linked comment thread", async () => {
  const root = { operation: "comment", entry_id: 9, occurred_at: "2026-01-01T00:00:00Z", body: "Initial question" }
  const reply = { ...root, parent_id: 9, entry_id: 10, editable: true, version: 1, body: "Older reply" }
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const url = new URL(String(input), window.location.origin)
    if (!url.pathname.endsWith("/timeline")) return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [] })
    if (url.searchParams.get("entry_id") === "9") {
      return jsonResponse(url.searchParams.get("before") === "20/0/4" ? { items: [root, reply] } : { items: [root], next_before: "20/0/4" })
    }
    return jsonResponse({ items: [{ ...root, operation: "event", body: "Latest event" }] })
  })
  visit(incident.web_path + "?entry=9#timeline")
  fireEvent.click(await screen.findByRole("button", { name: "Older entries" }))
  fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
  fireEvent.change(screen.getByLabelText(/Markdown/), { target: { value: "Updated reply" } })
  fireEvent.click(screen.getByRole("tab", { name: "Timeline" }))
  await screen.findByText("Latest event")
  fireEvent.click(screen.getByRole("tab", { name: "Comments" }))
  expect(await screen.findByText("Older reply")).toBeVisible()
  expect(screen.getByLabelText(/Markdown/)).toHaveValue("Updated reply")
})

it("reports a rejected highlight while the event composer is closed", async () => {
  const item = { operation: "event", entry_id: 4, occurred_at: "2026-01-01T00:00:00Z", body: "Investigating" }
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    if (init?.method === "POST") return jsonResponse({ error: "decision_conflict" }, 409)
    if (String(input).includes("/timeline")) return jsonResponse({ responding: true, items: [item] })
    return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [] })
  })
  visit(incident.web_path)
  fireEvent.click(await screen.findByRole("button", { name: "Highlight" }))
  expect(await within(screen.getByRole("complementary")).findByRole("alert")).toHaveTextContent(/highlight/i)
})

it("opens the snapshot cited by a graph event even outside the first Evidence page", async () => {
  const item = {
    entry_id: 91,
    version: 0,
    operation: "event",
    body: "Restored",
    graph_id: 7,
    graph_version: 2,
    user_id: 4,
    occurred_at: "2026-01-01T12:00:00Z"
  }
  let erased = false
  vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    if (init?.method === "POST") {
      erased = true
      return jsonResponse({})
    }
    const url = new URL(String(input), location.origin)
    if (url.pathname.endsWith("/work")) return jsonResponse({ responding: false, relations: { job: ["evidence"] }, links: [], incoming: [] })
    if (url.pathname.endsWith("/timeline")) return jsonResponse({ items: erased ? [] : [item], readers: 3, can_redact: true })
    if (url.pathname.endsWith("/graphs")) {
      if (!url.searchParams.has("graph")) return jsonResponse({ graphs: [], writable: false })
      if (erased || url.searchParams.get("graph") !== "7" || url.searchParams.get("version") !== "2") return jsonResponse({}, 404)
      return jsonResponse({
        latest: 4,
        graph: {
          id: 7,
          version: 2,
          title: "Peak load",
          plot: "step",
          unit: "ms",
          source: "Sample",
          caption: "Older snapshot",
          author: "Rae",
          created_at: item.occurred_at,
          series: [{ name: "Read", unit: "ms", points: [[100, 1]] }]
        }
      })
    }
    return jsonResponse({ incident: { ...incident, repositories: [] }, decisions: [] })
  })
  visit(incident.web_path + "?work=1&source=1&graph=7&version=2#graph")
  expect(await screen.findByText("Older snapshot")).toBeVisible()
  expect(screen.getByText("Viewing v2 of 4")).toBeVisible()
  expect(screen.queryByRole("button", { name: "Restore v2" })).toBeNull()
  const activity = within(screen.getByRole("complementary"))
  expect(await activity.findByRole("link", { name: "graph:7:v2" })).toHaveAttribute("href", "?work=1&source=1&graph=7&version=2#graph")
  fireEvent.click(activity.getByRole("button", { name: "Redact" }))
  fireEvent.change(activity.getByRole("combobox", { name: /Permanently erase/ }), { target: { value: "secret" } })
  fireEvent.click(activity.getAllByRole("button", { name: "Redact" })[0])
  expect(await screen.findByText("No graphs yet.")).toBeVisible()
  expect(screen.queryByText("Older snapshot")).toBeNull()
})

it("shows pinned evidence below Impact and keeps impact details available in Evidence", async () => {
  const graph = {
    id: 9,
    version: 2,
    pinned: true,
    title: "Queue depth",
    caption: "Recovered",
    source: "Metrics",
    created_at: "2026-01-01T00:00:00Z",
    author: "Rae",
    unit: "Jobs",
    plot: "bar",
    series: [{ name: "Waiting", unit: "Jobs", points: [[0, 3]] }]
  }
  vi.spyOn(window, "fetch").mockImplementation(async (input) => {
    const url = new URL(String(input), location.origin)
    if (url.pathname.endsWith("/graphs"))
      return jsonResponse({ graphs: url.searchParams.get("pinned") === "1" ? [graph] : [graph, { ...graph, id: 10, pinned: false, title: "Unpinned" }] })
    if (url.pathname.endsWith("/work")) return jsonResponse({ links: [], incoming: [], relations: { job: [] } })
    return jsonResponse({ incident: { ...incident, repositories: [], impact: "Longer waits" }, decisions: [], items: [] })
  })
  visit(incident.web_path)
  const plot = await screen.findByRole("img", { name: graph.title })
  expect(screen.getByText("Longer waits").compareDocumentPosition(plot) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  expect(screen.queryByText("Unpinned")).toBeNull()
  fireEvent.click(screen.getByRole("tab", { name: "Evidence" }))
  expect(await screen.findByText("Unpinned")).toBeVisible()
  expect(screen.queryByText("Longer waits")).toBeNull()
  fireEvent.click(screen.getByRole("button", { name: "Show impact" }))
  expect(screen.getByText("Longer waits")).toBeVisible()
})
