import type { InFlightPayload, MonitorRow, MonitorsPayload, RunInspection, RunSummary, StepEntry } from "./api/monitors"

// Shared builders for the Monitors view specs.
export function monitorRow(overrides: Partial<MonitorRow> = {}): MonitorRow {
  return {
    id: 1,
    name: "checkout",
    state: "passing",
    enabled: true,
    disabled_reason: null,
    disabled_until: null,
    target: { id: 1, name: "staging" },
    interval_minutes: 5,
    alert_policy: "investigate",
    version_number: 3,
    last_run: { id: 11, state: "passed", trigger: "schedule", started_at: "2026-12-23T10:00:00Z", finished_at: "2026-12-23T10:00:02Z", duration_ms: 2000 },
    pass_rate: 0.975,
    decided_runs: 40,
    durations_ms: [1800, 2000, 2400, 2100],
    ...overrides
  }
}

export function monitorsPayload(overrides: Partial<MonitorsPayload> = {}): MonitorsPayload {
  return {
    monitors: [monitorRow()],
    total: 1,
    in_flight_count: 0,
    filter: { and: [] },
    filter_schema: [
      {
        field: "state",
        label: "State",
        bucket: "enum",
        operators: ["is", "is_not", "is_one_of", "is_none_of"],
        values: ["passing", "failing", "flaky", "disabled", "unknown"]
      },
      { field: "name", label: "Name", bucket: "string", operators: ["contains", "equals"] }
    ],
    ...overrides
  }
}

export function runSummary(overrides: Partial<RunSummary> = {}): RunSummary {
  return {
    id: 21,
    state: "running",
    trigger: "schedule",
    monitor: { id: 1, name: "checkout" },
    target: { id: 1, name: "staging" },
    version_number: 3,
    worker_hostname: "worker-1",
    queued_at: "2026-12-23T10:00:00Z",
    started_at: "2026-12-23T10:00:01Z",
    finished_at: null,
    elapsed_ms: 20_000,
    deadline_ms: 60_000,
    completed_steps: 1,
    total_steps: 3,
    current_step: { step_id: "create_order", type: "http", phase: "steps", position: 1, elapsed_ms: 5_000, deadline_ms: 10_000 },
    ...overrides
  }
}

export function inFlightPayload(runs: RunSummary[] = [runSummary()]): InFlightPayload {
  return { runs, server_time: "2026-12-23T10:00:21Z" }
}

export function stepEntry(overrides: Partial<StepEntry> = {}): StepEntry {
  return {
    id: "health",
    type: "http",
    phase: "steps",
    position: 0,
    enabled: true,
    config: { method: "GET", path: "/health", timeout_ms: 5000 },
    assertions: [{ id: "status_ok", type: "status" }],
    outcome: "passed",
    fields: {},
    duration_ms: 42,
    started_at: "2026-12-23T10:00:01Z",
    artifacts: [],
    ...overrides
  }
}

export function runInspection(overrides: Partial<RunInspection> = {}): RunInspection {
  return {
    run: {
      id: 31,
      state: "failed",
      trigger: "schedule",
      dry_run: false,
      monitor: { id: 1, name: "checkout" },
      target: { id: 1, name: "staging" },
      version_number: 3,
      repeat_of_run_id: null,
      target_revision: "abc1234",
      worker_hostname: "worker-1",
      interruption_reason: null,
      cancellation_reason: null,
      queued_at: "2026-12-23T10:00:00Z",
      started_at: "2026-12-23T10:00:01Z",
      finished_at: "2026-12-23T10:00:05Z",
      duration_ms: 4000,
      teardown_failed: false
    },
    progress: { elapsed_ms: 4000, deadline_ms: 20_000, completed_steps: 2, total_steps: 2, current_step: null },
    steps: [
      stepEntry(),
      stepEntry({
        id: "create_order",
        position: 1,
        outcome: "assertion_failed",
        duration_ms: 310,
        fields: { assertion: "status_ok", expected: 201, actual: 500, observed_at: "response" },
        artifacts: [
          {
            id: 1,
            kind: "response_body",
            content_type: "application/json",
            byte_size: 21,
            created_at: null,
            binary: false,
            content: '{"error":"boom"}',
            truncated: false
          },
          {
            id: 2,
            kind: "script_log",
            content: "creating order\nretrying",
            content_type: "text/plain",
            byte_size: 23,
            created_at: null,
            binary: false,
            truncated: false
          },
          { id: 3, kind: "screenshot", content_type: "image/png", byte_size: 9, created_at: null, binary: true, content: null, truncated: false }
        ]
      })
    ],
    teardown: [stepEntry({ id: "cleanup", phase: "teardown", position: 0 })],
    run_again: { available: true, reason: null, blocked_by_run_id: null },
    ...overrides
  }
}
