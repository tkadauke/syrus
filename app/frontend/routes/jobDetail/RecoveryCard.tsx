import { useState } from "react"
import { Button } from "../../components/Button"
import { Section } from "../../components/ui"
import { useT } from "../../hooks/useT"
import type { JobDetailPayload, JobRecoveryDecision } from "../../api/jobs"
import { useJobCommand } from "./command"
import { RetryFeedbackDialog } from "./JobHeader"

const ACTION_KEYS: Record<JobRecoveryDecision["recommended_action"], string> = {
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
export function RecoveryCard({ command, payload }: { command: ReturnType<typeof useJobCommand>; payload: JobDetailPayload }) {
  const { t } = useT("jobs")
  const [dialogOpen, setDialogOpen] = useState(false)
  const decision = payload.actions.recovery_decision
  if (!decision || !["failed", "blocked", "cancelled"].includes(payload.job.state)) return null
  const action =
    payload.actions.recovery_action ||
    (decision.mode === "failed_step"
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
  const nonActionable = ["operator_only", "wait"].includes(decision.recommended_action)
  const required = decision.guidance === "required"
  const prefill = [
    decision.guidance && decision.guidance !== "required" && decision.guidance !== "optional" ? decision.guidance : null,
    failures.length ? t("recovery_guidance_failures", { failures: failures.join(", ") }) : null
  ]
    .filter(Boolean)
    .join("\n\n")
  const actionLabel = t(ACTION_KEYS[decision.recommended_action])
  const blocker = decision.mode === "failed_step" ? payload.actions.retry_failed_step_blocker : null

  return (
    <Section.Root className="border-l-4 border-l-warning-border" data-testid="job-recovery-card">
      <div className="flex flex-col gap-4">
        <div>
          <p className="text-xs font-semibold uppercase tracking-wide text-warning-text">{t("recovery_eyebrow")}</p>
          <h2 className="mt-1 text-lg font-semibold text-text-primary">{decision.headline || t(`recovery_title_${decision.kind}`)}</h2>
          <p className="mt-2 text-sm text-text-secondary">{decision.explanation}</p>
        </div>
        {failures.length ? <EvidenceList label={t("recovery_measured_failures")} values={failures} /> : null}
        {inconclusive.length ? <EvidenceList label={t("recovery_excluded_failures")} values={inconclusive} /> : null}
        <div>
          <h3 className="text-sm font-semibold text-text-primary">{t("recovery_attempt_timeline")}</h3>
          <ol className="mt-2 space-y-2 border-l border-border pl-4 text-sm">
            <li className="text-text-secondary">{t("recovery_original_execution", { workflow: decision.evidence.source_workflow_id ?? "—" })}</li>
            {timeline.map((item) => (
              <li key={item.id}>
                <span className="font-medium text-text-primary">{item.action.replaceAll("_", " ")}</span>
                <span className="text-text-secondary">
                  {" "}
                  · {item.actor} · {item.origin.replaceAll("_", " ")}
                </span>
                {item.resulting_revision ? <code className="ml-2 text-xs">{item.resulting_revision.slice(0, 8)}</code> : null}
                {item.reason || item.guidance ? <p className="mt-0.5 text-xs text-text-muted">{item.reason || item.guidance}</p> : null}
              </li>
            ))}
            <li className="font-medium text-text-primary">
              {t("recovery_terminal_decision", { decision: decision.headline || t(`recovery_title_${decision.kind}`) })}
            </li>
          </ol>
        </div>
        <div className="flex flex-col gap-2 border-t border-border pt-3 sm:flex-row sm:items-center sm:justify-between">
          <p className="text-sm font-medium text-text-primary">{t("recovery_next_step", { action: actionLabel })}</p>
          {nonActionable ? (
            <span className="text-sm font-medium text-text-secondary">{actionLabel}</span>
          ) : (
            <Button disabled={!action || command.isPending} onClick={() => setDialogOpen(true)} variant="primary">
              {actionLabel}
            </Button>
          )}
        </div>
        {blocker && payload.actions.can_write ? (
          <p className="text-xs text-text-muted">{blocker.message}</p>
        ) : !action ? (
          <p className="text-xs text-text-muted">{t(payload.actions.can_write ? "recovery_action_unavailable" : "recovery_action_permission_disabled")}</p>
        ) : null}
        <details className="text-xs text-text-muted">
          <summary className="cursor-pointer">{t("recovery_execution_details")}</summary>
          <div className="mt-2 space-y-1">
            {decision.evidence.source_workflow_id ? <p>{t("recovery_workflow", { workflow: decision.evidence.source_workflow_id })}</p> : null}
            {decision.evidence.source_revision ? <p>{t("recovery_revision", { revision: decision.evidence.source_revision })}</p> : null}
            {decision.evidence.failure_classification ? <p>{decision.evidence.failure_classification}</p> : null}
          </div>
        </details>
      </div>
      {dialogOpen && action ? (
        <RetryFeedbackDialog
          command={command}
          initialFeedback={prefill}
          input={{ method: "post", path: action.path, body: action.body }}
          onClose={() => setDialogOpen(false)}
          payload={payload}
          showProvider={!resumesCapturedSession}
          required={required}
          submitLabel={actionLabel}
        />
      ) : null}
    </Section.Root>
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
