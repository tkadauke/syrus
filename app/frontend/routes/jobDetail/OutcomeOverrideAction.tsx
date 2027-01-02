import { useId, useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { createWorkflowOutcomeOverride, fetchWorkflowOutcomeOverrideCandidates, type WorkflowOutcomeOverrideCandidate } from "../../api/jobs"
import { Button } from "../../components/Button"
import { Modal } from "../../components/Modal"
import { Textarea } from "../../components/Textarea"
import { DescriptionList, Notice } from "../../components/ui"
import { useT } from "../../hooks/useT"
import { errorMessage } from "../../lib/errorMessage"

function useOverrides(jobId: number, enabled = true) {
  return useQuery({
    queryKey: ["workflow-outcome-overrides", jobId],
    queryFn: () => fetchWorkflowOutcomeOverrideCandidates(jobId),
    enabled
  })
}

export function FailedReviewOverrides({ jobId }: { jobId: number }) {
  const { t } = useT("jobs")
  const query = useOverrides(jobId)
  if (query.isError) return <p className="text-sm text-danger-text">{t("review_overrides_load_error")}</p>
  const denials = query.data?.denied_reviews ?? []
  const failedSteps = new Set(denials.map((item) => item.step_id))
  const reviews =
    query.data?.candidates?.filter(
      (item) =>
        ["required_review", "optional_review"].includes(item.gate_kind) ||
        (failedSteps.has(item.step_id) && ["review", "reviewer_infrastructure"].includes(item.gate_kind))
    ) ?? []
  if (!reviews.length && !denials.length) return null

  return (
    <div className="space-y-3 border-t border-border pt-3 text-sm wrap-anywhere">
      <h3 className="font-semibold text-text-primary">{t("review_overrides_title")}</h3>
      {denials.map((item) => (
        <p key={item.step_id}>
          <strong>{item.label}</strong> — {item.message}
        </p>
      ))}
      {reviews.map((candidate) =>
        candidate.policy === "deny" || !candidate.technically_overridable ? (
          <p key={candidate.fingerprint_digest}>
            <strong>{candidate.label}</strong> — {t("outcome_override_denied")}
          </p>
        ) : (
          <OverrideForm key={candidate.fingerprint_digest} candidate={candidate} jobId={jobId} />
        )
      )}
    </div>
  )
}

export function OutcomeOverrideAction({ jobId, stepId }: { jobId: number; stepId: number }) {
  const { t } = useT("jobs")
  const [selectedFingerprint, setSelectedFingerprint] = useState<string | null>(null)
  const query = useOverrides(jobId, stepId > 0)
  const candidates = query.data?.candidates?.filter((item) => item.step_id === stepId) || []
  const candidate = candidates.find((item) => item.fingerprint_digest === selectedFingerprint && item.policy !== "deny")
  if (!candidates.length) return null

  const close = () => setSelectedFingerprint(null)
  return (
    <div className="mt-3">
      <div className="flex flex-wrap gap-2">
        {candidates.map((item) => (
          <Button
            disabled={item.policy === "deny"}
            key={item.fingerprint_digest}
            onClick={() => setSelectedFingerprint(item.fingerprint_digest)}
            variant="secondary"
          >
            {t("outcome_override_action_named", { label: item.label })}
          </Button>
        ))}
      </div>
      {candidates.some((item) => item.policy === "deny") ? <p className="mt-1 text-xs text-danger-text">{t("outcome_override_denied")}</p> : null}
      <Modal label={t("outcome_override_title")} onClose={close} open={Boolean(candidate)}>
        {candidate ? <OverrideForm key={candidate.fingerprint_digest} candidate={candidate} jobId={jobId} onClose={close} /> : null}
      </Modal>
    </div>
  )
}

export function OverrideForm({
  candidate,
  jobId,
  onClose,
  submit
}: {
  candidate: WorkflowOutcomeOverrideCandidate
  jobId: number
  onClose?: () => void
  submit?: (reason: string) => Promise<unknown>
}) {
  const { t } = useT("jobs")
  const id = useId()
  const [reason, setReason] = useState("")
  const client = useQueryClient()
  const mutation = useMutation({
    mutationFn: () => (submit ? submit(reason.trim()) : createWorkflowOutcomeOverride(jobId, candidate.fingerprint_digest, reason.trim())),
    onSuccess: () => {
      onClose?.()
      void client.invalidateQueries({ queryKey: ["jobs", String(jobId)] })
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["workflow-outcome-overrides", jobId] })
  })

  return (
    <div className="space-y-3 text-sm wrap-anywhere">
      {onClose ? <h2 className="text-lg font-semibold text-text-primary">{t("outcome_override_title")}</h2> : null}
      <Notice tone="warning">
        <p className="font-medium">{candidate.label}</p>
        <p>{candidate.consequence}</p>
      </Notice>
      <DescriptionList.Root density="compact">
        {onClose ? <DescriptionList.Item label={t("outcome_override_scope")}>{candidate.gate_kind.replaceAll("_", " ")}</DescriptionList.Item> : null}
        <DescriptionList.Item label={t("outcome_override_revision")}>
          <code>{candidate.candidate_head_sha.slice(0, 12)}</code>
        </DescriptionList.Item>
        <DescriptionList.Item label={t("outcome_override_evidence")}>
          <code>{candidate.evidence_digest.slice(0, 12)}</code>
        </DescriptionList.Item>
      </DescriptionList.Root>
      <label className="block font-medium" htmlFor={id}>
        {t("outcome_override_reason")}
      </label>
      <Textarea id={id} onChange={(event) => setReason(event.target.value)} required value={reason} />
      {mutation.error ? <p className="text-danger-text">{errorMessage(mutation.error, t("outcome_override_error"))}</p> : null}
      <div className="flex justify-end gap-2">
        {onClose ? (
          <Button onClick={onClose} variant="secondary">
            {t("outcome_override_cancel")}
          </Button>
        ) : null}
        <Button disabled={!reason.trim() || mutation.isPending || mutation.isSuccess} onClick={() => mutation.mutate()} variant="danger">
          {mutation.isPending ? t("outcome_override_confirming") : t("outcome_override_confirm")}
        </Button>
      </div>
    </div>
  )
}
