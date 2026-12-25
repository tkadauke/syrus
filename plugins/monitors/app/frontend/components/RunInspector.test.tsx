import { jsonResponse } from "@app/testSupport"
import { act, fireEvent, screen, waitFor, within } from "@testing-library/react"
import { Route, Routes, useParams } from "react-router-dom"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import type { RunDetail } from "../api/monitors"
import { applyStepEvent, RunInspector } from "./RunInspector"
import { fakeConsumer, inFlightRun, renderWithProviders, runDetail, step } from "./testHelpers"

const cable = vi.hoisted(() => ({ consumer: null as unknown }))
vi.mock("@app/lib/actionCable", () => ({ getAppConsumer: () => cable.consumer }))

const failedStep = step({
  step_id: "health",
  outcome: "assertion_failed",
  failing: true,
  fields: { assertion: "status_ok", expected: 200, actual: 500, observed_at: "response" },
  duration_ms: 1500,
  artifacts: [
    { id: 1, kind: "request_body", content_type: "text/plain", byte_size: 9, content: "GET /ping", truncated: false, content_path: null },
    { id: 2, kind: "response_body", content_type: "text/plain", byte_size: 4, content: "boom", truncated: false, content_path: null },
    { id: 3, kind: "script_log", content_type: null, byte_size: 8, content: "log line", truncated: false, content_path: null },
    {
      id: 4,
      kind: "screenshot",
      content_type: "image/png",
      byte_size: 3,
      content: null,
      truncated: false,
      content_path: "/api/v1/app/monitors/artifacts/4/content"
    }
  ]
})

function mockFetch(run: RunDetail, onRunAgain?: () => Response) {
  const calls: Array<{ url: string; method: string }> = []
  vi.spyOn(window, "fetch").mockImplementation(((input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input)
    calls.push({ url, method: init?.method ?? "GET" })
    if (url === "/api/v1/app/monitors/runs/7/run_again" && init?.method === "POST")
      return Promise.resolve(onRunAgain?.() ?? jsonResponse({ run: inFlightRun({ id: 30, state: "queued" }) }, 201))
    if (url === `/api/v1/app/monitors/runs/${run.id}`) return Promise.resolve(jsonResponse({ run }))
    if (url === "/api/v1/app/monitors/runs/30") return Promise.resolve(jsonResponse({ run: runDetail({ id: 30, state: "queued" }) }))
    return Promise.reject(new Error(`Unexpected fetch: ${url}`))
  }) as typeof window.fetch)
  return calls
}

// Mirrors the page component, which reads the run id from the route.
function RoutedInspector() {
  const { id } = useParams()
  return <RunInspector runId={Number(id)} />
}

function renderInspector(runId = 7) {
  return renderWithProviders(
    <Routes>
      <Route element={<RoutedInspector />} path="/monitors/runs/:id" />
    </Routes>,
    { path: `/monitors/runs/${runId}` }
  )
}

