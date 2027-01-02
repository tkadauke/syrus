import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { describe, expect, it, vi, afterEach, beforeEach } from "vitest"
import { ScheduledTaskDetailRoute, ScheduledTaskFormRoute, ScheduledTasksIndex } from "./ScheduledTasks"
import i18n from "@app/i18n"
import { TimeZoneProvider } from "@app/contexts/TimeZoneContext"

function taskDetail(overrides: { recent_jobs?: unknown[]; task?: Record<string, unknown> } = {}) {
  return {
    task: {
      id: 7,
      name: "Weekly check",
      kind: "cron",
      state: "active",
      repository: { id: 1, slug: "acme/widgets", repository_path: "/repositories/1" },
      schedule_label: "0 9 * * 1",
      last_fired_at: null,
      archived_at: null,
      consecutive_failure_count: 0,
      scheduled_task_path: "/scheduled_tasks/7",
      prompt: "Check for updates.",
      cron_expression: "0 9 * * 1",
      hourly_cron_expression: null,
      fire_at: null,
      next_fire_at: null,
      pr_pileup_policy: "skip",
      auto_approve_mode: "never",
      auto_approve_preview: "Never",
      last_successful_fire_at: null,
      archived: false,
      fireable: true,
      pausable: true,
      resumable: false,
      editable: true,
      ...overrides.task
    },
    recent_jobs: overrides.recent_jobs ?? [],
    options: {
      kinds: ["cron", "one_shot"],
      pr_pileup_policies: ["skip", "pile", "replace"],
      auto_approve_modes: [{ value: "never", label: "Never", preview: "No direct rule." }]
    }
  }
}

function scheduledTaskRow(overrides: Record<string, unknown> = {}) {
  return {
    id: 7,
    name: "Weekly check",
    state: "active",
    repository_id: 1,
    repository_slug: "acme/widgets",
    repository_path: "/repositories/1",
    schedule_label: "0 9 * * 1",
    next_fire_at: null,
    last_fired_at: null,
    system_key: null,
    scheduled_task_path: "/scheduled_tasks/7",
    ...overrides
  }
}

function renderRoute(payload: ReturnType<typeof taskDetail> = taskDetail()) {
  const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/scheduled_tasks/7"]}>
        <Routes>
          <Route element={<ScheduledTaskDetailRoute />} path="/app-shell/scheduled_tasks/:id" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  return fetchSpy
}

function renderIndexRoute(
  payload = {
    active_tasks: [scheduledTaskRow()],
    fired_one_shots: [],
    archived_tasks: [],
    options: taskDetail().options
  }
) {
  vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <TimeZoneProvider value={{ user: "America/New_York", server: "UTC" }}>
        <MemoryRouter initialEntries={["/app-shell/scheduled_tasks"]}>
          <Routes>
            <Route element={<ScheduledTasksIndex />} path="/app-shell/scheduled_tasks" />
          </Routes>
        </MemoryRouter>
      </TimeZoneProvider>
    </QueryClientProvider>
  )
}

