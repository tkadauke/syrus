import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { render } from "@testing-library/react"
import type { ReactNode } from "react"
import { I18nextProvider } from "react-i18next"
import { MemoryRouter } from "react-router-dom"
import { vi } from "vitest"
import i18n from "@app/i18n"
import type { InFlightRun, MonitorRow, RunDetail, RunSummary, StepResult } from "../api/monitors"

export type CableHandle = { params: Record<string, unknown>; received: (data: unknown) => void; unsubscribed: boolean }

// A stand-in for the shared Action Cable consumer that records each
// subscription so a test can push events through it.
export function fakeConsumer() {
  const subscriptions: CableHandle[] = []
  const consumer = {
    subscriptions: {
      create(params: Record<string, unknown>, callbacks: { received: (data: unknown) => void }) {
        const handle: CableHandle = { params, received: callbacks.received, unsubscribed: false }
        subscriptions.push(handle)
        return { unsubscribe: vi.fn(() => (handle.unsubscribed = true)) }
      }
    }
  }
  return { consumer, subscriptions }
}

export function renderWithProviders(ui: ReactNode, { path = "/monitors" }: { path?: string } = {}) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const view = render(
    <I18nextProvider i18n={i18n}>
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={[path]}>{ui}</MemoryRouter>
      </QueryClientProvider>
    </I18nextProvider>
  )
  return { ...view, client }
}

export function runSummary(overrides: Partial<RunSummary> = {}): RunSummary {
  return {
    id: 7,
    state: "passed",
    trigger: "schedule",
    queued_at: "2026-01-01T00:00:00Z",
    started_at: "2026-01-01T00:00:01Z",
    finished_at: "2026-01-01T00:00:03Z",
    duration_seconds: 2,
    interruption_reason: null,
    cancellation_reason: null,
    ...overrides
  }
}

export function monitorRow(overrides: Partial<MonitorRow> = {}): MonitorRow {
  return {
    id: 1,
    name: "checkout",
    target: { id: 1, name: "staging" },
    state: "passing",
    enabled: true,
    disabled_reason: null,
    disabled_until: null,
    interval_minutes: 5,
    alert_policy: "investigate",
    version_number: 1,
    last_run: runSummary(),
    pass_rate_30d: 0.975,
    runs_30d: 40,
    durations_ms: [900, 1200, 1000],
    in_flight_run_id: null,
    ...overrides
  }
}

export function inFlightRun(overrides: Partial<InFlightRun> = {}): InFlightRun {
  return {
    ...runSummary({ id: 21, state: "running", finished_at: null, duration_seconds: null }),
    monitor: { id: 1, name: "checkout" },
    target: { id: 1, name: "staging" },
    dry_run: false,
    version_number: 1,
    current_step: { id: "pay", type: "http", number: 2 },
    steps_total: 3,
    steps_done: 1,
    deadline_seconds: 60,
    server_time: "2026-01-01T00:00:21Z",
    ...overrides
  }
}

export function step(overrides: Partial<StepResult> = {}): StepResult {
  return {
    step_id: "health",
    phase: "steps",
    position: 0,
    type: "http",
    outcome: "passed",
    failing: false,
    fields: {},
    duration_ms: 120,
    started_at: "2026-01-01T00:00:01Z",
    assertions: [{ id: "status_ok", type: "status" }],
    artifacts: [],
    ...overrides
  }
}

export function runDetail(overrides: Partial<RunDetail> = {}): RunDetail {
  return {
    ...inFlightRun({ id: 7, state: "failed", finished_at: "2026-01-01T00:00:03Z", duration_seconds: 2, current_step: null }),
    required_capabilities: {},
    worker_hostname: "worker-1",
    target_revision: "abc123",
    repeat_of_run_id: null,
    can_run_again: true,
    steps: [step()],
    teardown: [],
    ...overrides
  }
}
