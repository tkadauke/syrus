<<<<<<< HEAD
import type {
  DefinitionChange,
  EditorOptions,
  EditorState,
  TargetRecord,
  HistoryRun,
  IncidentEntry,
  IncidentListEntry,
  InFlightPayload,
  MonitorDetail,
  MonitorHistory,
  MonitorRow,
  VersionDiff,
  VersionEntry,
  MonitorsPayload,
  RunInspection,
  RunSummary,
  StepEntry
} from "./api/monitors"
=======
import type { DefinitionChange, HistoryRun, InFlightPayload, MonitorDetail, MonitorHistory, MonitorRow, VersionDiff, VersionEntry, MonitorsPayload, RunInspection, RunSummary, StepEntry } from "./api/monitors"
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)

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
    flake_count: 0,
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

export function monitorDetail(overrides: Partial<MonitorDetail> = {}): MonitorDetail {
  return {
    monitor: {
      id: 1,
      name: "checkout",
      state: "passing",
      enabled: true,
      disabled_reason: null,
      disabled_until: null,
      target: { id: 1, name: "staging", base_url: "https://staging.example.com" },
      interval_minutes: 5,
      after_deploy: true,
      alert_policy: "investigate",
      notification_channels: ["ops"],
      product_regression_handling: "offer_fix",
      version_number: 3,
      pass_rate: 0.975,
      decided_runs: 40,
<<<<<<< HEAD
      flake_count: 0,
=======
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
      last_run: null
    },
    steps: [
      {
        id: "health",
        type: "http",
        position: 0,
        enabled: true,
        disabled_reason: null,
        disabled_until: null,
        config: { method: "GET", path: "/health", timeout_ms: 5000 },
        assertions: [
          { id: "status_ok", type: "status", op: "equals", value: 200 },
          { id: "fast", type: "latency", max_ms: 800 }
        ],
        extracts: []
      },
      {
        id: "login",
        type: "http",
        position: 1,
        enabled: false,
        disabled_reason: "upstream outage",
        disabled_until: null,
        config: { method: "POST", path: "/login" },
        assertions: [],
        extracts: []
      }
    ],
    teardown: [],
    pending_versions: 1,
<<<<<<< HEAD
    incidents: { available: true, open: [], past: [] },
=======
    incidents: { available: false, open: [], past: [] },
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
    ...overrides
  }
}

<<<<<<< HEAD
export function incidentEntry(overrides: Partial<IncidentEntry> = {}): IncidentEntry {
  return {
    id: 7,
    state: "open",
    step_id: "health",
    outcome_code: "assertion_failed",
    failure_count: 2,
    consecutive_passes: 0,
    close_after_passes: 2,
    first_run_id: 40,
    last_run_id: 44,
    opened_at: "2026-12-23T10:00:00Z",
    last_failure_at: "2026-12-23T11:00:00Z",
    closed_at: null,
    acknowledged: false,
    acknowledged_at: null,
    acknowledged_by_id: null,
    acknowledgement_reason: null,
    ...overrides
  }
}

export function incidentListEntry(overrides: Partial<IncidentListEntry> = {}): IncidentListEntry {
  return { ...incidentEntry(), status: "open", monitor: { id: 3, name: "Staging health" }, ...overrides }
}

=======
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
export function historyRun(overrides: Partial<HistoryRun> = {}): HistoryRun {
  return {
    id: 50,
    kind: "passed",
    state: "passed",
    trigger: "schedule",
    version_number: 3,
    target_revision: null,
    started_at: "2026-12-23T10:00:00Z",
    finished_at: "2026-12-23T10:00:02Z",
    duration_ms: 2000,
    failed_step_id: null,
    failed_outcome: null,
    ...overrides
  }
}

