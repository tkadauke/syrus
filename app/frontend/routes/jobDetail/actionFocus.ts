import type { JobRun } from "../../api/jobs"
import { actionTarget } from "../../components/goto/actionTarget"

type Workflow = {
  id: number
  steps_truncated?: boolean
  steps: { id: number; runs: Pick<JobRun, "id" | "entity_revision" | "state" | "updated_at">[] }[]
}

// Only the owner's retry action or active work identifies the relevant
// workflow. A page of historical attempts is never a default target.
export function runFocus(
  detail: {
    workflows: Workflow[]
    actions: { retry_failed_step_action?: { workflow_id?: number; step_id?: number } | null }
    active_work?: { workflow_id: number | null } | null
  } | null
) {
  const retry = detail?.actions.retry_failed_step_action
  const workflowId = retry ? retry.workflow_id : detail?.active_work?.workflow_id
  const workflow = detail?.workflows?.find((item) => item.id === workflowId)
  if (!workflow || workflow.steps_truncated) return
  const candidates = workflow.steps
    .flatMap((step) => (retry && step.id !== retry.step_id ? [] : step.runs))
    .filter((run) => run.state === (retry ? "failed" : "running"))
  return candidates.length === 1 ? actionTarget("run", candidates[0]) : undefined
}
