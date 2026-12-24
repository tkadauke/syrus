import { jsonResponse } from "@app/testSupport"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter, Route, Routes, useLocation } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { RunInspection } from "../api/monitors"
import { runInspection, stepEntry } from "../monitorsFixtures"
import { MonitorRunInspector } from "./MonitorRunInspector"

vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => ({ subscriptions: { create: () => ({ unsubscribe: () => undefined }) } }) }))

function Where() {
  return <div data-testid="where">{useLocation().pathname}</div>
}

function renderInspector(runId = 31) {
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[`/admin/monitors/runs/${runId}`]}>
        <Routes>
          <Route
            element={
              <>
                <MonitorRunInspector runId={runId} />
                <Where />
              </>
            }
            path="/admin/monitors/runs/:id"
          />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>
  )
}

function mockInspection(inspection: RunInspection = runInspection(), extra: (url: string, init?: RequestInit) => Response | undefined = () => undefined) {
  return vi.spyOn(window, "fetch").mockImplementation((input, init) => {
    const url = String(input)
    return Promise.resolve(extra(url, init) ?? jsonResponse(inspection))
  })
}

afterEach(() => vi.restoreAllMocks())

describe("MonitorRunInspector", () => {
  it("shows every step's outcome with expected and actual values, timings and teardown results", async () => {
    mockInspection()

    renderInspector()

    expect(screen.getByRole("heading", { name: "Run #31" })).toBeInTheDocument()
    const summary = await screen.findByRole("region", { name: "Run summary" })
    expect(within(summary).getByText("Failed")).toBeInTheDocument()
    expect(within(summary).getByText("checkout")).toBeInTheDocument()
    expect(within(summary).getByText("4.0 s")).toBeInTheDocument()
    expect(within(summary).getByText("abc1234")).toBeInTheDocument()

    const steps = screen.getByRole("region", { name: "Steps" })
    const [health, create] = within(steps)
      .getAllByRole("listitem")
      .filter((item) => item.hasAttribute("data-step-id"))
    expect(health).toHaveAttribute("data-outcome", "passed")
    expect(within(health).getByText("42 ms")).toBeInTheDocument()

    expect(create).toHaveAttribute("data-outcome", "assertion_failed")
    expect(within(create).getByText("Assertion failed")).toBeInTheDocument()
    expect(within(create).getByText("310 ms")).toBeInTheDocument()
    const result = within(create).getByRole("region", { name: "Result" })
    expect(within(result).getByText("Expected")).toBeInTheDocument()
    expect(result.querySelector('[data-field="expected"]')).toHaveTextContent("201")
    expect(result.querySelector('[data-field="actual"]')).toHaveTextContent("500")
    expect(result.querySelector('[data-field="assertion"]')).toHaveTextContent("status_ok")

    const teardown = screen.getByRole("region", { name: "Teardown" })
    expect(within(teardown).getByText("cleanup")).toBeInTheDocument()
    expect(within(teardown).getByText("Passed")).toBeInTheDocument()
  })

  it("shows the request, response, numbered script log lines and screenshots", async () => {
    mockInspection()

    renderInspector()

    const create = (await screen.findAllByRole("listitem")).find((item) => item.getAttribute("data-step-id") === "create_order")!
    expect(within(create).getByRole("region", { name: "Request" })).toHaveTextContent('"path": "/health"')
    expect(within(create).getByRole("region", { name: "Response" })).toHaveTextContent('{"error":"boom"}')

    const log = within(within(create).getByRole("region", { name: "Script log" })).getByTestId("log-lines")
    const lines = within(log).getAllByRole("listitem")
    expect(lines.map((line) => line.textContent)).toEqual(["1creating order", "2retrying"])

    const image = within(within(create).getByRole("region", { name: "Screenshots" })).getByRole("img", { name: "Screenshot from step create_order" })
    expect(image).toHaveAttribute("src", "/api/v1/app/admin/monitors/runs/31/artifacts/3")
  })

  it("offers the full content when stored text was cut short", async () => {
    const entry = stepEntry({
      id: "big",
      outcome: "passed",
      artifacts: [
        { id: 9, kind: "response_body", content: "abc", content_type: "text/plain", byte_size: 90_000, created_at: null, binary: false, truncated: true }
      ]
    })
    mockInspection(runInspection({ steps: [entry], teardown: [] }))

    renderInspector()

    expect(await screen.findByText("Showing the first part only.")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Download the full content" })).toHaveAttribute("href", "/api/v1/app/admin/monitors/runs/31/artifacts/9")
  })

  it("renders typed fields of other outcomes, a pending step and a disabled step", async () => {
    mockInspection(
      runInspection({
        steps: [
          stepEntry({ id: "ping", outcome: "unreachable", fields: { host: "api.example.com", error_class: "Timeout" } }),
          stepEntry({ id: "later", outcome: null, fields: null, duration_ms: null, started_at: null }),
          stepEntry({ id: "off", outcome: "skipped", fields: { reason: "step_disabled" }, enabled: false })
        ],
        teardown: []
      })
    )

    renderInspector()

    const ping = (await screen.findAllByRole("listitem")).find((item) => item.getAttribute("data-step-id") === "ping")!
    expect(within(ping).getByText("Unreachable")).toBeInTheDocument()
    expect(within(ping).getByText("Error class")).toBeInTheDocument()
    expect(ping.querySelector('[data-field="host"]')).toHaveTextContent("api.example.com")
    expect(screen.getByText("Pending")).toBeInTheDocument()
    expect(screen.getByText("Skipped")).toBeInTheDocument()
    expect(screen.getByText("disabled")).toBeInTheDocument()
  })

  it("flags a failed teardown and explains it does not change the outcome", async () => {
    const inspection = runInspection()
    inspection.run.teardown_failed = true
    inspection.teardown = [stepEntry({ id: "cleanup", phase: "teardown", outcome: "unreachable", fields: { host: "x", error_class: "Timeout" } })]
    mockInspection(inspection)

    renderInspector()

    expect(await screen.findByText(/A teardown step failed/)).toBeInTheDocument()
  })

  it("explains an interrupted run is not a failure of the monitor", async () => {
    const inspection = runInspection()
    inspection.run.state = "interrupted"
    inspection.run.interruption_reason = "worker_lost"
    mockInspection(inspection)

    renderInspector()

    expect(await screen.findByText(/its worker went away. This is not a failure of the monitor/)).toBeInTheDocument()
  })

  it("shows live progress for a run in flight", async () => {
    const inspection = runInspection()
    inspection.run.state = "running"
    inspection.run.finished_at = null
    inspection.run.duration_ms = null
    inspection.progress = {
      elapsed_ms: 12_000,
      deadline_ms: 20_000,
      completed_steps: 1,
      total_steps: 3,
      current_step: { step_id: "create_order", type: "http", phase: "steps", position: 1, elapsed_ms: 2000, deadline_ms: 5000 }
    }
    inspection.run_again = { available: false, reason: "run_in_flight", blocked_by_run_id: 31 }
    mockInspection(inspection)

    renderInspector()

    expect(await screen.findByText("Step 2 of 3 · create_order")).toBeInTheDocument()
    expect(screen.getByRole("progressbar", { name: /run of checkout/ })).toHaveAttribute("aria-valuenow", "12000")
    expect(screen.getByRole("button", { name: "Run again" })).toBeDisabled()
  })

  describe("run again", () => {
    it("queues another run and opens it", async () => {
      const fetchMock = mockInspection(runInspection(), (url, init) =>
        url.endsWith("/runs/31/run_again") && init?.method === "POST" ? jsonResponse({ run: { id: 77 } }, 201) : undefined
      )

      renderInspector()
      fireEvent.click(await screen.findByRole("button", { name: "Run again" }))

      await waitFor(() => expect(screen.getByTestId("where")).toHaveTextContent("/admin/monitors/runs/77"))
      expect(fetchMock).toHaveBeenCalledWith("/api/v1/app/admin/monitors/runs/31/run_again", expect.objectContaining({ method: "POST" }))
    })

    it("is unavailable while another run of the monitor is in flight, linking to it", async () => {
      const inspection = runInspection({ run_again: { available: false, reason: "run_in_flight", blocked_by_run_id: 90 } })
      mockInspection(inspection)

      renderInspector()

      expect(await screen.findByRole("button", { name: "Run again" })).toBeDisabled()
      expect(screen.getByRole("link", { name: "Run #90 of this monitor is still in flight" })).toHaveAttribute("href", "/admin/monitors/runs/90")
    })

    it("is unavailable for a dry run", async () => {
      const inspection = runInspection({ run_again: { available: false, reason: "no_monitor", blocked_by_run_id: null } })
      inspection.run.monitor = null
      inspection.run.dry_run = true
      mockInspection(inspection)

      renderInspector()

      expect(await screen.findByRole("button", { name: "Run again" })).toBeDisabled()
      expect(screen.getByText("A dry run belongs to no monitor, so it cannot be run again.")).toBeInTheDocument()
    })

    it("shows the server's refusal", async () => {
      mockInspection(runInspection(), (url, init) =>
        url.endsWith("/run_again") && init?.method === "POST"
          ? jsonResponse({ error: { code: "run_in_flight", message: "Another run of this monitor is already in flight (run 90)." } }, 409)
          : undefined
      )

      renderInspector()
      fireEvent.click(await screen.findByRole("button", { name: "Run again" }))

      expect(await screen.findByText(/already in flight \(run 90\)/)).toBeInTheDocument()
    })
  })

  it("reports a run that cannot be loaded", async () => {
    vi.spyOn(window, "fetch").mockImplementation(() => Promise.resolve(jsonResponse({ error: { code: "not_found", message: "The run does not exist." } }, 404)))

    renderInspector(5)

    expect(await screen.findByText("Unable to load this run.")).toBeInTheDocument()
  })
})