export function historyPayload(overrides: Partial<MonitorHistory> = {}): MonitorHistory {
  return {
    runs: [
      historyRun({ id: 53, kind: "failed", state: "failed", failed_step_id: "health", failed_outcome: "timeout" }),
      historyRun({ id: 52, kind: "flaked", state: "failed" }),
      historyRun({ id: 51 }),
      historyRun({ id: 50 })
    ],
    step_durations: [
      {
        step_id: "health",
        points: [
          { run_id: 50, at: "2026-12-23T10:00:00Z", duration_ms: 120, outcome: "passed" },
          { run_id: 51, at: "2026-12-23T10:05:00Z", duration_ms: 140, outcome: "passed" },
          { run_id: 53, at: "2026-12-23T10:15:00Z", duration_ms: 5000, outcome: "timeout" }
        ]
      }
    ],
    next_before_id: null,
    limit: 50,
    ...overrides
  }
}

export function versionEntry(overrides: Partial<VersionEntry> = {}): VersionEntry {
  return {
    number: 1,
    base_number: null,
    approval_state: "not_required",
    pending: false,
    loosening: false,
    current: false,
    changes_count: 0,
    loosening_changes_count: 0,
    decision_reason: null,
    decided_at: null,
    created_at: "2026-12-20T10:00:00Z",
    ...overrides
  }
}

export function versionsPayload() {
  return {
    versions: [
      versionEntry({ number: 3, base_number: 2, approval_state: "pending", pending: true, loosening: true, changes_count: 2, loosening_changes_count: 1 }),
      versionEntry({ number: 2, base_number: 1, current: true, changes_count: 1 }),
      versionEntry({ number: 1 })
    ]
  }
}

export function diffChange(overrides: Partial<DefinitionChange> = {}): DefinitionChange {
  return {
    kind: "assertion_removed",
    section: "steps",
    step_id: "health",
    assertion_id: "fast",
    loosening: true,
    before: { id: "fast", type: "latency", max_ms: 800 },
    after: null,
    ...overrides
  }
}

export function diffPayload(overrides: Partial<VersionDiff> = {}): VersionDiff {
  return {
    from: versionEntry({ number: 2, current: true }),
    to: versionEntry({ number: 3, pending: true, approval_state: "pending", loosening: true }),
    loosening: true,
    changes: [
      diffChange(),
<<<<<<< HEAD
      diffChange({
        kind: "assertion_added",
        assertion_id: "has_body",
        loosening: false,
        before: null,
        after: { id: "has_body", type: "body_contains", value: "ok" }
      })
=======
      diffChange({ kind: "assertion_added", assertion_id: "has_body", loosening: false, before: null, after: { id: "has_body", type: "body_contains", value: "ok" } })
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
    ],
    ...overrides
  }
}
<<<<<<< HEAD

export function targetRecord(overrides: Partial<TargetRecord> = {}): TargetRecord {
  return {
    id: 1,
    name: "staging",
    base_url: "https://staging.example.com",
    allowed_hosts: ["staging.example.com", "api.example.com"],
    credential_refs: [{ name: "api", credential: "staging-api-token" }],
    revision_source: null,
    monitors_count: 2,
    ...overrides
  }
}

export function editorOptions(overrides: Partial<EditorOptions> = {}): EditorOptions {
  return {
    step_types: ["http", "script", "wait"],
    assertion_types: ["status", "latency", "json"],
    alert_policies: ["investigate", "alert_only"],
    product_regression_handling: ["offer_fix", "file_automatically"],
    interval_range: { min: 1, max: 60 },
    targets: [targetRecord()],
    modules: [{ name: "helpers", version_number: 2 }],
    ...overrides
  }
}

export function editorState(overrides: Partial<EditorState> = {}): EditorState {
  return {
    monitor: {
      id: 1,
      name: "checkout",
      target_id: 1,
      interval_minutes: 5,
      after_deploy: true,
      alert_policy: "investigate",
      notification_channels: ["ops"],
      product_regression_handling: "offer_fix"
    },
    definition: {
      steps: [
        {
          id: "health",
          type: "http",
          config: { method: "GET", path: "/health", timeout_ms: 5000 },
          assertions: [
            { id: "status_ok", type: "status", op: "equals", value: 200 },
            { id: "fast", type: "latency", max_ms: 800 }
          ],
          extracts: []
        }
      ],
      teardown: [],
      modules: [],
      variables: {}
    },
    version_number: 3,
    pending_version_number: null,
    ...overrides
  }
}
=======
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
