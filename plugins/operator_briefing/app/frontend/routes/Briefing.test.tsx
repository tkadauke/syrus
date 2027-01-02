import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it, vi } from "vitest"
import BriefingRoute from "./Briefing"
import type { BriefingPayload } from "../api/briefing"

function briefingPayload(overrides: Partial<BriefingPayload> = {}): BriefingPayload {
  return {
    settings: {
      cadence_expression: "daily",
      budget_check_enabled: false,
      agent_provider: null,
      last_scheduled_at: null,
      budget_gate: {
        skip: false,
        reason: null
      }
    },
    source_preferences: [],
    source_preference_suggestions: [],
    repositories: [],
    subscriptions: [
      {
        id: 1,
        enabled: true,
        repository: {
          id: 1,
          slug: "acme/widgets",
          path: "/repositories/1"
        }
      }
    ],
    generated_at: "2026-09-27T00:00:00Z",
    ...overrides
  }
}

function renderBriefing(payload: BriefingPayload, path = "/app-shell/briefing") {
  vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })

  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[path]}>
        <BriefingRoute />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("BriefingRoute", () => {
  it("surfaces unenforced budget checks when the backend reports a gate reason", async () => {
    renderBriefing(
      briefingPayload({
        settings: {
          cadence_expression: "daily",
          budget_check_enabled: true,
          agent_provider: null,
          last_scheduled_at: null,
          budget_gate: {
            skip: false,
            reason: "no_budget_allowance_available"
          }
        }
      })
    )

    fireEvent.click(await screen.findByRole("button", { name: "Settings" }))

    expect(await screen.findByText(/Budget checks are enabled, but spend protection is not currently enforced/)).toBeInTheDocument()
    expect(screen.getByText(/no_budget_allowance_available/)).toBeInTheDocument()
  })

  it("keeps the budget caveat hidden when budget checks are disabled", async () => {
    renderBriefing(briefingPayload())

    fireEvent.click(await screen.findByRole("button", { name: "Settings" }))

    await waitFor(() => expect(screen.getByRole("dialog", { name: "Settings" })).toBeInTheDocument())
    expect(screen.queryByText(/Budget checks are enabled/)).not.toBeInTheDocument()
  })

  it("loads archived briefing content from the history endpoint on demand", async () => {
    const archived = {
      id: 44,
      slug: "BRIEFING-44",
      window_start: "2026-09-20T00:00:00Z",
      window_end: "2026-09-21T00:00:00Z",
      job: { id: 9, slug: "JOB-9", title: "Archived briefing", state: "closed", path: "/jobs/9" }
    }
    const fetchMock = vi
      .spyOn(window, "fetch")
      .mockResolvedValueOnce(
        jsonResponse(
          briefingPayload({
            repositories: [
              {
                repository: { id: 1, slug: "acme/widgets", path: "/repositories/1" },
                current: null,
                history: [archived],
                status: { kind: "no_activity", message: null }
              }
            ]
          })
        )
      )
      .mockResolvedValueOnce(
        jsonResponse({
          briefing: {
            ...archived,
            live: false,
            latest_revision: {
              id: 3,
              revision_number: 1,
              generated_at: "2026-09-21T00:00:00Z",
              content_blocks: [{ kind: "narrative", payload: { text: "Archived detail" } }]
            }
          }
        })
      )

    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/app-shell/briefing/history?briefing_id=44"]}>
          <BriefingRoute />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByText("Archived detail")).toBeInTheDocument()
    expect(fetchMock).toHaveBeenNthCalledWith(2, "/api/v1/app/briefing/history?briefing_id=44", expect.anything())
  })
})

it("opens subscription settings directly from Actions", async () => {
  renderBriefing(briefingPayload(), "/app-shell/briefing?settings=subscription")
  expect(await screen.findByRole("dialog")).toHaveTextContent("acme/widgets")
})

function liveBriefings() {
  return briefingPayload({
    repositories: [1, 2].map((id) => ({
      repository: { id, slug: "acme/repo-" + id, path: "/repositories/" + id },
      current: {
        id,
        slug: "BRIEFING-" + id,
        live: true,
        window_start: null,
        window_end: null,
        job: { id, slug: "JOB-" + id, title: "Report " + id, state: "running", path: "/jobs/" + id },
        latest_revision: { id: 10 + id, revision_number: 1, generated_at: null, content_blocks: [] }
      },
      history: [],
      status: { kind: "live", message: null }
    }))
  })
}

it("starts a dive on the requested briefing, even when another repository is first", async () => {
  renderBriefing(liveBriefings(), "/briefing?reading=2&revision=12&account=1&action=dive")
  const prompt = await screen.findByRole("textbox", { name: "Dive deeper" })
  fireEvent.change(prompt, { target: { value: "Deployment failures" } })
  vi.mocked(window.fetch).mockResolvedValueOnce(jsonResponse({ workflow_id: 42, status: "created" }))
  fireEvent.click(screen.getByRole("button", { name: "Dive deeper" }))
  expect(await screen.findByText("Dive started.")).toBeInTheDocument()
  expect(window.fetch).toHaveBeenCalledWith(
    "/api/v1/app/briefing/2/dive",
    expect.objectContaining({
      method: "POST",
      body: JSON.stringify({ action_account: 1, action_revision: "12", dive: { selected_text: "Deployment failures" } })
    })
  )
})

it("refuses to substitute another briefing for a retired revision", async () => {
  renderBriefing(liveBriefings(), "/briefing?reading=2&revision=9&action=dive")
  expect(await screen.findByText(/This action is no longer available/)).toBeInTheDocument()
  expect(screen.queryByRole("button", { name: "Dive deeper" })).not.toBeInTheDocument()
})

it.each([
  ["discuss", "Discuss in chat", "Discuss this", "/api/v1/app/briefing/2/discuss"],
  ["feedback", "Briefing feedback note", "Save feedback", "/api/v1/app/briefing/feedback"]
])("keeps the original account and revision when submitting %s", async (action, label, submit, path) => {
  renderBriefing(liveBriefings(), "/briefing?reading=2&revision=12&account=9&action=" + action)
  const input = await screen.findByRole("textbox", { name: label })
  fireEvent.change(input, { target: { value: "Check the release" } })
  vi.mocked(window.fetch).mockResolvedValueOnce(new Response(null, { status: 409 }))
  fireEvent.click(screen.getByRole("button", { name: submit }))
  await waitFor(() => expect(window.fetch).toHaveBeenCalledWith(path, expect.objectContaining({ method: "POST" })))
  const request = vi.mocked(window.fetch).mock.calls.find(([url]) => url === path)
  expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ action_account: 9, action_revision: "12" })
  expect(input).toHaveValue("Check the release")
})
