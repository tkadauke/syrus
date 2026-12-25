import { jsonResponse } from "@app/testSupport"
import { screen } from "@testing-library/react"
import { Route, Routes } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { fakeConsumer, monitorRow, renderWithProviders, runDetail } from "../components/testHelpers"
import Monitors from "./Monitors"

const cable = vi.hoisted(() => ({ consumer: null as unknown }))
vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => cable.consumer }))

function mockFetch() {
  vi.spyOn(window, "fetch").mockImplementation(((input: RequestInfo | URL) => {
    const url = String(input)
    if (url === "/api/v1/app/monitors/in_flight") return Promise.resolve(jsonResponse({ runs: [], server_time: "2026-01-01T00:00:00Z" }))
    if (url.startsWith("/api/v1/app/monitors/runs/")) return Promise.resolve(jsonResponse({ run: runDetail() }))
    if (url.startsWith("/api/v1/app/monitors")) {
      return Promise.resolve(
        jsonResponse({
          monitors: [monitorRow()],
          filter: { and: [] },
          filter_schema: [],
          states: [],
          pagination: { page: 1, per_page: 25, total: 1, total_pages: 1 }
        })
      )
    }
    return Promise.reject(new Error(`Unexpected fetch: ${url}`))
  }) as typeof window.fetch)
}

describe("Monitors page", () => {
  beforeEach(() => {
    cable.consumer = fakeConsumer().consumer
    mockFetch()
  })
  afterEach(() => vi.restoreAllMocks())

  function renderAt(path: string) {
    return renderWithProviders(
      <Routes>
        <Route element={<Monitors />} path="/monitors" />
        <Route element={<Monitors />} path="/monitors/runs/:id" />
      </Routes>,
      { path }
    )
  }

  it("shows the in-flight runs above the monitors list", async () => {
    renderAt("/monitors")

    expect(await screen.findByRole("heading", { name: "In flight" })).toBeInTheDocument()
    expect(await screen.findByRole("heading", { name: "All monitors" })).toBeInTheDocument()
    expect(await screen.findByTestId("monitor-row-1")).toBeInTheDocument()
  })

  it("opens the run inspector on the run route", async () => {
    renderAt("/monitors/runs/7")

    expect(await screen.findByText("checkout · run 7")).toBeInTheDocument()
    expect(screen.queryByRole("heading", { name: "All monitors" })).not.toBeInTheDocument()
  })
})
