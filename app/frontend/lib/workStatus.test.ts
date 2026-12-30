import { describe, expect, it } from "vitest"
import { resolveEpicStatus, resolveJobStatus } from "./workStatus"

describe("Job presentation", () => {
  for (const [tone, keys] of Object.entries({
    neutral: ["backlog", "needs_triage", "pending", "closed", "preempted", "unknown", "restricted"],
    info: ["triaging", "queued", "running", "coding", "landing", "repairing"],
    warning: ["blocked_by_epic", "implemented", "paused"],
    danger: ["failed", "landing_failed", "dependency_failed", "gave_up"],
    success: ["approved", "no_change_needed", "merged", "completed"]
  })) {
    it.each(keys)("resolves %s", (state) => {
      const result = resolveJobStatus({ state })
      expect(result).toMatchObject({ key: state, tone, labelKey: `work_status.${state}` })
      if (tone !== "info" || state === "queued") expect(result.motion).toBe("still")
    })
  }

  it.each([
    ["external_pr_merged", "merged"],
    ["external_pr_closed", "closed"],
    ["preempted", "preempted"],
    ["pr_merged", "merged"],
    ["promotion_landed", "merged"],
    ["not_needed", "no_change_needed"],
    ["no_changes", "no_change_needed"],
    ["investigation_reported", "completed"],
    ["already_implemented", "completed"],
    ["implemented_elsewhere", "completed"],
    ["hotfix_sync_landed", "completed"],
    ["emergency_landed", "completed"],
    ["repair_exhausted", "gave_up"],
    ["too_many_failures", "gave_up"],
    ["too_many_workflows", "gave_up"],
    ["replaced", "closed"],
    ["operator_cancelled", "cancelled"],
    ["cancelled", "cancelled"],
    ["deploy", "closed"],
    ["obsolete", "closed"],
    ["future", "closed"],
    [null, "closed"]
  ])("resolves legacy closure %s before stale activity", (closure_reason, key) => {
    expect(resolveJobStatus({ state: "closed", closure_reason, active_repair_work: {}, summary_state: "preempted" }).key).toBe(key)
  })

  it("preserves a neutral cancellation even when the row omits the closure reason", () => {
    expect(resolveJobStatus({ work_status: { state: "closed", effective_state: "cancelled", outcome: "neutral" } })).toMatchObject({
      key: "cancelled",
      tone: "neutral",
      motion: "still"
    })
  })

  it("trusts registry outcomes and discards restricted evidence", () => {
    const work_status = { state: "closed", outcome: "success", effective_state: "completed" } as const
    expect(resolveJobStatus({ work_status, closure_reason: "plugin" }).key).toBe("completed")
    expect(resolveJobStatus({ restricted: true, work_status, needs_attention: true })).toEqual(resolveJobStatus({ state: "restricted" }))
    expect(resolveJobStatus({ state: "running", work_status }).key).toBe("running")
  })

  it.each([
    [{}, "unknown"],
    [{ state: "constructor" }, "unknown"],
    [{ state: "awaiting_review" }, "implemented"],
    [{ state: "approved", workflow: { state: "running" } }, "running"],
    [{ state: "approved", summary_state: "landing", workflow: { state: "running" } }, "landing"],
    [{ state: "landing", summary_state: "queued" }, "landing"],
    [{ state: "landing", active_repair_work: {} }, "repairing"],
    [{ state: "blocked_by_epic", active_repair_work: {} }, "blocked_by_epic"],
    [{ state: "running", work_status: { blocker: "failed", active_work: "repairing" } }, "failed"],
    [{ state: "running", start_blocked_reason: "dependency_failed" }, "dependency_failed"],
    [{ state: "approved", landing_failure_reason: "failure", active_landing_work: {} }, "landing_failed"],
    [{ state: "coding", manual_paused: true }, "paused"]
  ] as const)("resolves current evidence %j", (input, key) => {
    expect(resolveJobStatus(input).key).toBe(key)
  })
})

describe("Epic presentation", () => {
  it.each([
    ["backlog", "neutral"],
    ["archived", "neutral"],
    ["ready", "info"],
    ["in_progress", "info"],
    ["landing", "info"],
    ["done", "success"]
  ])("resolves %s with separate attention", (state, tone) => {
    expect(resolveEpicStatus({ state, stuck: true })).toMatchObject({ key: state, tone, attention: true })
    expect(resolveEpicStatus({ state, landing: true }).key).toBe(["done", "archived"].includes(state) ? state : "landing")
  })
  it("respects redaction and authoritative landing signals", () => {
    expect(resolveEpicStatus({ restricted: true, landing: true, stuck: true })).toMatchObject({ key: "restricted", attention: false })
    expect(resolveEpicStatus({ state: "ready", landing: false, work_status: { effective_state: "landing" } }).key).toBe("ready")
  })
})