describe("ScheduledTasksIndex", () => {
  afterEach(() => vi.restoreAllMocks())

  it("renders task sections with shared sortable and configurable table controls", async () => {
    renderIndexRoute({
      active_tasks: [
        scheduledTaskRow({ id: 1, name: "Weekly check" }),
        scheduledTaskRow({ id: 2, name: "Daily sync", repository_id: 2, repository_slug: "acme/api", repository_path: "/repositories/2" })
      ],
      fired_one_shots: [],
      archived_tasks: [],
      options: taskDetail().options
    })

    expect(await screen.findByText("Active")).toBeVisible()
    const table = screen.getByRole("table")
    expect(screen.getByRole("button", { name: "Columns" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Task" }))

    await waitFor(() => {
      const rows = within(table).getAllByRole("row")
      expect(rows[1]).toHaveTextContent("Daily sync")
      expect(rows[2]).toHaveTextContent("Weekly check")
    })

    fireEvent.click(screen.getByRole("button", { name: "Columns" }))
    expect(screen.getByLabelText("Repository")).toBeChecked()
    expect(screen.getByRole("button", { name: "Move Repository down" })).toBeInTheDocument()
  })

  it("shows the cadence and relative next run in the viewer time zone", async () => {
    vi.spyOn(Date, "now").mockReturnValue(new Date("2030-01-15T10:00:00Z").getTime())
    renderIndexRoute({
      active_tasks: [scheduledTaskRow({ schedule_label: "Every Monday at 9:00 AM Europe/Berlin", next_fire_at: "2030-01-15T12:00:00Z" })],
      fired_one_shots: [],
      archived_tasks: [],
      options: taskDetail().options
    })

    const scheduleCell = await screen.findByRole("cell", { name: /Every Monday at 9:00 AM Europe/ })
    const cadence = within(scheduleCell).getByText("Every Monday at 9:00 AM Europe/Berlin")
    expect(scheduleCell).toHaveClass("min-w-72")
    expect(cadence).toHaveClass("whitespace-nowrap")
    expect(scheduleCell).toHaveTextContent("Next run: in 2 hours")
    const nextRun = within(scheduleCell).getByText("in 2 hours")
    expect(nextRun.parentElement).toHaveClass("whitespace-nowrap")
    expect(nextRun).toHaveAttribute("title", expect.stringMatching(/Jan 15, 2030.*7:00 AM EST/))
  })

  it("shows an intentional fallback without changing cadence sorting", async () => {
    renderIndexRoute({
      active_tasks: [
        scheduledTaskRow({ id: 1, name: "Later cadence", schedule_label: "Weekly", next_fire_at: null }),
        scheduledTaskRow({ id: 2, name: "Earlier cadence", schedule_label: "Daily", next_fire_at: null })
      ],
      fired_one_shots: [],
      archived_tasks: [],
      options: taskDetail().options
    })

    expect(await screen.findByText("Active")).toBeVisible()
    const table = screen.getByRole("table")
    for (const name of [/Earlier cadence/, /Later cadence/]) {
      const row = within(table).getByRole("row", { name })
      expect(within(row).getByText("No upcoming run")).toHaveClass("whitespace-nowrap")
    }

    fireEvent.click(screen.getByRole("button", { name: "Schedule" }))
    await waitFor(() => {
      const rows = within(table).getAllByRole("row")
      expect(rows[1]).toHaveTextContent("Earlier cadence")
      expect(rows[1]).toHaveTextContent("Daily")
      expect(rows[2]).toHaveTextContent("Later cadence")
      expect(rows[2]).toHaveTextContent("Weekly")
    })
  })
})

describe("ScheduledTaskDetailRoute archive", () => {
  afterEach(() => vi.restoreAllMocks())

  it("opens confirm dialog instead of window.confirm when archiving a task", async () => {
    renderRoute()

    const archiveButton = await screen.findByRole("button", { name: "Archive" })
    fireEvent.click(archiveButton)

    const dialog = await screen.findByRole("dialog", { name: /Archive/i })
    expect(within(dialog).getByRole("button", { name: "Confirm" })).toHaveClass("bg-danger")
    expect(within(dialog).getByRole("button", { name: "Cancel" })).toBeVisible()
  })

  it("calls the delete API when the user confirms", async () => {
    const fetchSpy = renderRoute()

    const archiveButton = await screen.findByRole("button", { name: "Archive" })
    fireEvent.click(archiveButton)

    fireEvent.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Confirm" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/scheduled_tasks/7", expect.objectContaining({ method: "DELETE" }))
    })
  })

  it("does not call the delete API when the user cancels", async () => {
    const fetchSpy = renderRoute()

    const archiveButton = await screen.findByRole("button", { name: "Archive" })
    await act(async () => {
      fireEvent.click(archiveButton)
    })

    const dialog = await screen.findByRole("dialog")
    await act(async () => fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" })))
    expect(dialog).not.toBeInTheDocument()
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/scheduled_tasks/7", expect.objectContaining({ method: "DELETE" }))
  })
})

describe("ScheduledTaskDetailRoute recent jobs", () => {
  beforeEach(() => {
    Object.assign(navigator, {
      clipboard: { writeText: vi.fn().mockResolvedValue(undefined) }
    })
  })

  afterEach(() => vi.restoreAllMocks())

  it("renders the job as a copyable slug instead of a bare #id link", async () => {
    renderRoute(
      taskDetail({
        recent_jobs: [
          {
            id: 622,
            state: "running",
            closure_reason: null,
            pr_number: null,
            external_pr_number: null,
            created_at: "2026-08-12T00:00:00Z",
            job_path: "/jobs/622"
          }
        ]
      })
    )

    expect(await screen.findByText("JOB-622")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Copy JOB-622 to clipboard" })).toBeInTheDocument()
    expect(screen.queryByText("#622")).not.toBeInTheDocument()
  })

  it("copies the job slug to the clipboard when clicked", async () => {
    renderRoute(
      taskDetail({
        recent_jobs: [
          {
            id: 622,
            state: "running",
            closure_reason: null,
            pr_number: null,
            external_pr_number: null,
            created_at: "2026-08-12T00:00:00Z",
            job_path: "/jobs/622"
          }
        ]
      })
    )

    const copyButton = await screen.findByRole("button", { name: "Copy JOB-622 to clipboard" })
    fireEvent.click(copyButton)

    await waitFor(() => {
      expect(navigator.clipboard.writeText).toHaveBeenCalledWith("JOB-622")
    })
  })
})

function newFormPayload(taskOverrides: Record<string, unknown> = {}) {
  return {
    task: {
      id: null,
      name: "",
      prompt: "",
      kind: "cron",
      cron_expression: "",
      schedule_input: "",
      schedule_format: "rrule",
      schedule_expression: "",
      schedule_timezone: "UTC",
      fire_at: "",
      pr_pileup_policy: "skip",
      auto_approve_mode: "never",
      cron_template_id: null,
      ...taskOverrides
    },
    repository: { id: 1, slug: "acme/widgets", repository_path: "/repositories/1" },
    from_template: null,
    options: {
      kinds: ["cron", "one_shot"],
      pr_pileup_policies: ["skip", "pile", "replace"],
      auto_approve_modes: [{ value: "never", label: "Never", preview: "No direct rule." }]
    }
  }
}

function renderNewForm(path = "/app-shell/repositories/1/scheduled_tasks/new", routePath = "/app-shell/repositories/:repositoryId/scheduled_tasks/new") {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[path]}>
        <Routes>
          <Route element={<ScheduledTaskFormRoute mode="new" />} path={routePath} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function renderEditForm() {
  let refreshed = false
  vi.spyOn(window, "fetch").mockImplementation(() => {
    const payload = taskDetail()
    if (refreshed) payload.task.name = "Changed on server"
    else payload.options.pr_pileup_policies = ["skip"]
    return Promise.resolve(jsonResponse(payload))
  })
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={["/app-shell/scheduled_tasks/7/edit"]}>
        <Routes>
          <Route element={<ScheduledTaskFormRoute mode="edit" />} path="/app-shell/scheduled_tasks/:id/edit" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  return async () => {
    refreshed = true
    await client.refetchQueries({ type: "active" })
  }
}

describe("ScheduledTaskFormRoute cadence preview", () => {
  afterEach(async () => {
    vi.restoreAllMocks()
    await i18n.changeLanguage("en")
  })

  it("shows the saved assisted cadence until the duplicate's input changes", async () => {
    const explanation = "Every Monday at 9:00 AM Europe/Berlin"
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      if (String(input).endsWith("/preview_schedule")) {
        const fields = JSON.parse(String(init?.body))
        return jsonResponse({ ...fields, errors: [], schedule_explanation: "Every Friday at 11:00 AM Europe/Berlin" })
      }
      return jsonResponse(
        newFormPayload({
          schedule_input: "moday at 9am in tjhe mornin",
          schedule_timezone: "Europe/Berlin",
          schedule_explanation: explanation
        })
      )
    })
    renderNewForm("/app-shell/repositories/1/scheduled_tasks/new?duplicate=7&revision=v1&account=1")
    expect(await screen.findByText(explanation)).toBeInTheDocument()
    const cadence = screen.getByLabelText("Cadence")
    fireEvent.change(cadence, { target: { value: "0 11 * * 5" } })
    expect(await screen.findByText("Every Friday at 11:00 AM Europe/Berlin")).toBeInTheDocument()
    fireEvent.change(cadence, { target: { value: "moday at 9am in tjhe mornin" } })
    expect(screen.getByText(explanation)).toBeInTheDocument()
  })

  it("opens a copy for review and creates a separate schedule with the saved cadence and source revision", async () => {
    const submissions: unknown[] = []
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      if (String(input).endsWith("/scheduled_tasks") && init?.method === "POST") {
        submissions.push(JSON.parse(String(init.body)).scheduled_task)
        return jsonResponse(taskDetail())
      }
      if (String(input).endsWith("/new?duplicate=7&revision=v1")) {
        return jsonResponse(newFormPayload({ name: "Original", schedule_timezone: "Europe/Berlin", schedule_input: "0 9 * * 1", prompt: "Check changes." }))
      }
      return jsonResponse({})
    })
    renderNewForm("/app-shell/repositories/1/scheduled_tasks/new?duplicate=7&revision=v1&account=1")
    const name = await screen.findByDisplayValue("Original")
    expect(submissions).toEqual([])
    fireEvent.change(name, { target: { value: "My copy" } })
    fireEvent.click(screen.getByRole("button", { name: "Create task" }))
    await waitFor(() =>
      expect(submissions).toEqual([
        expect.objectContaining({
          name: "My copy",
          schedule_timezone: "Europe/Berlin",
          schedule_input: "0 9 * * 1",
          action_source: expect.objectContaining({ account: 1, duplicate: "7", revision: "v1" })
        })
      ])
    )
  })

  it("localizes API-provided auto-approval labels and previews", async () => {
    await i18n.changeLanguage("de")
    const payload = newFormPayload()
    payload.options.auto_approve_modes = [
      { value: "never", label: "Never", preview: "No direct rule; Jobs can still inherit a repository or user default." },
      { value: "if_graders_pass", label: "If graders pass", preview: "Jobs using this rule enter landing after repo-committed graders pass." },
      {
        value: "if_graders_pass_and_tagged_safe",
        label: "If graders pass and tagged safe",
        preview: "Jobs using this rule also need the safe tag before landing."
      }
    ]
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(payload))

    renderNewForm()

    const select = await screen.findByLabelText("Auto-Genehmigung")
    expect(within(select).getByRole("option", { name: "Nie" })).toBeInTheDocument()
    expect(within(select).getByRole("option", { name: "Wenn Grader erfolgreich sind" })).toBeInTheDocument()
    expect(within(select).getByRole("option", { name: "Wenn Grader erfolgreich sind und als sicher markiert" })).toBeInTheDocument()
    expect(screen.getByText("Keine direkte Regel; Jobs können weiterhin eine Repository- oder Benutzervorgabe erben.")).toBeInTheDocument()
    expect(screen.queryByText("Never")).not.toBeInTheDocument()
  })

  it("preserves an edited draft when background data refreshes", async () => {
    const refresh = renderEditForm()
    const name = await screen.findByLabelText("Name")

    fireEvent.change(name, { target: { value: "My unsaved schedule" } })
    expect(screen.queryByRole("option", { name: "replace" })).not.toBeInTheDocument()
    await act(refresh)

    expect(await screen.findByRole("option", { name: "replace" })).toBeInTheDocument()
    expect(screen.getByLabelText("Name")).toHaveValue("My unsaved schedule")
  })

  it("round-trips a one-shot time as the same instant outside UTC", async () => {
    vi.stubEnv("TZ", "America/New_York")
    const fireAt = "2027-01-15T15:30:00.000Z"
    let submittedFireAt: string | undefined
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (init?.method === "PATCH") {
        submittedFireAt = JSON.parse(String(init.body)).scheduled_task.fire_at
      }
      return Promise.resolve(jsonResponse(taskDetail({ task: { kind: "one_shot", fire_at: fireAt } })))
    })

    try {
      const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
      render(
        <QueryClientProvider client={client}>
          <MemoryRouter initialEntries={["/app-shell/scheduled_tasks/7/edit"]}>
            <Routes>
              <Route element={<ScheduledTaskFormRoute mode="edit" />} path="/app-shell/scheduled_tasks/:id/edit" />
            </Routes>
          </MemoryRouter>
        </QueryClientProvider>
      )

      const localInput = await screen.findByLabelText("Fire at")
      expect(localInput).toHaveValue("2027-01-15T10:30")
      fireEvent.click(screen.getByRole("button", { name: "Save" }))

      await waitFor(() => expect(submittedFireAt).toBe(fireAt))
    } finally {
      vi.unstubAllEnvs()
    }
  })

  it("keeps the repository-scoped form inside the standard mobile page gutter", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(newFormPayload()))

    renderNewForm()

    const page = await screen.findByRole("main", { name: "New scheduled task" })
    expect(page).toHaveClass("px-[var(--space-page-x)]")
    expect(page).not.toHaveClass("px-0")
  })

  it("previews the pre-filled placeholder cadence successfully on load", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/scheduled_tasks/preview_schedule" && init?.method === "POST") {
        const body = JSON.parse(String(init.body))
        expect(body.schedule_input).toBe("Every Monday at 9:00 AM")
        return Promise.resolve(
          jsonResponse({
            valid: true,
            schedule_input: "Every Monday at 9:00 AM",
            schedule_format: "rrule",
            schedule_expression: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9;BYMINUTE=0;BYSECOND=0",
            schedule_timezone: "UTC",
            schedule_explanation: "Every Monday at 9:00 AM UTC",
            next_fire_at: null,
            cron_expression: null,
            errors: [],
            source: "natural",
            structured_intent: null
          })
        )
      }
      return Promise.resolve(jsonResponse(newFormPayload()))
    })

    renderNewForm()

    expect(await screen.findByDisplayValue("Every Monday at 9:00 AM")).toBeInTheDocument()
    const promptRadio = screen.getByRole("radio", { name: "Freeform prompt" })
    const skillRadio = screen.getByRole("radio", { name: "Skill" })
    expect(promptRadio.closest("label")).toHaveClass("w-auto")
    expect(promptRadio.closest("label")).not.toHaveClass("w-full")
    expect(skillRadio.closest("label")).toHaveClass("w-auto")
    expect(skillRadio.closest("label")).not.toHaveClass("w-full")
    await waitFor(() => {
      expect(screen.getByText("Every Monday at 9:00 AM UTC")).toBeInTheDocument()
    })
  })

  it("passes recommendation preset query params through to the form payload", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/scheduled_tasks/preview_schedule" && init?.method === "POST") {
        const body = JSON.parse(String(init.body))
        return Promise.resolve(
          jsonResponse({
            valid: true,
            schedule_input: body.schedule_input,
            schedule_format: "rrule",
            schedule_expression: "FREQ=WEEKLY;BYDAY=FR;BYHOUR=9;BYMINUTE=0;BYSECOND=0",
            schedule_timezone: "UTC",
            schedule_explanation: "Every Friday at 9:00 AM UTC",
            next_fire_at: null,
            cron_expression: "0 9 * * 5",
            errors: [],
            source: "cron",
            structured_intent: null
          })
        )
      }
      if (url === "/api/v1/app/repositories/1/scheduled_tasks/new?preset=scheduled_coverage") {
        return Promise.resolve(
          jsonResponse(
            newFormPayload({
              name: "Increase test coverage",
              prompt: "Find under-tested files in {{repo_slug}}.",
              cron_expression: "0 9 * * 5",
              schedule_input: "0 9 * * 5"
            })
          )
        )
      }
      return Promise.reject(new Error(`unexpected fetch ${url}`))
    })

    renderNewForm("/app-shell/repositories/1/scheduled_tasks/new?preset=scheduled_coverage")

    expect(await screen.findByDisplayValue("Increase test coverage")).toBeInTheDocument()
    expect(screen.getByDisplayValue("Find under-tested files in {{repo_slug}}.")).toBeInTheDocument()
  })

  it("uses the plugin repository route param without showing the repository picker", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/scheduled_tasks/preview_schedule" && init?.method === "POST") {
        const body = JSON.parse(String(init.body))
        return Promise.resolve(
          jsonResponse({
            valid: true,
            schedule_input: body.schedule_input,
            schedule_format: "rrule",
            schedule_expression: "FREQ=WEEKLY;BYDAY=FR;BYHOUR=9;BYMINUTE=0;BYSECOND=0",
            schedule_timezone: "UTC",
            schedule_explanation: "Every Friday at 9:00 AM UTC",
            next_fire_at: null,
            cron_expression: "0 9 * * 5",
            errors: [],
            source: "cron",
            structured_intent: null
          })
        )
      }
      if (url === "/api/v1/app/repositories/1/scheduled_tasks/new?preset=scheduled_coverage") {
        return Promise.resolve(
          jsonResponse(
            newFormPayload({
              name: "Increase test coverage",
              prompt: "Find under-tested files in {{repo_slug}}.",
              cron_expression: "0 9 * * 5",
              schedule_input: "0 9 * * 5"
            })
          )
        )
      }
      return Promise.reject(new Error(`unexpected fetch ${url}`))
    })

    renderNewForm("/app-shell/repositories/1/scheduled_tasks/new?preset=scheduled_coverage", "/app-shell/repositories/:repository_id/scheduled_tasks/new")

    expect(screen.queryByLabelText("Repository")).not.toBeInTheDocument()
    expect(await screen.findByDisplayValue("Increase test coverage")).toBeInTheDocument()
  })

  it("labels an LLM-assisted preview as a deterministic explanation with an AI-assist badge", async () => {
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const url = String(input)
      if (url === "/api/v1/app/scheduled_tasks/preview_schedule" && init?.method === "POST") {
        const body = JSON.parse(String(init.body))
        if (body.schedule_input === "moday at 9am in tjhe mornin") {
          return Promise.resolve(
            jsonResponse({
              valid: true,
              schedule_input: "moday at 9am in tjhe mornin",
              schedule_format: "rrule",
              schedule_expression: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9;BYMINUTE=0;BYSECOND=0",
              schedule_timezone: "UTC",
              schedule_explanation: "Every Monday at 9:00 AM UTC",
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
            schedule_timezone: "UTC",
            schedule_explanation: "Every Monday at 9:00 AM UTC",
            next_fire_at: null,
            cron_expression: null,
            errors: [],
            source: "natural",
            structured_intent: null
          })
        )
      }
      return Promise.resolve(jsonResponse(newFormPayload()))
    })

    renderNewForm()

    const input = await screen.findByPlaceholderText("Every Monday at 9:00 AM")
    fireEvent.change(input, { target: { value: "moday at 9am in tjhe mornin" } })

    await waitFor(() => {
      expect(screen.getByText("(via AI assist)")).toBeInTheDocument()
    })
  })
})

