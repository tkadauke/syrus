import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { AppErrorBoundary } from "./AppErrorBoundary"

import { jsonResponse } from "../testSupport"

function Bomb({ shouldThrow }: { shouldThrow: boolean }) {
  if (shouldThrow) throw new Error("App tree explosion")
  return <div>Safe content</div>
}

describe("AppErrorBoundary", () => {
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
        return jsonResponse({ id: 456, fingerprint: "fp" })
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
      <AppErrorBoundary>
        <div>Hello world</div>
      </AppErrorBoundary>
    )
    expect(screen.getByText("Hello world")).toBeInTheDocument()
    expect(screen.queryByRole("alert")).not.toBeInTheDocument()
  })

  it("shows full-page fallback with app name, crash heading, error message, and buttons when child throws", () => {
    render(
      <AppErrorBoundary>
        <Bomb shouldThrow={true} />
      </AppErrorBoundary>
    )

    expect(screen.getByRole("alert")).toBeInTheDocument()
    expect(screen.getByRole("heading", { name: "Syrus" })).toBeInTheDocument()
    expect(screen.getByText("An unexpected error has occurred.")).toBeInTheDocument()
    expect(screen.getByText("App tree explosion")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Send error report" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Reload page" })).toBeInTheDocument()
  })

  it("records a browser error event automatically", async () => {
    render(
      <AppErrorBoundary>
        <Bomb shouldThrow={true} />
      </AppErrorBoundary>
    )

    await waitFor(() =>
      expect(browserErrors[0]).toMatchObject({
        message: "App tree explosion",
        metadata: { boundary: "app" }
      })
    )
    expect(await screen.findByRole("link", { name: "Browser error #456 captured" })).toHaveAttribute("href", "/admin/browser_errors?id=456&revision_scope=all")
  })

  it("files a job from the captured browser error event when report button is clicked", async () => {
    render(
      <AppErrorBoundary>
        <Bomb shouldThrow={true} />
      </AppErrorBoundary>
    )

    await screen.findByRole("link", { name: "Browser error #456 captured" })
    fireEvent.click(screen.getByRole("button", { name: "Send error report" }))

    await waitFor(() => expect(filedJobs).toContainEqual({ event_type: "browser_error", event_id: 456 }))
    expect(window.fetch).not.toHaveBeenCalledWith("/api/v1/app/bug_reports", expect.anything())
  })

  it("shows 'Reported as JOB-42' and stores fingerprint in sessionStorage on success", async () => {
    render(
      <AppErrorBoundary>
        <Bomb shouldThrow={true} />
      </AppErrorBoundary>
    )

    await screen.findByRole("link", { name: "Browser error #456 captured" })
    fireEvent.click(screen.getByRole("button", { name: "Send error report" }))

    await waitFor(() => expect(screen.getByText("Reported as JOB-42")).toBeInTheDocument())
    expect(screen.queryByRole("button", { name: "Send error report" })).not.toBeInTheDocument()

    const stored = JSON.parse(sessionStorage.getItem("syrus_reported_errors") ?? "[]") as string[]
    expect(stored).toHaveLength(1)
    expect(browserErrors[0]).toMatchObject({ fingerprint: stored[0] })
    expect(stored[0]).toEqual(expect.any(String))
  })

  it("shows error message and hides report button when fingerprint is already in sessionStorage", async () => {
    jobId = 99

    // First render: report successfully so fingerprint is stored
    const { unmount } = render(
      <AppErrorBoundary>
        <Bomb shouldThrow={true} />
      </AppErrorBoundary>
    )
    await screen.findByRole("link", { name: "Browser error #456 captured" })
    fireEvent.click(screen.getByRole("button", { name: "Send error report" }))
    await waitFor(() => expect(screen.getByText("Reported as JOB-99")).toBeInTheDocument())
    unmount()

    // Second render: same error — fingerprint already stored, button should be gone
    render(
      <AppErrorBoundary>
        <Bomb shouldThrow={true} />
      </AppErrorBoundary>
    )

    expect(screen.queryByRole("button", { name: "Send error report" })).not.toBeInTheDocument()
    expect(screen.getByText("Error already reported")).toBeInTheDocument()
  })
})
