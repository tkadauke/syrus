import { useState } from "react"
import { Button } from "../../components/Button"
import { Section } from "../../components/ui"
import { useT } from "../../hooks/useT"
import type { JobDetailPayload, JobRecoveryDecision } from "../../api/jobs"
import { CommandButton, useJobCommand } from "./command"
import { FailedReviewOverrides } from "./OutcomeOverrideAction"
import { RetryFeedbackDialog } from "./JobHeader"
import { retryGuidanceConfig } from "./retryGuidance"

const ACTION_KEYS: Record<JobRecoveryDecision["recommended_action"], string> = {
  close_no_change: "repair_close_no_change",
  abandon: "repair_abandon",
  rerun_unchanged: "recovery_action_rerun",
  retry_fresh_session: "recovery_action_retry_fresh_session",
  resume: "recovery_action_resume",
  repair_with_guidance: "recovery_action_repair",
  restart_grade_loop: "recovery_action_restart_grade_loop",
  answer_question: "recovery_action_answer_question",
  run_branch: "recovery_action_run_branch",
  rebuild_unit: "recovery_action_rebuild_unit",
  fresh_implementation: "recovery_action_restart_implementation",
  wait: "recovery_action_wait",
  operator_only: "recovery_action_operator_only"
}

const HISTORY_ACTIONS: Record<string, string> = {
  increase_budget: "recovery_increased_budget",
  switch_provider: "recovery_switched_provider",
  recheck_external: "recovery_rechecked_provider",
  hold: "recovery_held",
  release_lock: "recovery_locks_released"
}

const HISTORY_REASONS: Record<string, string> = {
  recheck_external: "recovery_rechecked_provider",
  scheduled_retry: "recovery_scheduled_retry",
  queued_relaunch: "recovery_queued_relaunch",
  runaway_protection: "recovery_runaway_protection",
  inactive_holder: "recovery_inactive_holder"
}

