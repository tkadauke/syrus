import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { Link, MemoryRouter, Route, Routes, useParams } from "react-router-dom"
import { LocationKeyedRouteErrorBoundary, RouteErrorBoundary } from "./RouteErrorBoundary"

import { jsonResponse } from "../testSupport"

function Bomb({ shouldThrow }: { shouldThrow: boolean }) {
  if (shouldThrow) throw new Error("Test explosion")
  return <div>Safe content</div>
}

function ParamRoute() {
  const params = useParams()
  if (params.id === "1") throw new Error("Job 1 exploded")
  return <div>Job {params.id} loaded</div>
}

describe("RouteErrorBoundary", () => {
  let browserErrors: unknown[]
  let filedJobs: unknown[]
  let jobId: number | null

  beforeEach(() => {
    vi.clearAllMocks()
    vi.spyOn(console, "error").mockImplementation(() => {})
    sessionStorage.clear()
    jobId = 42
    browserErrors = []
    filedJobs = []
    vi.spyOn(window, "fetch").mockImplementation(async (url, init) => {
      if (url === "/api/v1/app/browser_errors" && init?.method === "POST") {
        browserErrors.push(JSON.parse(String(init.body)).browser_error)
        return jsonResponse({ id: 123, fingerprint: "fp" })
      }
      if (url === "/api/v1/app/event_actions/file_job" && init?.method === "POST") {
        filedJobs.push(JSON.parse(String(init.body)))
        if (!jobId) throw new TypeError("Network error")
        return jsonResponse({ message: "Job filed.", job_id: jobId })
      }
      return jsonResponse({})
    })
  })

  afterEach(() => {
    vi.restoreAllMocks()
  })

  it("renders children normally when no error", () => {
    render(
      <RouteErrorBoundary>
        <div>Hello world</div>
      </RouteErrorBoundary>
    )
    expect(screen.getByText("Hello world")).toBeInTheDocument()
    expect(screen.queryByRole("alert")).not.toBeInTheDocument()
  })

  it("shows fallback UI with error message and buttons when child throws", () => {
    render(
      <RouteErrorBoundary>
        <Bomb shouldThrow={true} />
      </RouteErrorBoundary>
    )

    expect(screen.getByRole("alert")).toBeInTheDocument()
    expect(screen.getByText("Test explosion")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Send error report" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Go back" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Reload page" })).toBeInTheDocument()
  })

  it("records a browser error event automatically", async () => {
    render(
      <RouteErrorBoundary>
        <Bomb shouldThrow={true} />
      </RouteErrorBoundary>
    )

    await waitFor(() => expect(browserErrors[0]).toMatchObject({
      message: "Test explosion",
      metadata: { boundary: "route" }
    }))
    expect(await screen.findByRole("link", { name: "Browser error #123 captured" })).toHaveAttribute("href", "/admin/browser_errors?id=123&revision_scope=all")
  })

  it("resets the route error state when the pathname changes inside the same route pattern", async () => {
    render(
      <MemoryRouter initialEntries={["/jobs/1"]}>
        <Link to="/jobs/2">Open healthy job</Link>
        <Routes>
          <Route
            path="/jobs/:id"
            element={
              <LocationKeyedRouteErrorBoundary>
                <ParamRoute />
              </LocationKeyedRouteErrorBoundary>
            }
          />
        </Routes>
      </MemoryRouter>
    )

    expect(screen.getByRole("alert")).toBeInTheDocument()
    expect(screen.getByText("Job 1 exploded")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("link", { name: "Open healthy job" }))

    await screen.findByText("Job 2 loaded")
    expect(screen.queryByRole("alert")).not.toBeInTheDocument()
  })

  it("files a job from the captured browser error event when report button is clicked", async () => {
    render(
      <RouteErrorBoundary>
        <Bomb shouldThrow={true} />
      </RouteErrorBoundary>
    )

    await screen.findByRole("link", { name: "Browser error #123 captured" })
    fireEvent.click(screen.getByRole("button", { name: "Send error report" }))

    await waitFor(() =>
      expect(filedJobs).toContainEqual({ event_type: "browser_error", event_id: 123 })
    )
    expect(window.fetch).not.toHaveBeenCalledWith("/api/v1/app/bug_reports", expect.anything())
  })

  it("shows 'Reported as JOB-42' and stores fingerprint in sessionStorage on success", async () => {
    render(
      <RouteErrorBoundary>
        <Bomb shouldThrow={true} />
      </RouteErrorBoundary>
    )

    await screen.findByRole("link", { name: "Browser error #123 captured" })
    fireEvent.click(screen.getByRole("button", { name: "Send error report" }))

    await waitFor(() => expect(screen.getByText("Reported as JOB-42")).toBeInTheDocument())
    expect(screen.queryByRole("button", { name: "Send error report" })).not.toBeInTheDocument()

    const stored = JSON.parse(sessionStorage.getItem("syrus_reported_errors") ?? "[]") as string[]
    expect(stored).toHaveLength(1)
    expect(browserErrors[0]).toMatchObject({ fingerprint: stored[0] })
    expect(stored[0]).toEqual(expect.any(String))
  })

  it("shows 'Could not send report' on API error", async () => {
    jobId = null

    render(
      <RouteErrorBoundary>
        <Bomb shouldThrow={true} />
      </RouteErrorBoundary>
    )

    await screen.findByRole("link", { name: "Browser error #123 captured" })
    fireEvent.click(screen.getByRole("button", { name: "Send error report" }))

    await waitFor(() =>
      expect(screen.getByText("Could not send report — try refreshing")).toBeInTheDocument()
    )
    expect(screen.queryByRole("button", { name: "Send error report" })).not.toBeInTheDocument()
  })

  it("does not show the report button when fingerprint is already in sessionStorage", async () => {
    jobId = 99

    // First render: report successfully so fingerprint is stored
    const { unmount } = render(
      <RouteErrorBoundary>
        <Bomb shouldThrow={true} />
      </RouteErrorBoundary>
    )
    await screen.findByRole("link", { name: "Browser error #123 captured" })
    fireEvent.click(screen.getByRole("button", { name: "Send error report" }))
    await waitFor(() => expect(screen.getByText("Reported as JOB-99")).toBeInTheDocument())
    unmount()

    // Second render: same error — fingerprint already stored, button should be gone
    render(
      <RouteErrorBoundary>
        <Bomb shouldThrow={true} />
      </RouteErrorBoundary>
    )

    expect(screen.queryByRole("button", { name: "Send error report" })).not.toBeInTheDocument()
    expect(screen.getByText("Error already reported")).toBeInTheDocument()
  })
})