describe("RunInspector", () => {
  let subscriptions: ReturnType<typeof fakeConsumer>["subscriptions"]

  beforeEach(() => {
    const fake = fakeConsumer()
    cable.consumer = fake.consumer
    subscriptions = fake.subscriptions
  })
  afterEach(() => vi.restoreAllMocks())

  it("shows each step's outcome, expected and actual values, timing and evidence", async () => {
    mockFetch(runDetail({ steps: [failedStep] }))
    renderInspector()

    const card = await screen.findByTestId("step-steps-health")
    expect(within(card).getByText("Assertion failed")).toBeInTheDocument()
    expect(within(card).getByText("1.5 s")).toBeInTheDocument()
    expect(within(card).getByText("Expected").nextElementSibling).toHaveTextContent("200")
    expect(within(card).getByText("Actual").nextElementSibling).toHaveTextContent("500")
    expect(within(card).getByText("Assertion").nextElementSibling).toHaveTextContent("status_ok")
    expect(within(card).getByText("Assertions: status_ok")).toBeInTheDocument()
    expect(within(card).getByText("Request")).toBeInTheDocument()
    expect(within(card).getByText("GET /ping")).toBeInTheDocument()
    expect(within(card).getByText("Response")).toBeInTheDocument()
    expect(within(card).getByText("boom")).toBeInTheDocument()
    expect(within(card).getByText("Script log")).toBeInTheDocument()
    expect(within(card).getByText("log line")).toBeInTheDocument()
    expect(within(card).getByRole("img", { name: "Screenshot" })).toHaveAttribute("src", "/api/v1/app/monitors/artifacts/4/content")
    expect(within(card).queryByText("Browser console")).not.toBeInTheDocument()
  })

  it("shows browser console and network sections once a step has them", async () => {
    const withBrowser = step({
      artifacts: [
        { id: 5, kind: "console_log", content_type: null, byte_size: 5, content: "warn!", truncated: false, content_path: null },
        { id: 6, kind: "network_log", content_type: null, byte_size: 5, content: "GET /a", truncated: true, content_path: null }
      ]
    })
    mockFetch(runDetail({ steps: [withBrowser] }))
    renderInspector()

    expect(await screen.findByText("Browser console")).toBeInTheDocument()
    expect(screen.getByText("Network log")).toBeInTheDocument()
    expect(screen.getByText("Shortened: the stored artifact is 5 bytes.")).toBeInTheDocument()
  })

  it("renders skipped, pending and teardown results", async () => {
    mockFetch(
      runDetail({
        steps: [
          step({ step_id: "one", outcome: "skipped", fields: { reason: "earlier_step_failed" } }),
          step({ step_id: "two", outcome: null, duration_ms: null, fields: {}, assertions: [] })
        ],
        teardown: [step({ step_id: "cleanup", phase: "teardown", outcome: "script_error", failing: true, fields: { error_class: "TypeError", stack: "at x" } })]
      })
    )
    renderInspector()

    const skipped = await screen.findByTestId("step-steps-one")
    expect(within(skipped).getByText("Skipped")).toBeInTheDocument()
    expect(within(skipped).getByText("An earlier step failed")).toBeInTheDocument()
    expect(within(screen.getByTestId("step-steps-two")).getByText("Not run yet")).toBeInTheDocument()
    const teardown = screen.getByTestId("step-teardown-cleanup")
    expect(within(teardown).getByText("Script error")).toBeInTheDocument()
    expect(within(teardown).getByText("TypeError")).toBeInTheDocument()
    expect(screen.getByText("Teardown")).toBeInTheDocument()
  })

  it("omits the teardown section when the monitor has none, and the button for a dry run", async () => {
    mockFetch(runDetail({ can_run_again: false, monitor: null, trigger: "dry_run", dry_run: true }))
    renderInspector()

    expect(await screen.findByText("Dry run against staging · run 7")).toBeInTheDocument()
    expect(screen.queryByText("Teardown")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Run again" })).not.toBeInTheDocument()
  })

  it("starts another run with the run-again button and opens it", async () => {
    const calls = mockFetch(runDetail())
    renderInspector()

    fireEvent.click(await screen.findByRole("button", { name: "Run again" }))

    await waitFor(() => expect(calls).toContainEqual({ url: "/api/v1/app/monitors/runs/7/run_again", method: "POST" }))
    await waitFor(() => expect(calls.some((call) => call.url === "/api/v1/app/monitors/runs/30")).toBe(true))
  })

  it("shows the typed refusal when another run is in the way", async () => {
    mockFetch(runDetail(), () =>
      jsonResponse({ error: { code: "run_in_flight", message: "Another run of this monitor is already in flight (run 9).", fields: { run_id: 9 } } }, 422)
    )
    renderInspector()

    fireEvent.click(await screen.findByRole("button", { name: "Run again" }))

    expect(await screen.findByText(/Another run of this monitor is already in flight \(run 9\)/)).toBeInTheDocument()
  })

  it("subscribes to this run and fills in a step as the channel reports it", async () => {
    mockFetch(runDetail({ state: "running", steps: [step({ step_id: "health", outcome: null, duration_ms: null, fields: {} })] }))
    renderInspector()
    const card = await screen.findByTestId("step-steps-health")
    expect(within(card).getByText("Not run yet")).toBeInTheDocument()
    expect(subscriptions[0].params).toEqual({ channel: "MonitorsChannel", run_id: 7 })

    act(() => {
      subscriptions[0].received({ type: "step", run_id: 7, step: step({ step_id: "health", outcome: "passed", duration_ms: 42 }) })
    })

    await waitFor(() => expect(within(screen.getByTestId("step-steps-health")).getByText("Passed")).toBeInTheDocument())
    expect(within(screen.getByTestId("step-steps-health")).getByText("42 ms")).toBeInTheDocument()
    expect(within(screen.getByTestId("step-steps-health")).queryByText("Not run yet")).not.toBeInTheDocument()
  })

  it("updates the run state from a run event", async () => {
    mockFetch(runDetail({ state: "running", finished_at: null, duration_seconds: null }))
    renderInspector()
    await screen.findByTestId("step-steps-health")
    expect(screen.getAllByText("Running").length).toBeGreaterThan(0)

    act(() => {
      subscriptions[0].received({ type: "run", run: inFlightRun({ id: 7, state: "passed" }) })
    })

    await waitFor(() => expect(screen.getAllByText("Passed").length).toBeGreaterThan(0))
  })

  it("reports a run that cannot be loaded", async () => {
    vi.spyOn(window, "fetch").mockImplementation((() =>
      Promise.resolve(jsonResponse({ error: { code: "not_found", message: "That run or artifact does not exist." } }, 404))) as typeof window.fetch)
    renderInspector()

    expect(await screen.findByText(/Unable to load this run/)).toBeInTheDocument()
  })
})

describe("applyStepEvent", () => {
  it("replaces a known step and appends an unknown one in its own phase", () => {
    const run = runDetail({ steps: [step({ step_id: "a", outcome: null })], teardown: [] })

    const updated = applyStepEvent(run, step({ step_id: "a", outcome: "passed" }))
    const withTeardown = applyStepEvent(updated, step({ step_id: "z", phase: "teardown", outcome: "passed" }))

    expect(updated.steps.map((candidate) => candidate.outcome)).toEqual(["passed"])
    expect(withTeardown.teardown.map((candidate) => candidate.step_id)).toEqual(["z"])
    expect(withTeardown.steps).toHaveLength(1)
  })
})
