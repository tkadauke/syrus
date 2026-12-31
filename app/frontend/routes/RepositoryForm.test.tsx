import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, Route, Routes } from "react-router-dom"
import { describe, expect, it, vi, afterEach } from "vitest"
import { RepositoryFormRoute } from "./RepositoryForm"

function editPayload(overrides: Record<string, unknown> = {}) {
  return {
    repository: {
      id: 1,
      owner: "acme",
      name: "widgets",
      slug: "acme/widgets",
      default_branch: "main",
      upstream_owner: "",
      upstream_name: "",
      upstream_default_branch: "",
      trigger_label: "syrus",
      polling_enabled: true,
      prepare_enabled: true,
      pr_cost_footer_enabled: true,
      auto_merge_enabled: false,
      trust_clean_rebase_grade: false,
      landing_concurrency: 1,
      pr_check_gate: "all",
      known_flaky_failure_dismissal_enabled: false,
      known_flaky_failure_min_score: null,
      ci_repair_enabled: true,
      main_branch_health_enabled: false,
      main_branch_repair_enabled: false,
      main_branch_repair_blocks_work: true,
      main_branch_repair_auto_approve: false,
      treat_grader_timeouts_as_failures: true,
      fork_syncable: false,
      fork_auto_sync_enabled: false,
      external_pr_ingestion_enabled: false,
      distributed_workflow_dag_enabled: false,
      auto_approve_mode: "manual",
      feedback_policy: "confirm",
      review_policy: "self",
      epic_dependency_policy: "linear",
      github_owner_id: null,
      github_repository_id: null,
      repository_path: "/repositories/1",
      archived: false,
      archived_at: null
    },
    user_agent_provider_label: "Claude",
    ui_settings: [
      {
        id: "main_branch_health.repository_settings",
        component: "main_branch_health/RepositorySettings",
        order: 10
      }
    ],
    app_archive_repository_path: "/api/v1/app/repositories/1/archive",
    app_unarchive_repository_path: "/api/v1/app/repositories/1/unarchive",
    input_source_types: [
      {
        type: "InputSources::Linear",
        type_key: "linear",
        label: "Linear",
        schema: [
          { key: "api_key", type: "password", required: true, label: "API key", scope: "credentials" },
          { key: "team_id", type: "linear_team", required: true, label: "Team", scope: "config", depends_on: "api_key" },
          { key: "label_filter", type: "string", required: false, label: "Label filter", scope: "config" }
        ],
        source: null,
        path: "/api/v1/app/repositories/1/input_sources/linear"
      }
    ],
    auto_approve_modes: [{ value: "manual", label: "Manual", preview: "Nothing auto-approves." }],
    repositories_path: "/repositories",
    ...overrides
  }
}

function membershipsPayload(overrides: Record<string, unknown> = {}) {
  return {
    repository: { id: 1, slug: "acme/widgets", repository_path: "/repositories/1" },
    memberships: [],
    team_grants: [],
    github_collaborator_discrepancies: [],
    ...overrides
  }
}

let previewMode = "ask"

