import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { describe, expect, it, vi, afterEach } from "vitest"
import { CronTemplateDetailRoute, CronTemplateFormRoute, CronTemplatesIndex } from "./CronTemplates"

function templateDetail() {
  return {
    template: {
      id: 5,
      name: "Weekly update",
      description: "Runs every Monday.",
      cron_expression: "0 9 * * 1",
      pr_pileup_policy: "skip",
      enabled: true,
      prompt: "Summarize changes.",
      applied_tasks_count: 0,
      created_at: "2026-01-01T00:00:00Z",
      updated_at: "2026-01-01T00:00:00Z"
    },
    pr_pileup_policies: ["skip", "pile", "replace"],
    repositories: [],
    applied_tasks: []
  }
}

function templateRow(overrides: Record<string, unknown> = {}) {
  return {
    id: 5,
    name: "Weekly update",
    description: "Runs every Monday.",
    cron_expression: "0 9 * * 1",
    schedule_input: "Every Monday at 9:00 AM",
    schedule_format: "rrule",
    schedule_explanation: "Every Monday at 9:00 AM",
    schedule_expression: "FREQ=WEEKLY;BYDAY=MO",
    schedule_timezone: "UTC",
    next_fire_at: null,
    legacy_cron_expression: null,
    pr_pileup_policy: "skip",
    enabled: true,
    prompt: "Summarize changes.",
    applied_tasks_count: 0,
    created_at: "2026-01-01T00:00:00Z",
    updated_at: "2026-01-01T00:00:00Z",
    ...overrides
  }
}

function renderRoute() {
  const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(templateDetail()))
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/cron_templates/5"]}>
        <Routes>
          <Route element={<CronTemplateDetailRoute />} path="/app-shell/cron_templates/:id" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  return fetchSpy
}

function renderIndexRoute(payload = { templates: [templateRow()], pr_pileup_policies: ["skip", "pile", "replace"] }) {
  vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/cron_templates"]}>
        <Routes>
          <Route element={<CronTemplatesIndex />} path="/app-shell/cron_templates" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("CronTemplatesIndex", () => {
  afterEach(() => vi.restoreAllMocks())

  it("renders templates with shared sortable and configurable table controls", async () => {
    renderIndexRoute({
      templates: [templateRow({ id: 1, name: "Weekly update", applied_tasks_count: 2 }), templateRow({ id: 2, name: "Daily sweep", applied_tasks_count: 1 })],
      pr_pileup_policies: ["skip", "pile", "replace"]
    })

    const table = await screen.findByRole("table")
    expect(screen.getByRole("button", { name: "Columns" })).toBeInTheDocument()

    let rows = within(table).getAllByRole("row")
    expect(rows[1]).toHaveTextContent("Daily sweep")
    expect(rows[2]).toHaveTextContent("Weekly update")

    fireEvent.click(screen.getByRole("button", { name: "Name" }))

    await waitFor(() => {
      rows = within(table).getAllByRole("row")
      expect(rows[1]).toHaveTextContent("Weekly update")
      expect(rows[2]).toHaveTextContent("Daily sweep")
    })

    fireEvent.click(screen.getByRole("button", { name: "Columns" }))
    expect(screen.getByLabelText("Schedule")).toBeChecked()
    expect(screen.getByRole("button", { name: "Move Schedule down" })).toBeInTheDocument()
  })
})

describe("CronTemplateDetailRoute delete", () => {
  afterEach(() => vi.restoreAllMocks())

  it("opens confirm dialog instead of window.confirm when deleting a template", async () => {
    renderRoute()

    const deleteButton = await screen.findByRole("button", { name: "Delete" })
    fireEvent.click(deleteButton)

    const dialog = await screen.findByRole("dialog", { name: /Delete/i })
    expect(within(dialog).getByRole("button", { name: "Confirm" })).toHaveClass("bg-danger")
    expect(within(dialog).getByRole("button", { name: "Cancel" })).toBeVisible()
  })

  it("calls the delete API when the user confirms", async () => {
    const fetchSpy = renderRoute()

    const deleteButton = await screen.findByRole("button", { name: "Delete" })
    fireEvent.click(deleteButton)

    fireEvent.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/cron_templates/5", expect.objectContaining({ method: "DELETE" }))
    })
  })

  it("does not call the delete API when the user cancels", async () => {
    const fetchSpy = renderRoute()

    const deleteButton = await screen.findByRole("button", { name: "Delete" })
    await act(async () => {
      fireEvent.click(deleteButton)
    })

    const dialog = await screen.findByRole("dialog")
    await act(async () => fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" })))
    expect(dialog).not.toBeInTheDocument()
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/cron_templates/5", expect.objectContaining({ method: "DELETE" }))
  })
})

function renderNewForm() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/cron_templates/new"]}>
        <Routes>
          <Route element={<CronTemplateFormRoute mode="new" />} path="/app-shell/cron_templates/new" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function renderEditForm() {
  let refreshed = false
  vi.spyOn(window, "fetch").mockImplementation((input) => {
    const payload = templateDetail()
    if (refreshed) payload.template.name = "Changed on server"
    else payload.pr_pileup_policies = ["skip"]
    return Promise.resolve(
      jsonResponse(String(input) === "/api/v1/app/cron_templates/5" ? payload : { templates: [], pr_pileup_policies: payload.pr_pileup_policies })
    )
  })
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/cron_templates/5/edit"]}>
        <Routes>
          <Route element={<CronTemplateFormRoute mode="edit" />} path="/app-shell/cron_templates/:id/edit" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  return async () => {
    refreshed = true
    await client.refetchQueries({ type: "active" })
  }
}

