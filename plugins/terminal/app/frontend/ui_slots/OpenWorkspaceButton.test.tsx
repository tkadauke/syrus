import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen } from "@testing-library/react"
import { MemoryRouter, useLocation } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import OpenWorkspaceButton from "./OpenWorkspaceButton"

function LocationProbe() {
  const location = useLocation()
  return (
    <output aria-label="Current URL">
      {location.pathname}
      {location.search}
    </output>
  )
}

describe("OpenWorkspaceButton", () => {
  afterEach(() => {
    vi.restoreAllMocks()
  })

  // This used to be a hardcoded button in core's WorkflowGraph, gated on a
  // feature flag; it reaches the job page through the job.workflow.actions
  // slot now.
  it("opens a terminal session for the workflow and navigates to it", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse({
        session: {
          id: 77,
          name: "WF-4 workspace",
          working_directory: "/tmp/workflows/4",
          started_at: "2026-06-27T10:00:00Z",
          finished_at: null,
          outcome: null,
          workflow_id: 4
        }
      })
    )

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/app-shell/jobs/1"]}>
          <OpenWorkspaceButton prefix="/app-shell" workflow={{ id: 4, slug: "WF-4" }} />
          <LocationProbe />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.click(screen.getByRole("button", { name: "Open terminal in workspace" }))

    expect(await screen.findByText("/app-shell/terminal?session=77")).toBeVisible()
    const request = fetchSpy.mock.calls.find(([url, init]) => String(url) === "/api/v1/app/terminal_sessions" && init?.method === "POST")
    expect(request).toBeDefined()
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({ terminal_session: { workflow_id: 4, name: "WF-4 workspace" } })
  })

  it("hides unavailable workflow actions", () => {
    const { container } = render(
      <MemoryRouter>
        <OpenWorkspaceButton
          availability_by_workflow_id={{ "4": { available: false, reason: "This workflow workspace has been cleaned up." } }}
          workflow={{ id: 4, slug: "WF-4" }}
        />
      </MemoryRouter>
    )

    expect(screen.queryByRole("button", { name: "Open terminal in workspace" })).not.toBeInTheDocument()
    expect(container).toBeEmptyDOMElement()
  })

  it("keeps the operator on the job page and shows an inline error when creation fails", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(
      jsonResponse(
        {
          error: { code: "validation_failed", message: "This workflow workspace is not present on this storage root." }
        },
        422
      )
    )

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter initialEntries={["/app-shell/jobs/1"]}>
          <OpenWorkspaceButton prefix="/app-shell" workflow={{ id: 4, slug: "WF-4" }} />
          <LocationProbe />
        </MemoryRouter>
      </QueryClientProvider>
    )

    fireEvent.click(screen.getByRole("button", { name: "Open terminal in workspace" }))

    expect(await screen.findByText("This workflow workspace is not present on this storage root.")).toBeInTheDocument()
    expect(screen.getByRole("status", { name: "Current URL" })).toHaveTextContent("/app-shell/jobs/1")
  })

  it("renders nothing without a workflow", () => {
    const { container } = render(
      <MemoryRouter>
        <OpenWorkspaceButton />
      </MemoryRouter>
    )

    expect(container).toBeEmptyDOMElement()
  })
})
