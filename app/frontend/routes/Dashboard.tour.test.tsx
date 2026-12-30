import { render, screen } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { describe, expect, it, vi } from "vitest"
import type { BootstrapPayload } from "../api/bootstrap"
import { DashboardTour } from "./Dashboard"

vi.mock("react-joyride", async (importOriginal) => ({
  ...(await importOriginal<typeof import("react-joyride")>()),
  Joyride: ({ run, steps }: { run: boolean; steps: Array<{ target: string; title: string; content: string }> }) =>
    run ? (
      <ol aria-label="Dashboard tour">
        {steps.map((step) => (
          <li data-target={step.target} key={step.target}>
            <h2>{step.title}</h2>
            {step.content}
          </li>
        ))}
      </ol>
    ) : null
}))

function buildBootstrap(seenTours: string[] = []): BootstrapPayload {
  return {
    v: 1,
    current_user: {
      id: 1,
      email_address: "test@example.com",
      display_name: "Test User",
      admin: false,
      role: "developer",
      agent_provider: "claude",
      chat_provider: null,
      theme: "light",
      locale: "en",
      seen_tours: seenTours
    },
    team_user_count: 1,
    app: {
      revision: "abc123",
      revision_url: null,
      version: null,
      built_at: null,
      bug_report_mode: null,
      report_issue_repo_slug: "owner/repo"
    },
    setup: null,
    public: {
      first_signup: false,
      signups_open: false,
      signup_path: "/session/new",
      sign_in_path: "/session/new",
      docs_url: "https://docs.example.com",
      evaluation_url: "https://example.com"
    },
    unread_notifications_count: 0,
    csrf_token: "test-token",
    feature_flags: {}
  }
}

function renderTour(seenTours: string[] = []) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  queryClient.setQueryData(["bootstrap"], buildBootstrap(seenTours))
  return render(
    <QueryClientProvider client={queryClient}>
      <DashboardTour />
    </QueryClientProvider>
  )
}

describe("DashboardTour", () => {
  it("shows the tour on a first visit", () => {
    renderTour([])
    expect(screen.getByRole("list", { name: "Dashboard tour" })).toBeInTheDocument()
  })

  it("hides the tour after it has been seen", () => {
    renderTour(["dashboard"])
    expect(screen.queryByRole("list", { name: "Dashboard tour" })).not.toBeInTheDocument()
  })

  it("shows the dashboard tour even after other tours were seen", () => {
    renderTour(["job_detail", "chat"])
    expect(screen.getByRole("list", { name: "Dashboard tour" })).toBeInTheDocument()
  })

  it("introduces dashboard controls and job details in order", () => {
    renderTour([])
    const targets = screen.getAllByRole("listitem").map((step) => step.getAttribute("data-target"))
    const required = [
      "[data-tour='dashboard-filter-bar']",
      "[data-tour='dashboard-view-switcher']",
      "[data-tour='dashboard-create-actions']",
      "[data-tour='dashboard-table']"
    ]
    expect(targets.filter((target) => required.includes(target ?? ""))).toEqual(required)
    expect(screen.getByRole("heading", { name: "Start new work" })).toBeInTheDocument()
    expect(
      screen.getByText(
        "'New Job' opens a quick-start form; 'New Epic' groups related jobs together. The recommended way to create jobs and epics is through Chat — describe your task there and Syrus turns it into a pull request."
      )
    ).toBeInTheDocument()
    expect(screen.getByText("Click any job to dive in")).toBeInTheDocument()
    expect(
      screen.getByText("Opening a job shows the full implementation timeline, the pull request diff, and lets you give feedback or approve the work.")
    ).toBeInTheDocument()
  })
})