function mockFetch(repositoryOverrides: Record<string, unknown> = {}, finalApprovers: unknown[] = [], membershipsOverrides: Record<string, unknown> = {}) {
  return vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    const url = String(input)
    const method = init?.method || "GET"

    if (url === "/api/v1/app/repositories/1/edit") {
      return Promise.resolve(jsonResponse(editPayload({ repository: { ...editPayload().repository, ...repositoryOverrides } })))
    }
    if (url === "/api/v1/app/repositories/1/memberships" && method === "GET") {
      return Promise.resolve(jsonResponse(membershipsPayload(membershipsOverrides)))
    }
    if (url === "/api/v1/app/repositories/1/memberships" && method === "POST") {
      return Promise.resolve(
        jsonResponse({
          membership: {
            id: 12,
            role: "write",
            created_at: "2026-01-03T00:00:00Z",
            github_permission_mismatch_reason: null,
            github_permission_mismatch_checked_at: null,
            user: { id: 3, email_address: "writer@example.com", name: "Writer Person" }
          },
          message: "writer@example.com added as write."
        })
      )
    }
    if (url === "/api/v1/app/repositories/owners") {
      return Promise.resolve(jsonResponse({ error: "no_token" }))
    }
    if (url === "/api/v1/app/repositories/1/input_sources/linear" && method === "GET") {
      return Promise.resolve(jsonResponse({ input_source: null }))
    }
    if (url === "/api/v1/app/linear/teams" && method === "POST") {
      return Promise.resolve(jsonResponse({ teams: [{ id: "linear-team-1", name: "Engineering" }] }))
    }
    if (url === "/api/v1/app/repositories/1" && method === "PATCH") {
      Object.assign(repositoryOverrides, JSON.parse(String(init?.body)).repository)
      return Promise.resolve(
        jsonResponse({
          message: "Saved.",
          redirect_to: "/repositories/1",
          repository: { id: 1 },
          credential_status: { mode: "app" }
        })
      )
    }
    if (url === "/api/v1/app/repositories/1/archive" && method === "POST") {
      return Promise.resolve(
        jsonResponse({ message: "acme/widgets archived.", active_repositories: [], archived_repositories: [], new_repository_path: "/repositories/new" })
      )
    }
    if (url === "/api/v1/app/repositories/1/unarchive" && method === "POST") {
      return Promise.resolve(
        jsonResponse({ message: "acme/widgets unarchived.", active_repositories: [], archived_repositories: [], new_repository_path: "/repositories/new" })
      )
    }
    if (url === "/api/v1/app/repositories/1/input_sources/linear" && method === "PATCH") {
      return Promise.resolve(
        jsonResponse({
          input_source: {
            id: 5,
            type: "InputSources::Linear",
            type_key: "linear",
            label: "Linear",
            polling_enabled: false,
            values: {},
            last_poll_started_at: null,
            issues_ingested_count: 0
          },
          message: "Linear settings saved."
        })
      )
    }
    if (url === "/api/v1/app/repositories/1/preview_preference" && method === "GET") {
      return Promise.resolve(jsonResponse({ repository_id: 1, mode: previewMode, modes: ["static", "interactive", "ask"] }))
    }
    if (url === "/api/v1/app/repositories/1/preview_preference" && method === "PATCH") {
      previewMode = JSON.parse(String(init?.body)).mode
      return Promise.resolve(jsonResponse({ repository_id: 1, mode: previewMode, modes: ["static", "interactive", "ask"] }))
    }
    if (url === "/api/v1/app/repositories/1/final_approvers" && method === "GET") {
      return Promise.resolve(jsonResponse({ final_approvers: finalApprovers }))
    }
    if (url === "/api/v1/app/repositories/1/final_approvers" && method === "POST") {
      return Promise.resolve(
        jsonResponse({
          final_approver: { id: 99, created_at: "2026-01-01T00:00:00Z", user: { id: 5, name: "New Approver", email_address: "new-approver@example.com" } },
          message: "new-approver@example.com added as final approver."
        })
      )
    }

    return Promise.resolve(jsonResponse({}))
  })
}

function renderRoute(initialEntry = "/repositories/1/edit", client = new QueryClient({ defaultOptions: { queries: { retry: false } } })) {
  const view = render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[initialEntry]}>
        <Routes>
          <Route element={<RepositoryFormRoute mode="edit" />} path="/repositories/:id/edit" />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
  return { client, ...view }
}

