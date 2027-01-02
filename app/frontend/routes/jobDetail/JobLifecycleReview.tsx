import { useQuery } from "@tanstack/react-query"
import { useRef, useState } from "react"
import { useLocation, useNavigate } from "react-router-dom"
import { useActionPublisher } from "../../actions/ActionScope"
import { getJson } from "../../api/client"
import type { JobDetailPayload } from "../../api/jobs"
import { Button } from "../../components/Button"
import { Modal } from "../../components/Modal"
import { Select } from "../../components/Select"
import { useT } from "../../hooks/useT"
import { errorMessage } from "../../lib/errorMessage"
import type { JobCommand } from "./command"
import { jobSlug } from "./formatting"
import { headerActions, PlacementConfirmationModal, PlacementOverrideModal, RetryFeedbackDialog } from "./JobHeader"
import { isLifecycleKey, type LifecycleKey } from "./lifecycleCommands"
import { retryGuidanceConfig } from "./retryGuidance"

type Props = {
  payload: JobDetailPayload
  command: JobCommand
  withPreviewStop: (proceed: () => void) => void
}
type Option = { value: string; label?: string; unit?: number; workflow_id?: number; requires_note?: boolean }
type ReviewProps = Props & { action: LifecycleKey; account: string; revision: string; close: () => void }

export function JobLifecycleReview(props: Props) {
  const { job } = props.payload
  const location = useLocation()
  const navigate = useNavigate()
  useActionPublisher(job.entity_revision == null ? {} : { current: { type: "job", id: String(job.id), revision: String(job.entity_revision) } })
  const params = new URLSearchParams(location.search)
  const action = params.get("job_action") ?? ""
  if (!isLifecycleKey(action)) return null
  const account = params.get("action_account") ?? ""
  const revision = params.get("expected_revision") ?? ""
  function close() {
    for (const name of ["job_action", "action_account", "expected_revision"]) params.delete(name)
    navigate({ pathname: location.pathname, search: params.toString(), hash: location.hash }, { replace: true })
  }
  return <Review key={location.key} {...props} action={action} account={account} revision={revision} close={close} />
}

