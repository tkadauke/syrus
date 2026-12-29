import type { SemanticTone } from "../components/ui/Pill"

const jobStages = {
  backlog: ["neutral", "inbox"],
  needs_triage: ["neutral", "question"],
  triaging: ["info", "search", "pulse"],
  queued: ["info", "clock"],
  running: ["info", "ring", "spin"],
  coding: ["info", "terminal", "blink"],
  landing: ["info", "tray", "dock"],
  repairing: ["info", "wrench", "spin"],
  blocked_by_epic: ["warning", "pause"],
  implemented: ["warning", "review"],
  paused: ["warning", "pause"],
  failed: ["danger", "error"],
  landing_failed: ["danger", "error"],
  dependency_failed: ["danger", "error"],
  approved: ["success", "approval"],
  no_change_needed: ["success", "check"],
  merged: ["success", "check"],
  completed: ["success", "check"],
  gave_up: ["danger", "error"],
  closed: ["neutral", "stop"],
  cancelled: ["neutral", "stop"],
  pending: ["neutral", "clock"],
  preempted: ["neutral", "skip"],
  unknown: ["neutral", "question"],
  restricted: ["neutral", "lock"]
} as const

const epicStages = {
  backlog: jobStages.backlog,
  ready: ["info", "play"],
  in_progress: ["info", "play"],
  landing: jobStages.landing,
  done: jobStages.completed,
  archived: ["neutral", "inbox"],
  restricted: jobStages.restricted,
  unknown: jobStages.unknown
} as const

export type JobStage = keyof typeof jobStages
export type EpicStage = keyof typeof epicStages
type Stage = JobStage | EpicStage
type Treatment = (typeof jobStages)[JobStage] | (typeof epicStages)[EpicStage]
type Blocker = "paused" | "blocked_by_epic" | "failed" | "landing_failed" | "dependency_failed"
type Activity = "repairing" | "landing" | "running"
export type WorkStatusPayload<S extends Stage = JobStage> = {
  state: string
  effective_state: S
  outcome: "merged" | "success" | "gave_up" | "neutral" | null
  blocker?: Blocker | null
  active_work?: Activity | null
}

export type WorkStatus = {
  key: Stage
  tone: SemanticTone
  labelKey: `work_status.${Stage}`
  icon: Treatment[1]
  motion: "still" | "pulse" | "spin" | "blink" | "dock"
  attention: boolean
}

export type JobStatusInput = {
  state?: string | null
  summary_state?: string | null
  work_status?: Partial<WorkStatusPayload> | null
  closure_reason?: string | null
  restricted?: boolean
  needs_attention?: boolean
  manual_paused?: boolean
  landing_failure_reason?: string | null
  start_blocked_reason?: string | null
  active_repair_work?: object | boolean | null
  active_landing_work?: object | boolean | null
  workflow?: { state?: string | null } | null
}

export type EpicStatusInput = {
  state?: string | null
  work_status?: Partial<WorkStatusPayload<EpicStage>> | null
  landing?: boolean
  stuck?: boolean
  restricted?: boolean
}

function treatment(key: Stage, [tone, icon, motion]: Treatment, attention = false): WorkStatus {
  return { key, tone, labelKey: `work_status.${key}`, icon, motion: motion ?? "still", attention: key !== "restricted" && attention }
}

// Only needed for older records. Plugin success is determined by the server registry.
function closure(reason: string | null | undefined, status?: JobStatusInput["work_status"]): JobStage {
  if (status?.outcome === "merged") return "merged"
  if (status?.outcome === "success") return status.effective_state === "no_change_needed" ? "no_change_needed" : "completed"
  if (status?.outcome === "gave_up") return "gave_up"
  if (status?.outcome === "neutral") {
    const key = status.effective_state
    return key === "cancelled" || key === "preempted" ? key : "closed"
  }
  if (reason === "cancelled" || reason === "operator_cancelled") return "cancelled"
  if (!reason) return "closed"
  if (["pr_merged", "external_pr_merged", "promotion_landed"].includes(reason)) return "merged"
  if (["no_changes", "not_needed"].includes(reason)) return "no_change_needed"
  if (["investigation_reported", "already_implemented", "implemented_elsewhere", "emergency_landed", "hotfix_sync_landed"].includes(reason)) return "completed"
  if (["repair_exhausted", "too_many_failures", "too_many_workflows"].includes(reason)) return "gave_up"
  return reason === "preempted" ? "preempted" : "closed"
}

function jobKey(job: JobStatusInput): JobStage {
  const wire = job.work_status
  if (job.restricted || [job.state, job.summary_state, wire?.state, wire?.effective_state].includes("restricted")) return "restricted"
  const state = job.state ?? wire?.state ?? job.summary_state
  const current = wire?.state && state !== wire.state ? null : wire
  if (state === "closed") return closure(job.closure_reason, current)
  const summary = current?.effective_state ?? job.summary_state
  const candidates = [current?.blocker, summary, state]
  if (job.start_blocked_reason === "dependency_failed") return "dependency_failed"
  if (job.landing_failure_reason) return "landing_failed"
  for (const key of ["dependency_failed", "landing_failed", "blocked_by_epic", "paused"] as const) {
    if (candidates.includes(key)) return key
  }
  if (job.manual_paused || ["manual_pause", "provider_availability"].includes(job.start_blocked_reason ?? "")) return "paused"
  if (summary === "failed" || current?.blocker === "failed") return "failed"
  if (job.active_repair_work || current?.active_work === "repairing" || candidates.includes("repairing")) return "repairing"
  if (state === "failed") return "failed"
  if (job.active_landing_work || current?.active_work === "landing" || candidates.includes("landing")) return "landing"
  if (state === "coding" || state === "triaging") return state
  if (job.workflow?.state === "running" || current?.active_work === "running" || candidates.includes("running")) return "running"
  const key = summary === "queued" && state && state !== "queued" ? state : (summary ?? state)
  if (key === "awaiting_review") return "implemented"
  return key && Object.hasOwn(jobStages, key) ? (key as JobStage) : "unknown"
}

export function resolveJobStatus(job: JobStatusInput): WorkStatus {
  const key = jobKey(job)
  return treatment(key, jobStages[key], job.needs_attention)
}

export function resolveEpicStatus(epic: EpicStatusInput): WorkStatus {
  const state = epic.state ?? epic.work_status?.state ?? epic.work_status?.effective_state
  if (epic.restricted || [state, epic.work_status?.state, epic.work_status?.effective_state].includes("restricted"))
    return treatment("restricted", epicStages.restricted)
  const landing = epic.landing ?? epic.work_status?.effective_state === "landing"
  const key =
    state === "done" || state === "archived" ? state : landing ? "landing" : state && Object.hasOwn(epicStages, state) ? (state as EpicStage) : "unknown"
  return treatment(key, epicStages[key], epic.stuck)
}
