import { render, screen } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { describe, expect, it, vi } from "vitest"
import type { Step } from "react-joyride"
import { ChatTour } from "./Chat"
import type { BootstrapPayload } from "../api/bootstrap"

vi.mock("react-joyride", () => ({
  Joyride: ({ run, steps }: { run: boolean; steps: Step[] }) =>
    run ? (
      <section aria-label="Chat tour">
        {steps.map((step, index) => (
          <h2 key={index}>{step.title}</h2>
        ))}
      </section>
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

function renderChatTour(seenTours: string[] = []) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  queryClient.setQueryData(["bootstrap"], buildBootstrap(seenTours))
  return render(
    <QueryClientProvider client={queryClient}>
      <ChatTour />
    </QueryClientProvider>
  )
}

describe("ChatTour", () => {
  it("run is true when 'chat' is not in seen_tours", () => {
    renderChatTour([])
    expect(screen.getByRole("region", { name: "Chat tour" })).toBeInTheDocument()
  })

  it("run is false when 'chat' is already in seen_tours", () => {
    renderChatTour(["chat"])
    expect(screen.queryByRole("region", { name: "Chat tour" })).not.toBeInTheDocument()
  })

  it("run is true when other tours are seen but not 'chat'", () => {
    renderChatTour(["dashboard", "job_detail"])
    expect(screen.getByRole("region", { name: "Chat tour" })).toBeInTheDocument()
  })

  it("covers composing, confirmation and slash commands", () => {
    renderChatTour([])
    for (const name of ["Describe a task", "Confirm before anything runs", "Slash commands"]) {
      expect(screen.getByRole("heading", { name })).toBeVisible()
    }
  })
})
