import i18n from "i18next"
import type { ToolCardContext, ToolCardExample, ToolCardRenderer } from "@app/pluginToolCards"
import { isPlainObject } from "@app/toolCardParsing"
import { ErrorCard } from "@app/routes/chat/chatHelperToolCard"
import { CardShell, displayValue, numberValue, Row, StatePill } from "@app/routes/chat/toolCardUi"

// One card for every monitor tool: a typed refusal, a pending confirmation, or
// the facts the tool returned. Each tool names its own summary key and rows;
// the geometry of the collapsed row stays the shared one.
export type MonitorToolName =
  | "monitor_list"
  | "monitor_show"
  | "monitor_runs"
  | "monitor_targets"
  | "monitor_dry_run"
  | "monitor_create"
  | "monitor_update"
  | "monitor_pause"
  | "monitor_resume"
  | "monitor_run_now"
  | "monitor_acknowledge"
  | "monitor_investigate"

const CONFIRMED_TOOLS: MonitorToolName[] = [
  "monitor_create",
  "monitor_update",
  "monitor_pause",
  "monitor_resume",
  "monitor_run_now",
  "monitor_acknowledge",
  "monitor_investigate"
]

function t(key: string, options?: Record<string, unknown>) {
  return i18n.t(`monitors:${key}`, options)
}

type Refusal = { code: string; message: string }

function refusalOf(context: ToolCardContext): Refusal | null {
  const parsed = context.parsedResult
  if (!isPlainObject(parsed) || !isPlainObject(parsed.error)) return null
  const code = displayValue(parsed.error.code)
  if (!code) return null
  return { code, message: displayValue(parsed.error.message) ?? code }
}

function result(context: ToolCardContext): Record<string, unknown> | null {
  return isPlainObject(context.parsedResult) && !refusalOf(context) ? context.parsedResult : null
}

function pendingState(context: ToolCardContext, parsed: Record<string, unknown>) {
  const confirmationId = displayValue(parsed.pending_action_id)
  const live = context.livePendingAction
  const matched = live && confirmationId && displayValue(live.id) === confirmationId ? live : null
  return matched?.state || displayValue(parsed.state) || "pending"
}

function summaryOf(toolName: MonitorToolName, context: ToolCardContext, parsed: Record<string, unknown>) {
  const count = (value: unknown) => (Array.isArray(value) ? value.length : 0)
  switch (toolName) {
    case "monitor_list":
      return t("tool_list_summary", { count: count(parsed.monitors) })
    case "monitor_show": {
      const monitor = isPlainObject(parsed.monitor) ? parsed.monitor : {}
      return t("tool_show_summary", { name: displayValue(monitor.name) ?? "", state: displayValue(monitor.state) ?? "" })
    }
    case "monitor_runs":
      return Array.isArray(parsed.runs)
        ? t("tool_runs_summary", { count: parsed.runs.length })
        : t("tool_run_summary", { id: displayValue((isPlainObject(parsed.run) ? parsed.run : {}).id) ?? "" })
    case "monitor_targets":
      return t("tool_targets_summary", { count: count(parsed.targets) })
    case "monitor_dry_run":
      return t("tool_dry_run_summary", { id: displayValue(parsed.run_id) ?? "" })
    default:
      return t(`tool_${toolName.replace("monitor_", "")}_summary`, { state: pendingState(context, parsed) })
  }
}

function facts(parsed: Record<string, unknown>) {
  const monitor = isPlainObject(parsed.monitor) ? parsed.monitor : null
  const target = isPlainObject(parsed.target) ? parsed.target : null
  const failure = isPlainObject(parsed.failure) ? parsed.failure : null
  const legacy = isPlainObject(parsed.incident) ? parsed.incident : null
  const rows: Array<[string, string | null]> = [
    [t("tool_row_name"), displayValue(parsed.name) ?? displayValue(monitor?.name)],
    [t("tool_row_monitor"), displayValue(monitor?.id)],
    [t("tool_row_target"), displayValue(target?.name)],
    [t("tool_row_step"), displayValue(parsed.step_id)],
    [t("tool_row_until"), displayValue(parsed.until)],
    [t("tool_row_failure"), displayValue(parsed.failure_id ?? failure?.failure_id ?? failure?.id ?? parsed.incident_id ?? legacy?.id)],
    [t("tool_row_reason"), displayValue(parsed.reason)],
    [t("tool_row_version"), displayValue(parsed.version_number)],
    [t("tool_row_run"), displayValue(parsed.run_id)]
  ]
  return rows.filter((row): row is [string, string] => row[1] !== null)
}

