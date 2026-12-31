import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { describe, expect, it, vi, afterEach, beforeEach } from "vitest"
import type { BootstrapPayload } from "../api/bootstrap"
import type { FullSetupStatusPayload } from "../api/setup"
import { OnboardingRoute } from "./Onboarding"
import i18n from "../i18n"

// Completed onboarding steps used to collapse to a bare "Complete" badge
// with no way back into the setting they configured (GitHub token, agent
// credentials, repositories, account). These specs guard that every
// completed step still exposes an actionable control alongside the badge,
// per the "let the user change/edit them after the fact" bug.
type OnboardingBootstrap = BootstrapPayload & { setup_status: FullSetupStatusPayload }

function bootstrap(overrides: Partial<OnboardingBootstrap> = {}): OnboardingBootstrap {
  return {
    current_user: {
      id: 1,
      email_address: "operator@example.com",
      name: "Operator",
      first_name: null,
      last_name: null,
      display_name: "Operator",
      admin: true,
      role: "admin",
      scheduling_paused: false,
      landing_paused: false,
      agent_provider: "claude",
      chat_provider: "claude",
      agent_max_turns: 200,
      gemini_configured: false,
      theme: "light",
      locale: "en"
    },
    team_user_count: 1,
    app: {
      revision: "dev",
      revision_url: null,
      version: null,
      built_at: null,
      bug_report_mode: null,
      report_issue_repo_slug: "tkadauke/syrus"
    },
    setup_status: {
      state: "first_successful_job",
      next_step: null,
      next_step_path: null,
      first_admin: true,
      credentials_configured: true,
      repository_configured: true,
      first_job_started: true,
      first_successful_job_completed: true,
      first_epic_created: true,
      first_epic_started: true,
      first_epic_landed: true,
      onboarding_chat_started: true,
      credential_status: {
        github: true,
        github_pat: true,
        github_app: true,
        agent: true,
        active_agent_provider: "claude"
      },
      readiness: { status: "ok", checks: [] },
      counts: { repositories: 1, jobs: 1, successful_jobs: 1 }
    },
    public: {
      first_signup: false,
      signups_open: false,
      signup_path: "/users/new",
      sign_in_path: "/session/new",
      docs_url: "https://syrus.dev/docs/getting-started",
      evaluation_url: "https://syrus.dev/docs/deployment/docker-compose"
    },
    csrf_token: "csrf-token",
    unread_notifications_count: 0,
    ...overrides
  } as unknown as OnboardingBootstrap
}

