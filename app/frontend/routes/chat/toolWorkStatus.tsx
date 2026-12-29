import { WorkStatusAttention, WorkStatusPill } from "../../components/WorkStatus"
import { resolveEpicStatus, resolveJobStatus, type WorkStatus } from "../../lib/workStatus"
import { isPlainObject } from "../../toolCardParsing"
import i18n from "../../i18n"
import { displayValue, StatePill, toolCardStateLabel } from "./toolCardUi"

function text(value: unknown) {
  return typeof value === "string" ? value.trim() || undefined : undefined
}

export function recordedState(record: Record<string, unknown>) {
  return text(record.state) ?? (isPlainObject(record.work_status) ? text(record.work_status.state) : undefined)
}

export function snapshotJob(snapshot: unknown, jobId: unknown) {
  const id = displayValue(jobId)
  if (!id || !isPlainObject(snapshot) || !Array.isArray(snapshot.jobs)) return null
  const job = snapshot.jobs.find((entry) => isPlainObject(entry) && displayValue(entry.id) === id)
  return isPlainObject(job) && recordedState(job) ? job : null
}

export type ToolStatus = WorkStatus & { legacyLabel?: string }

// Resolve only the tool's recorded evidence. A transcript may predate work_status.
export function toolStatus(kind: "job" | "epic", record: Record<string, unknown>, state = record.state): ToolStatus {
  const payload = isPlainObject(record.work_status) ? record.work_status : undefined
  const wire =
    payload && [payload.state, payload.effective_state, payload.outcome].every((value) => value == null || typeof value === "string") ? payload : undefined
  const raw = text(state) ?? text(wire?.state)
  const stale = raw && wire?.state && raw !== wire.state
  const input = {
    state: raw,
    restricted: record.restricted === true || payload?.state === "restricted" || payload?.effective_state === "restricted",
    work_status: stale ? undefined : wire,
    closure_reason: text(record.closure_reason),
    summary_state: text(record.summary_state),
    manual_paused: record.manual_paused === true,
    needs_attention: record.needs_attention === true,
    landing_failure_reason: text(record.landing_failure_reason),
    start_blocked_reason: text(record.start_blocked_reason),
    active_repair_work: record.active_repair_work === true || isPlainObject(record.active_repair_work),
    active_landing_work: record.active_landing_work === true || isPlainObject(record.active_landing_work),
    landing: typeof record.landing === "boolean" ? record.landing : undefined,
    stuck: record.stuck === true
  }
  const status = kind === "job" ? resolveJobStatus(input) : resolveEpicStatus(input)
  return status.key === "unknown" && raw ? { ...status, legacyLabel: raw } : status
}

export function toolStatusLabel(status: ToolStatus) {
  return status.legacyLabel ? toolCardStateLabel(status.legacyLabel) : i18n.t(`common:${status.labelKey}`)
}

export function ToolStatusPill({ status, striped }: { status: ToolStatus; striped?: boolean }) {
  return (
    <span className="inline-flex w-fit max-w-full flex-wrap items-center gap-1">
      {status.legacyLabel ? <StatePill state={status.legacyLabel} tone="neutral" /> : <WorkStatusPill compact={!striped} status={status} striped={striped} />}
      <WorkStatusAttention status={status} />
    </span>
  )
}