describe("CronTemplateFormRoute cadence preview", () => {
  afterEach(() => vi.restoreAllMocks())

  it("preserves an edited draft when background data refreshes", async () => {
    const refresh = renderEditForm()
    const name = await screen.findByLabelText("Name")

    fireEvent.change(name, { target: { value: "My unsaved template" } })
    expect(screen.queryByRole("option", { name: "replace" })).not.toBeInTheDocument()
    await act(refresh)

    expect(await screen.findByRole("option", { name: "replace" })).toBeInTheDocument()
    expect(screen.getByLabelText("Name")).toHaveValue("My unsaved template")
  })

  it("previews the pre-filled placeholder cadence successfully on load", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/cron_templates/preview_schedule" && init?.method === "POST") {
        const body = JSON.parse(String(init.body))
        expect(body.schedule_input).toBe("Every Monday at 9:00 AM")
        return Promise.resolve(
          jsonResponse({
            valid: true,
            schedule_input: "Every Monday at 9:00 AM",
            schedule_format: "rrule",
            schedule_expression: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9;BYMINUTE=0;BYSECOND=0",
            schedule_timezone: "America/New_York",
            schedule_explanation: "Every Monday at 9:00 AM America/New_York",
            next_fire_at: null,
            cron_expression: null,
            errors: [],
            source: "natural",
            structured_intent: null
          })
        )
      }
      return Promise.resolve(jsonResponse({ templates: [], pr_pileup_policies: ["skip", "pile", "replace"] }))
    })

    renderNewForm()

    expect(await screen.findByDisplayValue("Every Monday at 9:00 AM")).toBeInTheDocument()
    await waitFor(() => {
      expect(screen.getByText("Every Monday at 9:00 AM America/New_York")).toBeInTheDocument()
    })
  })

  it("switches from prompt mode to the shared repository skill picker", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/repositories/12/skills") {
        return Promise.resolve(
          jsonResponse({
            skills: [
              {
                name: "investigate",
                description: "Investigate a question",
                source: "built_in",
                parameters: [{ key: "question", type: "string", required: true, label: "Question", options: [], default: null, depends_on: null }]
              }
            ]
          })
        )
      }
      if (url === "/api/v1/app/cron_templates/preview_schedule" && init?.method === "POST") {
        return Promise.resolve(jsonResponse({ valid: true, schedule_input: "Every Monday at 9:00 AM", errors: [] }))
      }
      if (url === "/api/v1/app/cron_templates" && init?.method === "POST") {
        const body = JSON.parse(String(init.body))
        expect(body.cron_template).toMatchObject({
          skill_name: "investigate",
          skill_args: { question: "Find the cause" },
          validation_repository_id: "12"
        })
        return Promise.resolve(jsonResponse(templateDetail()))
      }
      return Promise.resolve(jsonResponse({ templates: [], pr_pileup_policies: ["skip", "pile", "replace"], repositories: [{ id: 12, slug: "acme/widgets" }] }))
    })

    renderNewForm()
    fireEvent.click(await screen.findByLabelText("Skill"))

    expect(await screen.findByText("Investigate a question")).toBeInTheDocument()
    fireEvent.click(screen.getByText("Investigate a question"))
    fireEvent.change(await screen.findByLabelText("Question"), { target: { value: "Find the cause" } })
    expect(screen.queryByRole("textbox", { name: "Prompt" })).not.toBeInTheDocument()
    fireEvent.change(screen.getByLabelText("Name"), { target: { value: "Investigate weekly" } })
    fireEvent.click(screen.getByRole("button", { name: "Create template" }))

    await waitFor(() => expect(window.fetch).toHaveBeenCalledWith("/api/v1/app/cron_templates", expect.objectContaining({ method: "POST" })))
  })

  it("labels an LLM-assisted preview as a deterministic explanation with an AI-assist badge", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/cron_templates/preview_schedule" && init?.method === "POST") {
        const body = JSON.parse(String(init.body))
        if (body.schedule_input === "moday at 9am in tjhe mornin") {
          return Promise.resolve(
            jsonResponse({
              valid: true,
              schedule_input: "moday at 9am in tjhe mornin",
              schedule_format: "rrule",
              schedule_expression: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9;BYMINUTE=0;BYSECOND=0",
              schedule_timezone: "America/New_York",
              schedule_explanation: "Every Monday at 9:00 AM America/New_York",
              next_fire_at: null,
              cron_expression: null,
              errors: [],
              source: "structured_intent",
              structured_intent: { frequency: "WEEKLY", day: "monday", hour: 9, minute: 0 }
            })
          )
        }
        return Promise.resolve(
          jsonResponse({
            valid: true,
            schedule_input: body.schedule_input,
            schedule_format: "rrule",
            schedule_expression: "",
            schedule_timezone: "America/New_York",
            schedule_explanation: "Every Monday at 9:00 AM America/New_York",
            next_fire_at: null,
            cron_expression: null,
            errors: [],
            source: "natural",
            structured_intent: null
          })
        )
      }
      return Promise.resolve(jsonResponse({ templates: [], pr_pileup_policies: ["skip", "pile", "replace"] }))
    })

    renderNewForm()

    const input = await screen.findByPlaceholderText("Every Monday at 9:00 AM")
    fireEvent.change(input, { target: { value: "moday at 9am in tjhe mornin" } })

    await waitFor(() => {
      expect(screen.getByText("(via AI assist)")).toBeInTheDocument()
    })
  })
})
