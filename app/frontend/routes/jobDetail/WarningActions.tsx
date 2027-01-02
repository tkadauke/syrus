import { useState } from "react"
import type { WorkflowWarning } from "../../api/jobs"
import { Button } from "../../components/Button"
import { Modal } from "../../components/Modal"
import { useT } from "../../hooks/useT"
import type { JobCommand } from "./command"
import { useJobActions, type Operation } from "./jobActions"

export function WarningActions({ jobId, command, warning }: { jobId: number; command: JobCommand; warning?: WorkflowWarning }) {
  const { t } = useT("jobs")
  const [review, setReview] = useState<{ id: string; title: string; revision?: string } | null>(null)
  const active = !warning || (warning.state === "pending" && !warning.created_job_id)
  const recovery = warning?.kind === "post_implementation_review_failed"
  const path = (id: string, action: string) => `/api/v1/app/jobs/${jobId}/workflow_warnings/${id}/${action}`
  function operation(action: string, protectedReview = false): Operation {
    return {
      explicit: !warning,
      disabled: command.isPending ? t("workspaceActions.busy") : undefined,
      run: async (prompt, { targets }) => {
        const target = targets[0]
        const id = warning ? String(warning.id) : target.id
        const revision = warning ? warning.action_revision : target.revision
        if (protectedReview) {
          setReview({ id, title: warning?.title ?? ("label" in target ? String(target.label) : id), revision })
          return
        }
        await command.mutateAsync({
          method: "post",
          path: path(id, action),
          body: { action_revision: revision, from_actions: true, ...(prompt ? { prompt } : {}) }
        })
      }
    }
  }
  useJobActions(
    "workflow",
    jobId,
    active && [warning, command.isPending],
    {
      followUp: (!warning || !!warning.suggested_prompt) && operation("file_job"),
      dismiss: !recovery && operation("dismiss"),
      retryReview: (!warning || recovery) && operation("retry_review"),
      skipReview: (!warning || recovery) && operation("skip_review", true)
    },
    warning?.id
  )
  if (!review || !active || (warning && warning.action_revision !== review.revision)) return null
  return (
    <Modal open label={t("warning_skip_review")} onClose={() => setReview(null)}>
      <h2 className="font-semibold">{review.title}</h2>
      <p className="my-3">{t("workspaceActions.skipPrompt", { id: jobId })}</p>
      <div className="flex gap-2">
        <Button variant="secondary" onClick={() => setReview(null)}>
          {t("workspaceActions.cancel")}
        </Button>
        <Button
          disabled={command.isPending}
          onClick={() => {
            setReview(null)
            command.mutate({ method: "post", path: path(review.id, "skip_review"), body: { action_revision: review.revision, from_actions: true } })
          }}
        >
          {t("warning_skip_review")}
        </Button>
      </div>
    </Modal>
  )
}