describe("RepositoryForm plugin input-source decoupling", () => {
  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it("lets the landing concurrency field be cleared and retyped without clamping mid-edit", async () => {
    mockFetch()
    renderRoute()

    await screen.findByLabelText("Trigger label")
    const input = screen.getByRole("spinbutton", { name: /Concurrent landing units/ })
    expect(input).toHaveAttribute("min", "1")
    expect(input).toHaveAttribute("max", "5")

    fireEvent.change(input, { target: { value: "" } })
    expect(input).toHaveValue(null)

    fireEvent.change(input, { target: { value: "3" } })
    expect(input).toHaveValue(3)

    fireEvent.blur(input)
    expect(input).toHaveValue(3)
  })

  it("preserves unsaved settings when the edit payload refetches", async () => {
    mockFetch()
    const { client } = renderRoute()

    const trigger = await screen.findByLabelText("Trigger label")
    fireEvent.change(trigger, { target: { value: "unsaved-label" } })
    client.setQueryData(["repositories", "edit", "1"], editPayload({ trigger_label: "server-label" }))

    await waitFor(() => expect(screen.getByLabelText("Trigger label")).toHaveValue("unsaved-label"))
  })

  it("reopens with the settings from the latest save instead of the cached pre-save payload", async () => {
    mockFetch()
    const { client, unmount } = renderRoute()

    fireEvent.change(await screen.findByLabelText("Trigger label"), { target: { value: "saved-label" } })
    fireEvent.click(screen.getByRole("button", { name: "Save Repository" }))

    await waitFor(() => {
      expect(client.getQueryData<ReturnType<typeof editPayload>>(["repositories", "edit", "1"])?.repository.trigger_label).toBe("saved-label")
    })

    unmount()
    renderRoute("/repositories/1/edit", client)

    expect(await screen.findByLabelText("Trigger label")).toHaveValue("saved-label")
  })

  it("contains the edit page to the mobile viewport instead of widening the page", async () => {
    mockFetch()
    renderRoute()

    const main = await screen.findByRole("main", { name: "Edit Repository" })

    expect(main).toHaveClass("w-full", "min-w-0", "max-w-3xl", "overflow-x-hidden", "px-4", "sm:p-6")
    expect(await screen.findByRole("heading", { level: 1, name: "Edit acme/widgets" })).toHaveClass("min-w-0", "[overflow-wrap:anywhere]")
  })

  it("labels main branch health monitoring separately from broken-main pausing", async () => {
    mockFetch({
      main_branch_health_enabled: true,
      main_branch_repair_blocks_work: false
    })
    renderRoute()

    const monitor = await screen.findByLabelText("Monitor main branch health")
    const pause = screen.getByLabelText("Pause work when main is broken")

    expect(monitor).toBeChecked()
    expect(pause).not.toBeChecked()
  })

  it("shows the repository CI repair toggle", async () => {
    mockFetch({ ci_repair_enabled: false })
    renderRoute()

    expect(await screen.findByLabelText("Automatically repair failing pull request CI")).not.toBeChecked()
  })

  it("renders repository setting checkboxes as block-level rows", async () => {
    mockFetch()
    renderRoute()

    const trigger = await screen.findByLabelText<HTMLInputElement>("Trigger label")
    const polling = within(trigger.form!).getByLabelText("Polling enabled")
    const prepare = screen.getByLabelText("Run prepare step on this repository's Workflows")
    const autoMerge = screen.getByLabelText("Auto-merge approved Syrus PRs")
    const distributedDag = screen.getByLabelText("Use distributed workflow DAG execution for eligible steps")

    for (const checkbox of [polling, prepare, autoMerge, distributedDag]) {
      const label = checkbox.closest("label")
      expect(label).toHaveClass("flex")
      expect(label).not.toHaveClass("inline-flex")
    }

    expect(
      screen.getByText("Requires the instance-wide distributed workflow feature; eligible graders use immutable checkouts and RunHostAdmission.")
    ).toBeInTheDocument()
  })

  it("associates core repository field labels with controls and help text", async () => {
    mockFetch()
    renderRoute()

    const owner = await screen.findByLabelText("Working owner")
    expect(owner).toHaveAttribute("id")
    expect(screen.getByText("Working owner")).toHaveAttribute("for", owner.id)

    const trigger = screen.getByLabelText("Trigger label")
    const triggerHint = screen.getByText("Issues with this label are picked up by the poller.")
    expect(trigger).toHaveAttribute("aria-describedby", triggerHint.id)
  })

  it("associates repository select fields with their hints", async () => {
    mockFetch()
    renderRoute()

    const feedbackPolicy = await screen.findByLabelText("Feedback policy")
    const feedbackHint = screen.getByText("Job owner comments always trigger automatically. External commenters require confirmation.")
    expect(feedbackPolicy.tagName).toBe("SELECT")
    expect(feedbackPolicy).toHaveAttribute("aria-describedby", feedbackHint.id)

    const reviewPolicy = screen.getByLabelText("Review policy")
    const reviewHint = screen.getByText(/Controls whose approval is required before a Job lands/)
    expect(reviewPolicy).toHaveAttribute("aria-describedby", reviewHint.id)
  })

  it("associates core repository field labels with controls and help text", async () => {
    mockFetch()
    renderRoute()

    const owner = await screen.findByLabelText("Working owner")
    expect(owner).toHaveAttribute("id")
    expect(screen.getByText("Working owner")).toHaveAttribute("for", owner.id)

    const trigger = screen.getByLabelText("Trigger label")
    const triggerHint = screen.getByText("Issues with this label are picked up by the poller.")
    expect(trigger).toHaveAttribute("aria-describedby", triggerHint.id)
  })

  it("associates repository select fields with their hints", async () => {
    mockFetch()
    renderRoute()

    const feedbackPolicy = await screen.findByLabelText("Feedback policy")
    const feedbackHint = screen.getByText("Job owner comments always trigger automatically. External commenters require confirmation.")
    expect(feedbackPolicy.tagName).toBe("SELECT")
    expect(feedbackPolicy).toHaveAttribute("aria-describedby", feedbackHint.id)

    const reviewPolicy = screen.getByLabelText("Review policy")
    const reviewHint = screen.getByText(/Controls whose approval is required before a Job lands/)
    expect(reviewPolicy).toHaveAttribute("aria-describedby", reviewHint.id)
  })

  it("associates core repository field labels with controls and help text", async () => {
    mockFetch()
    renderRoute()

    const owner = await screen.findByLabelText("Working owner")
    expect(owner).toHaveAttribute("id")
    expect(screen.getByText("Working owner")).toHaveAttribute("for", owner.id)

    const trigger = screen.getByLabelText("Trigger label")
    const triggerHint = screen.getByText("Issues with this label are picked up by the poller.")
    expect(trigger).toHaveAttribute("aria-describedby", triggerHint.id)
  })

  it("associates repository select fields with their hints", async () => {
    mockFetch()
    renderRoute()

    const feedbackPolicy = await screen.findByLabelText("Feedback policy")
    const feedbackHint = screen.getByText("Job owner comments always trigger automatically. External commenters require confirmation.")
    expect(feedbackPolicy.tagName).toBe("SELECT")
    expect(feedbackPolicy).toHaveAttribute("aria-describedby", feedbackHint.id)

    const reviewPolicy = screen.getByLabelText("Review policy")
    const reviewHint = screen.getByText(/Controls whose approval is required before a Job lands/)
    expect(reviewPolicy).toHaveAttribute("aria-describedby", reviewHint.id)
  })

  it("keeps monitoring enabled when enabling main branch repair or broken-main pausing", async () => {
    mockFetch({
      main_branch_health_enabled: false,
      main_branch_repair_enabled: false,
      main_branch_repair_blocks_work: false
    })
    renderRoute()

    const monitor = await screen.findByLabelText("Monitor main branch health")
    fireEvent.click(screen.getByLabelText("Automatically create a fix job when main breaks"))

    expect(monitor).toBeChecked()

    fireEvent.click(monitor)
    expect(monitor).not.toBeChecked()

    fireEvent.click(screen.getByLabelText("Pause work when main is broken"))
    expect(monitor).toBeChecked()
  })

  it("clears repair and pause settings when monitoring is disabled", async () => {
    mockFetch({
      main_branch_health_enabled: true,
      main_branch_repair_enabled: true,
      main_branch_repair_blocks_work: true,
      main_branch_repair_auto_approve: true
    })
    renderRoute()

    fireEvent.click(await screen.findByLabelText("Monitor main branch health"))

    expect(screen.getByLabelText("Automatically create a fix job when main breaks")).not.toBeChecked()
    expect(screen.getByLabelText("Pause work when main is broken")).not.toBeChecked()
    expect(screen.getByLabelText("Auto-approve successful main branch fix jobs")).not.toBeChecked()
  })

  it("does not render stale repair settings as enabled when monitoring is disabled", async () => {
    mockFetch({
      main_branch_health_enabled: false,
      main_branch_repair_enabled: true,
      main_branch_repair_blocks_work: true,
      main_branch_repair_auto_approve: true
    })
    renderRoute()

    expect(await screen.findByLabelText("Monitor main branch health")).not.toBeChecked()
    expect(screen.getByLabelText("Automatically create a fix job when main breaks")).not.toBeChecked()
    expect(screen.getByLabelText("Pause work when main is broken")).not.toBeChecked()
    expect(screen.getByLabelText("Auto-approve successful main branch fix jobs")).not.toBeChecked()
  })

  it("enables monitoring and repair when enabling main branch repair auto-approval", async () => {
    mockFetch({
      main_branch_health_enabled: false,
      main_branch_repair_enabled: false,
      main_branch_repair_auto_approve: false
    })
    renderRoute()

    const monitor = await screen.findByLabelText("Monitor main branch health")
    const repair = screen.getByLabelText("Automatically create a fix job when main breaks")
    const autoApprove = screen.getByLabelText("Auto-approve successful main branch fix jobs")

    fireEvent.click(autoApprove)

    expect(monitor).toBeChecked()
    expect(repair).toBeChecked()
    expect(autoApprove).toBeChecked()
  })

  it("saves core repository settings even when a plugin's required fields are empty", async () => {
    const fetchSpy = mockFetch()
    renderRoute()

    await screen.findByRole("heading", { name: "Linear" })

    const saveButton = screen.getByRole("button", { name: "Save Repository" })
    fireEvent.click(saveButton)

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1", expect.objectContaining({ method: "PATCH" }))
    })
  })

  it("submits the complete repository settings payload", async () => {
    const fetchSpy = mockFetch()
    renderRoute()

    await screen.findByRole("heading", { name: "Linear" })

    const trigger = screen.getByLabelText<HTMLInputElement>("Trigger label")
    fireEvent.change(trigger, { target: { value: "delegate" } })
    fireEvent.change(screen.getByLabelText("Auto-approval fallback"), { target: { value: "manual" } })
    fireEvent.click(within(trigger.form!).getByLabelText("Polling enabled"))
    fireEvent.change(screen.getByLabelText("When pull request CI checks hold a Job out of the landing queue"), { target: { value: "own_only" } })
    fireEvent.click(screen.getByLabelText("Ingest externally-filed pull requests as Jobs"))
    fireEvent.click(screen.getByRole("button", { name: "Save Repository" }))

    await waitFor(() => {
      const patchCall = fetchSpy.mock.calls.find((call) => call[0] === "/api/v1/app/repositories/1" && call[1]?.method === "PATCH")
      expect(JSON.parse(String(patchCall?.[1]?.body))).toEqual({
        repository: {
          owner: "acme",
          name: "widgets",
          default_branch: "main",
          upstream_owner: "",
          upstream_name: "",
          upstream_default_branch: "",
          trigger_label: "delegate",
          polling_enabled: false,
          prepare_enabled: true,
          pr_cost_footer_enabled: true,
          auto_merge_enabled: false,
          trust_clean_rebase_grade: false,
          landing_concurrency: 1,
          pr_check_gate: "own_only",
          known_flaky_failure_dismissal_enabled: false,
          known_flaky_failure_min_score: null,
          ci_repair_enabled: true,
          main_branch_health_enabled: false,
          main_branch_repair_enabled: false,
          main_branch_repair_blocks_work: false,
          main_branch_repair_auto_approve: false,
          treat_grader_timeouts_as_failures: true,
          fork_auto_sync_enabled: false,
          external_pr_ingestion_enabled: true,
          distributed_workflow_dag_enabled: false,
          auto_approve_mode: "manual",
          feedback_policy: "confirm",
          review_policy: "self",
          epic_dependency_policy: "linear",
          question_eagerness: null,
          question_answer_timeout_seconds: null,
          github_owner_id: "",
          github_repository_id: ""
        }
      })
    })
  })

  it("enables known-flaky dismissal and submits the configured minimum score", async () => {
    const fetchSpy = mockFetch()
    renderRoute()

    await screen.findByRole("heading", { name: "Linear" })

    fireEvent.click(screen.getByLabelText("Dismiss required-grader failures that are already confirmed flaky"))
    fireEvent.change(screen.getByLabelText("Minimum flakiness score to treat as confirmed"), { target: { value: "0.25" } })
    fireEvent.click(screen.getByRole("button", { name: "Save Repository" }))

    await waitFor(() => {
      const patchCall = fetchSpy.mock.calls.find((call) => call[0] === "/api/v1/app/repositories/1" && call[1]?.method === "PATCH")
      const body = JSON.parse(String(patchCall?.[1]?.body))
      expect(body.repository.known_flaky_failure_dismissal_enabled).toBe(true)
      expect(body.repository.known_flaky_failure_min_score).toBe(0.25)
    })
  })

  it("still saves the plugin section independently via its own button, without touching core settings", async () => {
    const fetchSpy = mockFetch()
    renderRoute()

    await screen.findByRole("heading", { name: "Linear" })

    fireEvent.change(screen.getByLabelText("API key"), { target: { value: "shh-secret" } })

    const linearSaveButton = screen.getByRole("button", { name: "Save Linear settings" })
    fireEvent.click(linearSaveButton)

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/input_sources/linear", expect.objectContaining({ method: "PATCH" }))
    })

    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/repositories/1", expect.objectContaining({ method: "PATCH" }))
  })

  it("fetches Linear teams with a debounced POST body instead of a query-string key", async () => {
    const fetchSpy = mockFetch()
    renderRoute()

    await screen.findByRole("heading", { name: "Linear" })
    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/input_sources/linear", expect.objectContaining({ credentials: "same-origin" }))
    })
    fireEvent.change(screen.getByLabelText("API key"), { target: { value: "lin_api_secret" } })

    expect(fetchSpy).not.toHaveBeenCalledWith(expect.stringContaining("/api/v1/app/linear/teams?"), expect.anything())

    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/linear/teams", expect.objectContaining({ method: "POST" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/linear/teams",
        expect.objectContaining({
          method: "POST",
          body: JSON.stringify({ api_key: "lin_api_secret" })
        })
      )
    })
    expect(fetchSpy).not.toHaveBeenCalledWith(expect.stringContaining("/api/v1/app/linear/teams?"), expect.anything())
  })

  it("scrolls the auto-merge setting into view when linked to via the #auto-merge hash", async () => {
    mockFetch()
    const scrollIntoView = vi.fn()
    Object.defineProperty(window.HTMLElement.prototype, "scrollIntoView", { configurable: true, value: scrollIntoView })

    renderRoute("/repositories/1/edit#auto-merge")

    await screen.findByRole("heading", { name: "Linear" })

    await waitFor(() => expect(scrollIntoView).toHaveBeenCalledWith({ block: "center" }))
  })

  it("does not show the final approvers section for the default self review policy", async () => {
    mockFetch({ review_policy: "self" })
    renderRoute()

    await screen.findByRole("heading", { name: "Linear" })

    expect(screen.queryByRole("heading", { name: "Final approvers" })).not.toBeInTheDocument()
  })

  it("shows the user's own HTML preview default and saves a change to it separately from the repository form", async () => {
    previewMode = "ask"
    const fetchSpy = mockFetch()
    renderRoute()

    const heading = await screen.findByRole("heading", { name: "HTML previews" })
    const section = within(heading.closest("section")!)
    const select = await section.findByLabelText("HTML preview default")
    await waitFor(() => expect(select).toHaveValue("ask"))
    expect(section.getByText(/choose static or interactive every time/i)).toBeInTheDocument()

    fireEvent.change(select, { target: { value: "interactive" } })

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith(
        "/api/v1/app/repositories/1/preview_preference",
        expect.objectContaining({ method: "PATCH", body: JSON.stringify({ mode: "interactive" }) })
      )
    })
    await waitFor(() => expect(select).toHaveValue("interactive"))
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/repositories/1", expect.objectContaining({ method: "PATCH" }))
  })

  it("shows the final approvers section and lists existing approvers when review policy is final_say", async () => {
    mockFetch({ review_policy: "final_say" }, [
      { id: 1, created_at: "2026-01-01T00:00:00Z", user: { id: 2, name: "Ada Lovelace", email_address: "ada@example.com" } }
    ])
    renderRoute()

    await screen.findByRole("heading", { name: "Final approvers" })
    expect(await screen.findByText("ada@example.com")).toBeInTheDocument()
  })

  it("reveals the final approvers section after switching the review policy dropdown to final_say", async () => {
    mockFetch({ review_policy: "self" })
    renderRoute()

    await screen.findByRole("heading", { name: "Linear" })
    expect(screen.queryByRole("heading", { name: "Final approvers" })).not.toBeInTheDocument()

    fireEvent.change(screen.getByLabelText("Review policy"), { target: { value: "final_say" } })

    await screen.findByRole("heading", { name: "Final approvers" })
  })

  it("adds a final approver by email", async () => {
    const fetchSpy = mockFetch({ review_policy: "final_say" })
    renderRoute()

    const heading = await screen.findByRole("heading", { name: "Final approvers" })
    expect(await screen.findByText("No final approvers yet.")).toBeInTheDocument()

    const section = within(heading.closest("section")!)
    fireEvent.change(section.getByLabelText("Email"), { target: { value: "new-approver@example.com" } })
    fireEvent.click(section.getByRole("button", { name: "Add" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/final_approvers", expect.objectContaining({ method: "POST" }))
    })

    expect(await screen.findByText("new-approver@example.com")).toBeInTheDocument()
  })

  it("associates final approver and input source labels with controls", async () => {
    mockFetch({ review_policy: "final_say" })
    renderRoute()

    const heading = await screen.findByRole("heading", { name: "Final approvers" })
    const section = within(heading.closest("section")!)
    const email = section.getByLabelText("Email")
    expect(section.getByText("Email")).toHaveAttribute("for", email.id)

    const apiKey = screen.getByLabelText("API key")
    expect(apiKey).toHaveAttribute("type", "password")
    expect(screen.getByText("API key")).toHaveAttribute("for", apiKey.id)
  })

  describe("repository member management", () => {
    it("lists current members embedded in the edit page", async () => {
      mockFetch({}, [], {
        memberships: [
          {
            id: 10,
            role: "admin",
            created_at: "2026-01-01T00:00:00Z",
            github_permission_mismatch_reason: null,
            github_permission_mismatch_checked_at: null,
            user: { id: 1, email_address: "owner@example.com", name: "Ada Lovelace" }
          }
        ]
      })
      renderRoute()

      expect(await screen.findByRole("heading", { name: "Members" })).toBeInTheDocument()
      expect(await screen.findByText("Ada Lovelace")).toBeInTheDocument()
      expect(screen.getByText("owner@example.com")).toBeInTheDocument()
    })

    it("adds a member by email from the edit page, without a separate Members tab", async () => {
      const fetchSpy = mockFetch()
      renderRoute()

      // The "Add a member" form is its own section, a sibling of the
      // members-list section -- no final approvers section renders for the
      // default "self" review policy, so the Email field is unambiguous here.
      await screen.findByRole("heading", { name: "Members" })
      const email = screen.getByLabelText<HTMLInputElement>("Email")
      fireEvent.change(email, { target: { value: "writer@example.com" } })
      fireEvent.click(within(email.form!).getByRole("button", { name: "Add" }))

      await waitFor(() => {
        expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/memberships", expect.objectContaining({ method: "POST" }))
      })
      expect(await screen.findByText("Writer Person")).toBeInTheDocument()
    })
  })
})