export function RecoveryCard({ command, payload }: { command: ReturnType<typeof useJobCommand>; payload: JobDetailPayload }) {
  const { t } = useT("jobs")
  const [dialogOpen, setDialogOpen] = useState(false)
  const decision = payload.actions.recovery_decision
  function historyLabel(labels: Record<string, string>, value: string, fallback = value) {
    return Object.hasOwn(labels, value) ? t(labels[value]) : fallback
  }
  const repairs = (
    <>
      <RepairControls command={command} payload={payload} />
      {payload.job.state === "failed" ? <FailedReviewOverrides jobId={payload.job.id} /> : null}
    </>
  )
  if (!decision || !["failed", "blocked", "cancelled"].includes(payload.job.state)) return repairs
  const rerun = payload.actions.can_write ? payload.actions.rerun_graders_action : null
  const choices = payload.actions.can_write ? (payload.actions.agent_retries ?? []) : []
  const abandon = decision.recommended_action === "abandon"
  const closure = decision.mode === "closure" || abandon
  const operatorDirected = decision.recommended_action === "operator_only"
  const action =
    payload.actions.recovery_action ||
    (operatorDirected
      ? payload.actions.retry_implementation_action
      : decision.mode === "failed_step"
        ? payload.actions.retry_failed_step_action
        : decision.mode === "implementation"
          ? payload.actions.retry_implementation_action
          : null)
  const failures = decision.measured_failures ?? []
  const inconclusive = (decision.inconclusive_infrastructure_failures ?? []).map(
    (failure) => failure.name || failure.classification || t("recovery_unnamed_infrastructure_failure")
  )
  const timeline = payload.actions.recovery_timeline ?? []
  const resumesCapturedSession = ["resume", "answer_question"].includes(decision.recommended_action)
  const nonActionable = decision.recommended_action === "wait"
  const guidance = retryGuidanceConfig(payload, t)
  const showRetry = !closure && !nonActionable && (action || (!operatorDirected && !rerun))
  const actionLabel = operatorDirected ? t("retry_with") : t(ACTION_KEYS[decision.recommended_action])
  const blocker = decision.mode === "failed_step" ? payload.actions.retry_failed_step_blocker : null
  const workflowLabel = decision.evidence.source_workflow_id ? `WF-${decision.evidence.source_workflow_id}` : null

  const showOptions = (operatorDirected || abandon) && !rerun
  const headline = rerun
    ? t("recovery_grader_snapshot_title")
    : operatorDirected || abandon
      ? t("recovery_operator_title")
      : decision.headline || t(`recovery_title_${decision.kind}`)
  const explanation = rerun
    ? t(decision.kind === "cleaned_up" ? "recovery_grader_snapshot_cleaned" : "recovery_grader_snapshot")
    : abandon
      ? t("recovery_runaway_explanation")
      : operatorDirected
        ? t("recovery_operator_explanation")
        : decision.explanation

  return (
    <Section.Root className="border-l-4 border-l-warning-border" data-testid="job-recovery-card">
      <div className="flex flex-col gap-4">
        <div>
          <p className="text-xs font-semibold uppercase tracking-wide text-warning-text">{t("recovery_eyebrow")}</p>
          <h2 className="mt-1 text-lg font-semibold text-text-primary">{headline}</h2>
          <p className="mt-2 text-sm text-text-secondary">{explanation}</p>
          {operatorDirected && workflowLabel ? (
            <p className="mt-3 text-sm font-medium text-text-secondary">{t("recovery_affected_workflow", { workflow: workflowLabel })}</p>
          ) : null}
        </div>
        {timeline.length ? (
          <div>
            <h3 className="text-sm font-semibold text-text-primary">{t("recovery_history")}</h3>
            <ol className="mt-2 space-y-2 border-l border-border pl-4 text-sm">
              {timeline.map((item) => (
                <li key={item.id}>
                  <span className="font-medium text-text-primary">{historyLabel(HISTORY_ACTIONS, item.action, item.action.replaceAll("_", " "))}</span>
                  <span className="text-text-secondary">
                    {" "}
                    · {item.actor} · {item.origin.replaceAll("_", " ")}
                  </span>
                  {item.resulting_revision ? <code className="ml-2 text-xs">{item.resulting_revision.slice(0, 8)}</code> : null}
                  {item.reason || item.guidance ? (
                    <p className="mt-0.5 text-xs text-text-muted">{item.reason ? historyLabel(HISTORY_REASONS, item.reason) : item.guidance}</p>
                  ) : null}
                </li>
              ))}
            </ol>
          </div>
        ) : null}
        <div className="flex flex-col gap-2 border-t border-border pt-3 sm:flex-row sm:flex-wrap sm:items-center sm:justify-between">
          <p className="text-sm font-medium text-text-primary">
            {showOptions ? t("recovery_available_options") : t("recovery_next_step", { action: rerun?.label ?? actionLabel })}
          </p>
          <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap">
            {choices.map((option) => (
              <Button
                key={option.choice}
                className="h-auto! min-h-[var(--control-height-md)] py-2 wrap-anywhere"
                disabled={command.isPending}
                onClick={() => command.mutate({ method: "post", path: option.path })}
              >
                {option.label}
              </Button>
            ))}
            {rerun ? (
              <Button disabled={command.isPending} onClick={() => command.mutate({ method: "post", path: rerun.path })}>
                {rerun.label}
              </Button>
            ) : null}
            {nonActionable && !rerun ? <span className="text-sm font-medium text-text-secondary">{actionLabel}</span> : null}
            {showRetry ? (
              <Button
                disabled={!payload.actions.can_write || !action || command.isPending}
                onClick={() => setDialogOpen(true)}
                variant={rerun ? "secondary" : "primary"}
              >
                {actionLabel}
              </Button>
            ) : null}
          </div>
        </div>
        {repairs}
        {blocker && payload.actions.can_write ? (
          <p className="text-xs text-text-muted">{blocker.message}</p>
        ) : !payload.actions.can_write ? (
          <p className="text-xs text-text-muted">{t("recovery_action_permission_disabled")}</p>
        ) : !action && !closure && !rerun && !choices.length ? (
          <p className="text-xs text-text-muted">{t(operatorDirected ? "recovery_operator_no_action" : "recovery_action_unavailable")}</p>
        ) : null}
        <details className="text-xs text-text-muted">
          <summary className="cursor-pointer">{t("recovery_execution_details")}</summary>
          <div className="mt-2 space-y-2">
            {workflowLabel ? <p>{t("recovery_workflow", { workflow: workflowLabel })}</p> : null}
            {decision.evidence.source_revision ? <p>{t("recovery_revision", { revision: decision.evidence.source_revision })}</p> : null}
            {decision.evidence.failure_classification ? <p>{decision.evidence.failure_classification}</p> : null}
            {failures.length ? <EvidenceList label={t("recovery_measured_failures")} values={failures} /> : null}
            {inconclusive.length ? <EvidenceList label={t("recovery_excluded_failures")} values={inconclusive} /> : null}
          </div>
        </details>
      </div>
      {dialogOpen && action ? (
        <RetryFeedbackDialog
          command={command}
          initialFeedback={guidance.initialFeedback}
          input={{ method: "post", path: action.path, body: action.body }}
          onClose={() => setDialogOpen(false)}
          payload={payload}
          showProvider={!resumesCapturedSession}
          required={guidance.required}
          submitLabel={actionLabel}
        />
      ) : null}
    </Section.Root>
  )
}
function RepairControls({ command, payload }: { command: ReturnType<typeof useJobCommand>; payload: JobDetailPayload }) {
  const { t } = useT("jobs")
  const { repair_availability: entries, releasable_work_unit_id: unit, recovery_decision: decision } = payload.actions
  if (!payload.actions.can_manage_execution || !entries) return null

  const operations = ["close_no_change", "hold", "release_lock"].filter((operation) => {
    if (!entries[operation]?.available) return false
    if (operation === "release_lock") return Boolean(unit)
    return true
  })
  const paused = entries.hold?.reason_code === "already_paused"
  if (!operations.length && !paused) return null

  return (
    <div className="flex flex-wrap gap-2">
      {paused ? (
        <CommandButton command={command} input={{ method: "post", path: `/api/v1/app/jobs/${payload.job.id}/unpause` }} tone="secondary">
          {t("repair_unpause")}
        </CommandButton>
      ) : null}
      {operations.map((operation) => (
        <CommandButton
          key={operation}
          command={command}
          tone={decision?.recommended_action === operation ? "primary" : "secondary"}
          input={{
            method: "post",
            path: `/api/v1/app/jobs/${payload.job.id}/repair`,
            body: operation === "release_lock" ? { operation, work_unit_id: unit } : { operation },
            confirm: t(`repair_${operation}_confirm`, { unit })
          }}
        >
          {t(`repair_${operation}`, { unit })}
        </CommandButton>
      ))}
    </div>
  )
}

function EvidenceList({ label, values }: { label: string; values: string[] }) {
  return (
    <div>
      <h3 className="text-sm font-semibold text-text-primary">{label}</h3>
      <ul className="mt-1 list-disc space-y-1 pl-5 text-sm text-text-secondary">
        {values.map((value) => (
          <li className="break-words" key={value}>
            {value.replace("\0", " — ")}
          </li>
        ))}
      </ul>
    </div>
  )
}
