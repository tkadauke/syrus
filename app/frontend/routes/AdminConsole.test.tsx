import { jsonResponse } from "../testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import type { ReactNode } from "react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"

import { AdminConsole } from "./AdminConsole"

function consolePayload(overrides: Record<string, unknown> = {}) {
  return {
    settings: {
      polling_paused: false,
      runs_paused: false,
      permissions_enforced: true,
      signups_open: true,
      max_job_failures: 5,
      grade_max_iterations: 3
    },
    users: [],
    recent_admin_actions: [],
    active_runs: 0,
    ...overrides
  }
}
describe("AdminConsole maintenance section", () => {
  afterEach(() => vi.restoreAllMocks())

  it("restarts web without warning when there are no active runs", async () => {
    let restartBody: unknown
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/api/v1/app/admin/restart") && init?.method === "POST") {
        restartBody = JSON.parse(String(init.body))
        return Promise.resolve(jsonResponse({ initiated: true, component: "web", active_runs: 0 }, 202))
      }
      return Promise.resolve(jsonResponse(consolePayload()))
    })

    renderRoute(<AdminConsole />)

    fireEvent.click(await screen.findByRole("button", { name: "Restart web" }))
    fireEvent.click(await screen.findByRole("button", { name: "Restart" }))

    await waitFor(() => expect(restartBody).toMatchObject({ component: "web", force: false }))
    expect(await screen.findByText(/Restart initiated/)).toBeInTheDocument()
  })

  it("warns about active runs and forces the worker restart on confirm", async () => {
    let restartBody: unknown
    vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      if (String(input).endsWith("/api/v1/app/admin/restart") && init?.method === "POST") {
        restartBody = JSON.parse(String(init.body))
        return Promise.resolve(jsonResponse({ initiated: true, component: "worker", active_runs: 3 }, 202))
      }
      return Promise.resolve(jsonResponse(consolePayload({ active_runs: 3 })))
    })

    renderRoute(<AdminConsole />)

    fireEvent.click(await screen.findByRole("button", { name: "Restart worker" }))
    expect(await screen.findByText(/3 active run/)).toBeInTheDocument()
    fireEvent.click(await screen.findByRole("button", { name: "Force restart" }))

    await waitFor(() => expect(restartBody).toMatchObject({ component: "worker", force: true }))
  })

  it("shows toggle failures and refreshes console state", async () => {
    let rejected = false
    vi.spyOn(window, "fetch").mockImplementation(async (_input, init) => {
      if (init?.method === "POST") {
        rejected = true
        return jsonResponse({ error: { message: "Polling setting could not be saved" } }, 422)
      }
      const state = consolePayload()
      return jsonResponse({ ...state, settings: { ...state.settings, runs_paused: rejected } })
    })

    renderRoute(<AdminConsole />)
    fireEvent.click(await screen.findByRole("button", { name: "Pause polling" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("Polling setting could not be saved")
    expect(await screen.findByRole("button", { name: "Resume runs" })).toBeInTheDocument()
  })

  it("keeps polling and Run kill switches without an Epic merge-train toggle", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(jsonResponse(consolePayload()))

    renderRoute(<AdminConsole />)

    expect(await screen.findByRole("button", { name: "Pause polling" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Pause runs" })).toBeInTheDocument()
    expect(screen.queryByText("Epic merge-train")).not.toBeInTheDocument()
  })
})

function renderRoute(children: ReactNode) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={["/app-shell/admin/console"]}>{children}</MemoryRouter>
    </QueryClientProvider>
  )
}