function Review({ payload, command, action, account, revision, close, withPreviewStop }: ReviewProps) {
  const { job } = payload
  const { t } = useT("jobs")
  const [selection, setSelection] = useState("")
  const [feedback, setFeedback] = useState("")
  const back = useRef<HTMLButtonElement>(null)
  const label = t(`lifecycle.labels.${action}`)
  const target = [jobSlug(job.id), job.issue_title].filter(Boolean).join(" · ")
  const base = `/api/v1/app/jobs/${job.id}`
  const guard = { expected_revision: revision, action_account: account }
  const query = new URLSearchParams(guard)
  const review = useQuery({
    queryKey: ["jobs", String(job.id), "action_review", action, revision, account],
    queryFn: ({ signal }) => getJson<{ options: Option[] }>(`${base}/action_review?${query}&command=${action}`, { signal }),
    retry: false,
    gcTime: 0,
    refetchOnWindowFocus: false
  })
  const stale = revision !== String(job.entity_revision)
  const ready = !stale && review.isSuccess
  const path = `${base}/${action}`
  const options = review.data?.options ?? []
  const selected = options.find((option) => option.value === selection)
  const missingNote = selected?.requires_note === true && !feedback.trim()
  const picker = ["close", "repair", "dismiss_workflow", "open_in_local_mode", "file_question_fix"].includes(action)
  const reset = action === "reset" ? headerActions(payload, t).find((item) => item.key === "reset_job") : undefined
  const placement = action === "accept_triage" && job.triaging_reason === "placement_confirmation"
  const unavailable =
    stale ||
    (action === "reset" && !reset) ||
    (placement && !job.placement_recommendation) ||
    (action === "override_planned_execution" && !job.planned_execution_override) ||
    (ready && picker && !options.length)

  if (ready && action === "override_planned_execution" && job.planned_execution_override) {
    return <PlacementOverrideModal command={command} job={job} onClose={close} path={`${path}?${query}`} />
  }
  if (ready && placement && job.placement_recommendation) {
    return <PlacementConfirmationModal command={command} onClose={close} path={`${path}?${query}`} recommendation={job.placement_recommendation} />
  }
  if (ready && (action === "run_again" || action === "retry_implementation")) {
    const guidance = retryGuidanceConfig(payload, t)
    return (
      <RetryFeedbackDialog
        command={command}
        payload={payload}
        onClose={close}
        input={{ method: "post", path, body: guard }}
        initialFeedback={guidance.initialFeedback}
        required={guidance.required}
        submitLabel={label}
        description={`${target} · ${t(`lifecycle.effects.${action}`)}`}
      />
    )
  }

  const existing = {
    reject_triage: "confirm_reject_triage",
    unapprove: "confirm_unapprove",
    stop_landing: "confirm_stop_landing",
    close_investigation: "confirm_close_investigation",
    file_question_fix: "question_file_fix_consequence",
    pause: "repair_hold_confirm",
    cancel: job.state === "backlog" ? "confirm_remove_from_backlog" : "repair_abandon_confirm"
  }
  function consequence() {
    if (reset) return reset.input.confirm
    if (action === "repair") return selected ? t(`repair_${selected.value}_confirm`, { unit: selected.unit }) : null
    if (action === "cancel_local_mode" && job.pr_number) return t("confirm_cancel_local_mode")
    return t(Object.hasOwn(existing, action) ? existing[action as keyof typeof existing] : `lifecycle.effects.${action}`)
  }

  function submit() {
    if (!ready || unavailable || command.isPending || missingNote || (picker && !selected)) return
    const body = {
      ...guard,
      ...(action === "close" && { closure_reason: selection, note: feedback.trim() }),
      ...(action === "repair" && { operation: selected?.value, work_unit_id: selected?.unit }),
      ...(action === "file_question_fix" && { question_ids: selection, workflow_id: selected?.workflow_id }),
      ...(action === "open_in_local_mode" && { chat_id: selection }),
      ...(action === "open_in_coding_mode" && { feedback: feedback.trim() })
    }
    const endpoint = action === "dismiss_workflow" ? `${base}/workflows/${encodeURIComponent(selection)}/dismiss` : path
    close()
    const proceed = () => command.mutate({ method: "post", path: endpoint, body })
    if (action === "approve" || action === "open_in_coding_mode") withPreviewStop(proceed)
    else proceed()
  }

  return (
    <Modal
      open
      label={label}
      onClose={close}
      initialFocusRef={back}
      className="max-h-[90vh] w-full max-w-2xl overflow-y-auto rounded-[var(--radius-panel)] bg-surface shadow-xl"
    >
      <div className="border-b border-border px-6 py-4 text-sm text-text-secondary">
        {t("column_job")} · {jobSlug(job.id)}
      </div>
      <div className="space-y-4 p-6">
        <h2 className="text-xl font-semibold text-text-primary">{label}</h2>
        <p className="break-words text-sm text-text-secondary">{target}</p>
        {review.isError || unavailable ? (
          <p role="alert">{errorMessage(review.error, t("lifecycle.unavailable"))}</p>
        ) : !ready ? (
          <p>{t("loading")}</p>
        ) : (
          <>
            {picker ? (
              <Select aria-label={label} value={selection} onChange={(event) => setSelection(event.target.value)}>
                <option value="">{t("lifecycle.choose")}</option>
                {options.map((option) => (
                  <option key={option.value} value={option.value}>
                    {action === "close" ? t(`lifecycle.reasons.${option.value}`) : (option.label ?? t(`repair_${option.value}`, { unit: option.unit }))}
                  </option>
                ))}
              </Select>
            ) : null}
            <p className="whitespace-pre-line text-sm text-text-primary">{consequence()}</p>
            {action === "close" && selected ? (
              <label className="block text-sm text-text-primary">
                {t(selected.requires_note ? "lifecycle.note_required" : "lifecycle.note_optional")}
                <textarea
                  className="mt-2 w-full rounded border border-border bg-surface p-3"
                  maxLength={1000}
                  required={selected.requires_note}
                  value={feedback}
                  onChange={(event) => setFeedback(event.target.value)}
                />
              </label>
            ) : null}
            {action === "open_in_coding_mode" ? (
              <textarea
                className="w-full rounded border border-border bg-surface p-3"
                aria-label={t("lifecycle.feedback")}
                placeholder={t("lifecycle.feedback")}
                value={feedback}
                onChange={(event) => setFeedback(event.target.value)}
              />
            ) : null}
          </>
        )}
        <div className="flex flex-wrap justify-end gap-2">
          <Button ref={back} variant="secondary" onClick={close}>
            {t("lifecycle.back")}
          </Button>
          {ready && !unavailable ? (
            <Button disabled={command.isPending || missingNote || (picker && !selected)} variant="primary" onClick={submit}>
              {label}
            </Button>
          ) : null}
        </div>
      </div>
    </Modal>
  )
}