function renderOnboarding(payload: OnboardingBootstrap | null) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  client.setQueryData(["setup"], payload?.setup_status)
  client.setQueryData(["permissions"], {
    profiles: [
      { key: "full_access@v1", label: "Full access", description: "" },
      { key: "ask_on_first_use@v1", label: "Ask on first use", description: "" },
      { key: "restricted@v1", label: "Restricted", description: "" }
    ],
    current_profiles: { interactive_chat: null, coding_chat: null, local_chat: null },
    permission_hub_mode: "simple",
    rules: [],
    inherited: []
  })
  return render(
    <QueryClientProvider client={client}>
      <MemoryRouter>
        <OnboardingRoute bootstrap={payload} />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

describe("OnboardingRoute — revisiting completed steps", () => {
  beforeEach(() => {
    // Reopening the GitHub/agent modals triggers their own nested queries
    // (bootstrap refetch, GitHub App registration status, a Claude CLI
    // preflight probe); stub a generic response shape broad enough to
    // satisfy all of them so opening the modals doesn't blow up on
    // unrelated code paths.
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(
        jsonResponse({
          credential_test: { credential: "claude", ok: false, message: "", details: {} }
        })
      )
    )
  })

  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  it("renders after bootstrap becomes available without changing its hook order", () => {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const view = render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <OnboardingRoute bootstrap={null} />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(screen.getByText("Loading setup status...")).toBeInTheDocument()

    client.setQueryData(["setup"], bootstrap().setup_status)
    expect(() =>
      view.rerender(
        <QueryClientProvider client={client}>
          <MemoryRouter>
            <OnboardingRoute bootstrap={bootstrap()} />
          </MemoryRouter>
        </QueryClientProvider>
      )
    ).not.toThrow()
    expect(screen.getByRole("heading", { name: "Set up Syrus" })).toBeInTheDocument()
  })

  it("explains and applies a container-aware starting permission posture", async () => {
    const fallback = vi.mocked(window.fetch).getMockImplementation()!
    vi.mocked(window.fetch).mockImplementation(async (input, init) => {
      if (String(input) === "/api/v1/app/permission_rules/apply_starting_profile" && init?.method === "POST") {
        return jsonResponse({ profile: "ask_on_first_use@v1", subject_selector_types: ["interactive_chat", "coding_chat", "local_chat"] })
      }
      return fallback(input, init)
    })
    renderOnboarding(bootstrap({ setup_status: { ...bootstrap().setup_status!, first_epic_landed: false } }))

    expect(screen.getByText(/containers against cloned workspaces/)).toBeInTheDocument()
    expect(screen.getByText(/confinement, network policy, authorization ceilings/)).toBeInTheDocument()
    expect(screen.getByText(/skip this choice/)).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Change later in Permissions" })).toHaveAttribute("href", "/settings/permissions")

    fireEvent.click(screen.getByRole("button", { name: "Choose Ask on first use" }))
    await waitFor(() =>
      expect(window.fetch).toHaveBeenCalledWith(
        "/api/v1/app/permission_rules/apply_starting_profile",
        expect.objectContaining({ body: JSON.stringify({ profile: "ask_on_first_use@v1" }), method: "POST" })
      )
    )
  })

  it("keeps the report inside the Repository step modal", async () => {
    vi.mocked(window.fetch).mockImplementation(() =>
      Promise.resolve(
        jsonResponse({
          readiness: {
            status: "ready_with_warnings",
            summary: "Ready with warnings",
            revision: "abc123",
            repository_size_bytes: 42,
            file_count: 2,
            checks: [{ key: "configuration", level: "warning", message: ".syrus.yml is absent; commands are inferred." }],
            prepare_commands: ["bundle install"],
            grader_commands: ["bin/rspec"],
            required_capabilities: { os: ["linux"] },
            execution_scopes: [
              {
                key: "workflow",
                label: "Workflow workspace",
                command: "bundle install",
                capabilities: { os: ["linux"] },
                queue_name: "runs",
                worker_available: true
              }
            ]
          }
        })
      )
    )

    renderOnboarding(
      bootstrap({
        setup_status: { ...bootstrap().setup_status!, onboarding_repository_id: 7 }
      })
    )

    const trigger = await screen.findByRole("button", { name: "Ready with warnings" })
    expect(screen.queryByText("$ bundle install")).not.toBeInTheDocument()
    expect(within(trigger.closest("li")!).getByRole("heading", { name: "Repository" })).toBeInTheDocument()
    trigger.focus()
    fireEvent.click(trigger)

    expect(await screen.findByRole("dialog", { name: "Repository readiness" })).toBeInTheDocument()
    expect(screen.getByText("$ bundle install")).toBeInTheDocument()
    expect(screen.getByText("$ bin/rspec")).toBeInTheDocument()
    const scopeDescription = screen.getByText(/Workflow workspace: os=linux · runs/)
    expect(scopeDescription.previousElementSibling).toHaveTextContent("✓")
    expect(scopeDescription.parentElement).toHaveClass("grid-cols-[1.25rem_1fr]")
    expect(window.fetch).toHaveBeenCalledWith("/api/v1/app/repositories/7/readiness", expect.anything())

    fireEvent.keyDown(document, { key: "Escape" })
    expect(screen.queryByRole("dialog", { name: "Repository readiness" })).not.toBeInTheDocument()
    await waitFor(() => expect(trigger).toHaveFocus())
  })

  it("does not show an orphaned worker heading when readiness fails before scopes are computed", async () => {
    vi.mocked(window.fetch).mockImplementation(() =>
      Promise.resolve(
        jsonResponse({
          readiness: {
            status: "needs_configuration",
            summary: "Needs configuration",
            revision: null,
            repository_size_bytes: null,
            file_count: null,
            checks: [{ key: "access", level: "block", message: "Repository content is unavailable." }],
            prepare_commands: [],
            grader_commands: [],
            required_capabilities: { os: ["linux"] },
            execution_scopes: []
          }
        })
      )
    )

    renderOnboarding(
      bootstrap({
        setup_status: { ...bootstrap().setup_status!, onboarding_repository_id: 7 }
      })
    )

    fireEvent.click(await screen.findByRole("button", { name: "Needs configuration" }))
    expect(await screen.findByText(/Repository content is unavailable\./)).toBeInTheDocument()
    expect(screen.queryByText("Execution scopes and workers")).not.toBeInTheDocument()
  })

  it("shows actionable disposable probe failures and cleanup evidence", async () => {
    vi.mocked(window.fetch).mockImplementation(() =>
      Promise.resolve(
        jsonResponse({
          readiness: {
            status: "ready",
            summary: "Ready",
            revision: "abc123",
            repository_size_bytes: 42,
            file_count: 2,
            checks: [],
            prepare_commands: ["missing-setup"],
            grader_commands: ["bin/specs"],
            required_capabilities: { os: ["linux"] },
            execution_scopes: [],
            execution_probe: {
              id: 9,
              status: "blocked",
              revision: "abc123",
              warning_override: false,
              started_at: "2026-10-17T00:00:00Z",
              completed_at: "2026-10-17T00:00:02Z",
              result: {
                summary: "A required command could not start; the first implementation run is blocked.",
                duration_s: 2,
                disk_growth_bytes: 512,
                cleanup: "completed",
                missing_executables: ["missing-setup"],
                commands: [{ kind: "prepare", command: "missing-setup", success: false, required: true, output_tail: "command not found" }]
              }
            }
          }
        })
      )
    )

    renderOnboarding(bootstrap({ setup_status: { ...bootstrap().setup_status!, onboarding_repository_id: 7 } }))

    fireEvent.click(await screen.findByRole("button", { name: "Ready" }))
    expect(await screen.findByText(/first implementation run is blocked/)).toBeInTheDocument()
    expect(screen.getByText("Missing executables: missing-setup")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Retry probe" }))
    await waitFor(() => expect(window.fetch).toHaveBeenCalledWith("/api/v1/app/repositories/7/readiness_probe", expect.objectContaining({ method: "POST" })))

    fireEvent.click(screen.getByRole("button", { name: "Override warning" }))
    await waitFor(() =>
      expect(window.fetch).toHaveBeenCalledWith(
        "/api/v1/app/repositories/7/override_readiness_probe",
        expect.objectContaining({ body: JSON.stringify({ probe_id: 9 }), method: "POST" })
      )
    )
  })

  it("polls an active execution probe until its terminal result arrives", async () => {
    let probeStatus = "running"
    vi.mocked(window.fetch).mockImplementation((input) => {
      const probeRead = String(input).endsWith("/readiness_probe")
      const status = probeRead ? probeStatus : "queued"
      const active = status !== "succeeded"
      const executionProbe = {
        id: 9,
        status,
        revision: active ? null : "abc123",
        warning_override: false,
        started_at: null,
        completed_at: active ? null : "2026-10-17T00:00:02Z",
        result: active ? {} : { summary: "Prepare and bounded grader probe succeeded.", cleanup: "completed" }
      }
      return Promise.resolve(
        jsonResponse(
          probeRead
            ? { execution_probe: executionProbe }
            : {
                readiness: {
                  status: "ready",
                  summary: "Ready",
                  revision: "abc123",
                  repository_size_bytes: 42,
                  file_count: 2,
                  checks: [],
                  prepare_commands: [],
                  grader_commands: [],
                  required_capabilities: { os: ["linux"] },
                  execution_scopes: [],
                  execution_probe: executionProbe
                }
              }
        )
      )
    })

    renderOnboarding(bootstrap({ setup_status: { ...bootstrap().setup_status!, onboarding_repository_id: 7 } }))
    fireEvent.click(await screen.findByRole("button", { name: "Ready" }))
    expect(await screen.findByText("running")).toBeInTheDocument()
    probeStatus = "succeeded"
    expect(await screen.findByText(/Prepare and bounded grader probe succeeded/)).toBeInTheDocument()
    expect(window.fetch).toHaveBeenCalledWith("/api/v1/app/repositories/7/readiness_probe", expect.anything())
  })

  it("keeps every completed step actionable instead of collapsing to a static badge", () => {
    renderOnboarding(bootstrap())

    const steps = screen.getAllByRole("listitem")
    for (const step of steps) expect(within(step).getByText("Complete")).toBeInTheDocument()

    function actionFor(title: string) {
      const step = steps.find((item) => within(item).queryByRole("heading", { name: title }))
      expect(step, title).toBeDefined()
      return within(step!)
    }

    expect(actionFor("Account and admin access").getByRole("link", { name: "Open account settings" })).toHaveAttribute("href", "/profile")
    expect(actionFor("GitHub integration").getByRole("button", { name: "Edit GitHub connection" })).toBeInTheDocument()
    expect(actionFor("Agent credentials and provider").getByRole("button", { name: "Edit agent settings" })).toBeInTheDocument()
    expect(actionFor("Repository").getByRole("link", { name: "Manage repositories" })).toHaveAttribute("href", "/repositories")
    for (const title of ["Meet Syrus", "Land your first Epic"]) {
      expect(actionFor(title).getByRole("button", { name: "Open Syrus chat" })).toBeInTheDocument()
    }
  })

  it("reopens the GitHub connection modal from a completed step", () => {
    renderOnboarding(bootstrap())

    fireEvent.click(screen.getByRole("button", { name: "Edit GitHub connection" }))

    expect(screen.getByRole("dialog")).toBeInTheDocument()
  })

  it("reopens the agent configuration modal from a completed step", () => {
    renderOnboarding(bootstrap())

    fireEvent.click(screen.getByRole("button", { name: "Edit agent settings" }))

    const dialog = screen.getByRole("dialog")
    expect(within(dialog).getByRole("heading", { level: 2 })).toBeInTheDocument()
  })

  it("still shows the primary CTA (not an edit link) for an incomplete step", () => {
    renderOnboarding(
      bootstrap({
        setup_status: {
          ...bootstrap().setup_status!,
          credential_status: {
            github: false,
            github_pat: false,
            github_app: false,
            agent: true,
            active_agent_provider: "claude"
          }
        }
      })
    )

    expect(screen.getByRole("button", { name: "Configure GitHub" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Edit GitHub connection" })).not.toBeInTheDocument()
  })

  it("labels Antigravity readiness with the selected provider instead of Claude", () => {
    renderOnboarding(
      bootstrap({
        setup_status: {
          ...bootstrap().setup_status!,
          credential_status: {
            github: true,
            github_pat: true,
            github_app: true,
            agent: true,
            active_agent_provider: "agy"
          }
        }
      })
    )

    expect(screen.getByText("Antigravity is ready for runs.")).toBeInTheDocument()
    expect(screen.queryByText("Claude is ready for runs.")).not.toBeInTheDocument()
  })

  it("renders checklist copy and count-driven plurals in the selected locale", async () => {
    await i18n.changeLanguage("de")
    try {
      renderOnboarding(bootstrap())

      expect(screen.getByText("Konto- und Admin-Zugriff")).toBeInTheDocument()
      expect(i18n.t("onboarding.repository_configured", { ns: "common", count: 2 })).toBe("2 aktive Repositorys konfiguriert.")
      expect(screen.getByText("Claude ist für Läufe bereit.")).toBeInTheDocument()
    } finally {
      await i18n.changeLanguage("en")
    }
  })

  it("uses semantic brand tokens for the current marker and onboarding actions", () => {
    const { unmount } = renderOnboarding(
      bootstrap({
        setup_status: {
          ...bootstrap().setup_status!,
          credential_status: {
            github: false,
            github_pat: false,
            github_app: false,
            agent: true,
            active_agent_provider: "claude"
          }
        }
      })
    )

    expect(screen.getByText(">")).toHaveClass("bg-brand", "text-on-brand")

    const primary = screen.getByRole("button", { name: "Configure GitHub" })
    expect(primary).toHaveClass("bg-brand", "text-on-brand", "hover:opacity-90", "focus-visible:ring-brand")
    expect(primary.className).not.toMatch(/\b(?:bg|text|hover:bg)-blue-/)

    unmount()
    renderOnboarding(bootstrap())

    const secondary = screen.getByRole("button", { name: "Edit GitHub connection" })
    expect(secondary).toHaveClass("text-brand", "dark:text-brand-emphasis")
    expect(secondary.className).not.toMatch(/\btext-blue-/)
  })
})