describe("RepositoryForm danger zone", () => {
  afterEach(() => vi.restoreAllMocks())

  it("exposes Archive in the edit form but not on the index -- index has no such control", async () => {
    mockFetch()
    renderRoute()

    expect(await screen.findByRole("heading", { name: "Danger zone" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Archive" })).toBeInTheDocument()
  })

  it("opens the confirm dialog before archiving", async () => {
    mockFetch()
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Archive" }))

    const dialog = await screen.findByRole("dialog")
    expect(within(dialog).getByRole("button", { name: "Archive" })).toHaveClass("bg-danger")
  })

  it("calls the archive API when the user confirms, using the slug in the confirm message", async () => {
    const fetchSpy = mockFetch()
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Archive" }))

    const dialog = await screen.findByRole("dialog", { name: /acme\/widgets/ })
    fireEvent.click(within(dialog).getByRole("button", { name: "Archive" }))
    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/archive", expect.objectContaining({ method: "POST" }))
    })
  })

  it("does not call the archive API when the user cancels", async () => {
    const fetchSpy = mockFetch()
    renderRoute()

    fireEvent.click(await screen.findByRole("button", { name: "Archive" }))

    fireEvent.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Cancel" }))
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument())
    expect(fetchSpy).not.toHaveBeenCalledWith("/api/v1/app/repositories/1/archive", expect.objectContaining({ method: "POST" }))
  })

  it("offers Unarchive instead of Archive once the repository is archived", async () => {
    const fetchSpy = mockFetch({ archived: true, archived_at: "2026-01-01T00:00:00Z" })
    renderRoute()

    expect(await screen.findByRole("button", { name: "Unarchive" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Archive" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Unarchive" }))

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/repositories/1/unarchive", expect.objectContaining({ method: "POST" }))
    })
  })
})
