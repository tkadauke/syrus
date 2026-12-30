import { act, render, screen, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { describe, expect, it, vi } from "vitest"
import { STATUS } from "react-joyride"
import { useTour } from "./useTour"
import type { BootstrapPayload } from "../api/bootstrap"
import { jsonResponse } from "../testSupport"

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

function Probe({ tourId }: { tourId: string }) {
  const { run, handleJoyrideCallback } = useTour(tourId)
  return (
    <div>
      <output aria-label="Tour running">{String(run)}</output>
      <button onClick={() => handleJoyrideCallback({ status: STATUS.FINISHED })} type="button">
        finish
      </button>
      <button onClick={() => handleJoyrideCallback({ status: STATUS.SKIPPED })} type="button">
        skip
      </button>
      <button onClick={() => handleJoyrideCallback({ status: STATUS.RUNNING })} type="button">
        running
      </button>
    </div>
  )
}

function renderProbe(tourId: string, seenTours: string[] = []) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  queryClient.setQueryData(["bootstrap"], buildBootstrap(seenTours))
  return {
    queryClient,
    ...render(
      <QueryClientProvider client={queryClient}>
        <Probe tourId={tourId} />
      </QueryClientProvider>
    )
  }
}

describe("useTour", () => {
  it("run is true when tourId is not in seen_tours", () => {
    renderProbe("dashboard", [])

    expect(screen.getByRole("status", { name: "Tour running" })).toHaveTextContent("true")
  })

  it("run is false when tourId is already in seen_tours", () => {
    renderProbe("dashboard", ["dashboard", "job_detail"])

    expect(screen.getByRole("status", { name: "Tour running" })).toHaveTextContent("false")
  })

  it("run is true when a different tourId is seen but not this one", () => {
    renderProbe("dashboard", ["job_detail"])

    expect(screen.getByRole("status", { name: "Tour running" })).toHaveTextContent("true")
  })

  it("run is false when seen_tours is absent from bootstrap (field not returned by API)", () => {
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const bootstrapWithoutSeenTours = buildBootstrap([])
    // Simulate a bootstrap response that omits the seen_tours field entirely

    const { seen_tours: _omit, ...currentUserWithoutSeenTours } = bootstrapWithoutSeenTours.current_user as NonNullable<
      typeof bootstrapWithoutSeenTours.current_user
    > & { seen_tours: string[] }
    queryClient.setQueryData(["bootstrap"], {
      ...bootstrapWithoutSeenTours,
      current_user: currentUserWithoutSeenTours
    })
    render(
      <QueryClientProvider client={queryClient}>
        <Probe tourId="dashboard" />
      </QueryClientProvider>
    )

    expect(screen.getByRole("status", { name: "Tour running" })).toHaveTextContent("false")
  })

  it("calls the dismiss API on FINISHED", async () => {
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValue(jsonResponse({}))

    renderProbe("dashboard", [])

    act(() => screen.getByRole("button", { name: "finish" }).click())

    await waitFor(() => {
      const request = fetchSpy.mock.calls.find(([url]) => String(url).endsWith("/api/v1/app/tours/dismiss"))
      expect(request, "Expected a tour dismissal after finish").toBeDefined()
      expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ tour_id: "dashboard" })
    })
  })

  it("calls the dismiss API on SKIPPED", async () => {
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValue(jsonResponse({}))

    renderProbe("dashboard", [])

    act(() => screen.getByRole("button", { name: "skip" }).click())

    await waitFor(() => {
      const request = fetchSpy.mock.calls.find(([url]) => String(url).endsWith("/api/v1/app/tours/dismiss"))
      expect(request, "Expected a tour dismissal after skip").toBeDefined()
      expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ tour_id: "dashboard" })
    })
  })

  it("does not call the dismiss API for other statuses", async () => {
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockResolvedValue(jsonResponse({}))

    renderProbe("dashboard", [])

    await act(async () => screen.getByRole("button", { name: "running" }).click())
    expect(screen.getByRole("status", { name: "Tour running" })).toHaveTextContent("true")

    const dismissCall = fetchSpy.mock.calls.find(([url]) => String(url).includes("/api/v1/app/tours/dismiss"))
    expect(dismissCall).toBeUndefined()
  })

  it("patches seen_tours after dismissing without refetching bootstrap", async () => {
    let bootstrapCallCount = 0
    vi.spyOn(globalThis, "fetch").mockImplementation((url) => {
      if (String(url).includes("/api/v1/app/bootstrap")) {
        bootstrapCallCount++
        return Promise.resolve(jsonResponse(buildBootstrap(["dashboard"])))
      }
      return Promise.resolve(jsonResponse({ seen_tours: ["dashboard"] }))
    })

    renderProbe("dashboard", [])

    act(() => screen.getByRole("button", { name: "finish" }).click())

    await waitFor(() => {
      expect(screen.getByRole("status", { name: "Tour running" })).toHaveTextContent("false")
    })
    expect(bootstrapCallCount).toBe(0)
  })
})
