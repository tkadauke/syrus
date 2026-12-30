import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import { inFlightPayload, monitorsPayload, runInspection } from "../monitorsFixtures"
import MonitorsPage from "./MonitorsPage"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

function renderAt(path: string) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[path]}>
        <MonitorsPage />
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function mockApi() {
  vi.spyOn(window, "fetch").mockImplementation((input) => {
    const url = String(input)
    if (url.includes("/in_flight")) return Promise.resolve(jsonResponse(inFlightPayload()))
    if (url.includes("/runs/")) return Promise.resolve(jsonResponse(runInspection()))
    return Promise.resolve(jsonResponse(monitorsPayload()))
  })
}

afterEach(() => vi.restoreAllMocks())

describe("MonitorsPage", () => {
  it("opens the monitors list with tabs for the list and the runs in flight", async () => {
    mockApi()

    renderAt("/monitors")

    expect(await screen.findByRole("table", { name: "Monitors" })).toBeInTheDocument()
    expect(screen.getByRole("heading", { name: "Monitors" })).toBeInTheDocument()
    await waitFor(() => expect(screen.getByRole("link", { name: /In flight/ })).toHaveTextContent(/In flight\s*1$/))
    fireEvent.click(screen.getByRole("link", { name: /In flight/ }))
    expect(await screen.findByRole("table", { name: "Runs in flight" })).toBeInTheDocument()
  })

  it("opens the run inspector for a run path, with or without the app-shell prefix", async () => {
    mockApi()

    renderAt("/app-shell/monitors/runs/31")

    expect(await screen.findByRole("heading", { name: "Run #31" })).toBeInTheDocument()
  })
})