export function monitorToolCard(toolName: MonitorToolName): ToolCardRenderer {
  const writes = CONFIRMED_TOOLS.includes(toolName)
  return {
    toolName,
    readOnly: !writes && toolName !== "monitor_dry_run",
    collapsedSummary(context) {
      // Stream building can precede the plugin locale gate. Leave the summary
      // empty so ToolGroup computes it after loading the active translations.
      if (!i18n.hasResourceBundle(i18n.language, "monitors")) return null
      const refusal = refusalOf(context)
      if (refusal) return t("tool_refused_summary", { code: refusal.code })
      const parsed = result(context)
      return parsed ? summaryOf(toolName, context, parsed) : null
    },
    renderExpanded(context) {
      const refusal = refusalOf(context)
      if (refusal) return <ErrorCard message={refusal.message} title={t("tool_refused_title", { code: refusal.code })} />
      const parsed = result(context)
      if (!parsed) return null

      const held = parsed.held_for_approval === true
      const changes = Array.isArray(parsed.changes) ? parsed.changes.length : (numberValue(parsed.changes) ?? 0)
      return (
        <CardShell>
          <div className="flex min-w-0 flex-wrap items-center gap-2">
            {writes ? <StatePill state={pendingState(context, parsed)} /> : null}
            <span className="min-w-0 break-words text-sm font-medium text-text-primary">{summaryOf(toolName, context, parsed)}</span>
          </div>
          <dl className="grid min-w-0 gap-1 sm:grid-cols-2">
            {facts(parsed).map(([label, value]) => (
              <Row key={label} label={label} value={value} />
            ))}
            {changes > 0 ? <Row label={t("tool_row_changes")} value={String(changes)} /> : null}
          </dl>
          {held ? <div className="text-warning-text">{t("tool_held_for_approval")}</div> : null}
        </CardShell>
      )
    }
  }
}

const EXAMPLE_RESULTS: Record<MonitorToolName, Record<string, unknown>> = {
  monitor_list: { monitors: [{ id: 1, name: "Staging health", state: "passing" }], total: 1 },
  monitor_show: { monitor: { id: 1, name: "Staging health", state: "passing" }, steps: [], teardown: [] },
  monitor_runs: { runs: [{ id: 41, state: "passed" }], limit: 50 },
  monitor_targets: { targets: [{ id: 1, name: "staging" }] },
  monitor_dry_run: { operation: "dry_run", target: { id: 1, name: "staging" }, run_id: 77, state: "queued" },
  monitor_create: {
    operation: "create",
    name: "Staging health",
    target: { id: 1, name: "staging" },
    version_number: 1,
    held_for_approval: false,
    pending_action_id: 501,
    state: "pending"
  },
  monitor_update: {
    operation: "update",
    monitor: { id: 1, name: "Staging health" },
    version_number: 2,
    held_for_approval: true,
    changes: [{ kind: "assertion_removed" }],
    pending_action_id: 502,
    state: "pending"
  },
  monitor_pause: {
    operation: "pause",
    monitor: { id: 1, name: "Staging health" },
    step_id: "health",
    until: "2026-12-31T00:00:00Z",
    pending_action_id: 503,
    state: "pending"
  },
  monitor_resume: { operation: "resume", monitor: { id: 1, name: "Staging health" }, pending_action_id: 504, state: "pending" },
  monitor_run_now: { operation: "run_now", monitor: { id: 1, name: "Staging health" }, version_number: 2, pending_action_id: 505, state: "pending" },
  monitor_acknowledge: { operation: "acknowledge", failure_id: 9, failure: { id: 9 }, reason: "Known deploy window", pending_action_id: 506, state: "pending" },
  monitor_investigate: { operation: "investigate", failure_id: 9, failure: { id: 9 }, repository: "acme/app", pending_action_id: 507, state: "pending" }
}

export function monitorToolCardExamples(toolName: MonitorToolName): ToolCardExample[] {
  const refusal = {
    error: { code: "dry_run_required", message: "A definition must pass a dry run against this target before it is saved (latest dry run: none).", issues: [] }
  }
  const examples: ToolCardExample[] = [{ id: "refused", label: "Refused with a typed reason", parsedResult: refusal, resultError: true }]
  examples.unshift({ id: "answer", label: "Answer", parsedResult: EXAMPLE_RESULTS[toolName] })
  return examples
}