describe("ScheduledTaskFormRoute top-level repository picker", () => {
  afterEach(() => vi.restoreAllMocks())

  function renderTopLevelNewForm(search = "") {
    vi.spyOn(window, "fetch").mockImplementation((input) => {
      const url = String(input)
      if (url === "/api/v1/app/scheduled_tasks/new") {
        return Promise.resolve(
          jsonResponse({
            repositories: [
              { id: 1, slug: "acme/widgets", repository_path: "/repositories/1" },
              { id: 2, slug: "acme/gadgets", repository_path: "/repositories/2" }
            ]
          })
        )
      }
      if (url.startsWith("/api/v1/app/repositories/1/scheduled_tasks/new")) {
        return Promise.resolve(jsonResponse(newFormPayload()))
      }
      return Promise.reject(new Error(`unexpected fetch ${url}`))
    })

    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/app-shell/scheduled_tasks/new" + search]}>
          <Routes>
            <Route element={<ScheduledTaskFormRoute mode="new" />} path="/app-shell/scheduled_tasks/new" />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    )
  }

  it("gates the new-task form behind a mandatory repository pick", async () => {
    renderTopLevelNewForm()

    const select = await screen.findByLabelText("Repository")
    expect(screen.queryByRole("button", { name: "Create task" })).not.toBeInTheDocument()

    fireEvent.change(select, { target: { value: "1" } })
    fireEvent.click(screen.getByRole("button", { name: "Continue" }))

    expect(await screen.findByRole("button", { name: "Create task" })).toBeInTheDocument()
  })

  it("carries the selected Calendar day through the repository picker as an editable local one-shot", async () => {
    renderTopLevelNewForm("?account=1&follow_up=2031-03-09")
    fireEvent.change(await screen.findByLabelText("Repository"), { target: { value: "1" } })
    fireEvent.click(screen.getByRole("button", { name: "Continue" }))
    expect(await screen.findByDisplayValue("2031-03-09T09:00")).toBeInTheDocument()
    expect(screen.getByDisplayValue("one_shot")).toBeInTheDocument()
    expect(screen.getByDisplayValue("Schedule follow-up")).toBeInTheDocument()
  })

  it("disables Continue until a repository is picked", async () => {
    renderTopLevelNewForm()

    const continueButton = await screen.findByRole("button", { name: "Continue" })
    expect(continueButton).toBeDisabled()
  })
})
