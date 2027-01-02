import { postJson } from "../../api/client"
import { fetchWorkflowOutcomeOverrideCandidates } from "../../api/jobs"
import { fetchReviewDiffSettings } from "../../api/reviewDiffSettings"
import { OverrideForm } from "../../routes/jobDetail/OutcomeOverrideAction"
import { ReviewDiffSettingsModal } from "../../routes/jobDetail/ReviewDiffSettingsModal"
import { copy, type ReviewKey } from "../providers/review"
import type { Invocation, Result } from "../types"
import { download, readArtifact, type Artifact } from "./artifacts"
import { dialog, ReviewDialog, type Panel } from "./dialog"

type Details = {
  job_id: number
  label: string
  head?: string
  pr_url?: string
  branch?: string
  checks?: string[]
  consequence?: string
  guidance?: boolean
  fingerprints?: string[]
  remote?: string
  blocker_key?: string
  graders?: string[]
  batch?: string
  comments?: number[]
  workflow_id?: number
  run_id: number
  step_id?: number
  artifacts: Artifact[]
  explanation?: string
  comment_id?: number
  body?: string
}

async function resolve(key: ReviewKey, { context, targets: [target], signal }: Invocation) {
  const identity = { type: target.type, id: target.id, revision: target.revision }
  const details = await postJson<Details>("/api/v1/app/review_actions/target", { account: context.account, command: key, target: identity }, signal)
  signal.throwIfAborted()
  const base = "/api/v1/app/jobs/" + details.job_id
  const workflow = "workflows/" + details.workflow_id + "/"
  const description = [
    details.label,
    details.workflow_id && "WF-" + details.workflow_id,
    details.head,
    details.branch,
    details.checks?.join(", "),
    key === "retry_step" && details.consequence,
    details.body,
    details.comments?.map((id) => "#" + id).join(", "),
    details.graders?.join(", "),
    details.remote,
    details.blocker_key
  ]
    .filter(Boolean)
    .join("\n")
  const show = (options: Partial<Panel> = {}) =>
    dialog(signal, (finish) => <ReviewDialog finish={finish} panel={{ title: copy(key), description, ...options }} />)
  async function write(path: string, fields = {}): Promise<Result> {
    signal.throwIfAborted()
    const result = await postJson<{ message?: string }>(
      base + "/" + path,
      {
        ...fields,
        review_action: { ...identity, account: context.account }
      },
      signal
    )
    return { status: "completed", message: result.message || copy("done"), invalidate: ["jobs"] }
  }
  return { details, workflow, description, show, write }
}

const cancelled = { status: "cancelled" } as const

export async function protectedAction(key: ReviewKey, request: Invocation) {
  const { details, workflow, show, write, description } = await resolve(key, request)
  const handoff = { status: "handoff", invalidate: ["jobs", "workflow-outcome-overrides"] } as const
  if (key === "override_outcome") {
    const result = await fetchWorkflowOutcomeOverrideCandidates(details.job_id)
    const candidates = result.candidates.filter(
      (item) =>
        details.fingerprints?.includes(item.fingerprint_digest) &&
        item.step_id === details.step_id &&
        item.workflow_id === details.workflow_id &&
        item.technically_overridable &&
        item.policy !== "deny"
    )
    if (!candidates.length) throw new Error(copy("changed"))
    await show({
      readOnly: true,
      content: candidates.map((candidate) => (
        <OverrideForm
          key={candidate.fingerprint_digest}
          jobId={details.job_id}
          candidate={candidate}
          submit={(reason) => write("workflow_outcome_overrides", { fingerprint_digest: candidate.fingerprint_digest, reason })}
        />
      ))
    })
    return handoff
  }
  const landing = key === "override_landing_blocker"
  if (!landing && key !== "force_push_branch" && key !== "discard_branch_output") throw new TypeError()
  const reason = await show({ description: description + "\n\n" + copy(key + "_warning"), danger: true, field: landing ? copy("reason") : undefined })
  if (reason === undefined) return cancelled
  const result = landing ? await write(key, { reason, blocker_key: details.blocker_key }) : await write(workflow + key)
  return { ...handoff, message: result.message }
}

export async function execute(key: ReviewKey, request: Invocation): Promise<Result> {
  const { details, workflow, show, write, description } = await resolve(key, request)
  const { signal } = request
  const run = details.run_id
  const artifact = (name: Artifact) => readArtifact(details.job_id, run, name, signal)
  async function clipboard(text?: string): Promise<Result> {
    signal.throwIfAborted()
    if (!text) throw new Error(copy("changed"))
    await navigator.clipboard.writeText(text)
    return { status: "completed", message: copy("copied") }
  }
  const confirm = async (path: string, fields = {}) => {
    const result = await show({ description: description + "\n\n" + copy(key + "_warning") })
    return result === undefined ? cancelled : write(path, fields)
  }
  const feedback = "pending_feedback/" + details.comment_id + "/"
  const handlers: Partial<Record<ReviewKey, () => Promise<Result>>> = {
    poll_feedback: () => write("poll_feedback"),
    check_mergeability: () => write("check_mergeability"),
    recheck_pr_checks: () => write("recheck_pr_checks"),
    rebase: () => confirm("rebase"),
    retry_pr_ingestion: () => confirm("retry_pr_ingestion"),
    rerun_graders: async () => {
      if (!details.batch || !details.graders?.length) throw new Error(copy("changed"))
      const accepted = await show({ acknowledgement: copy("rerun_graders_warning") })
      return accepted === undefined ? cancelled : write(workflow + "retry_step", { mode: "rerun_graders", batch: details.batch })
    },
    push_commits: () => confirm(workflow + "push_commits"),
    copy_pr_link: () => clipboard(details.pr_url),
    edit_diff_preferences: async () => {
      const settings = await fetchReviewDiffSettings()
      await dialog(signal, (finish) => <ReviewDiffSettingsModal initialSettings={settings.review_diff_settings} onClose={() => finish()} />)
      return { status: "handoff", invalidate: ["review_diff_settings"] }
    },
    stop_run: () => write("runs/" + run + "/stop"),
    resume: () => confirm("resume", { source_run_id: run }),
    retry_step: async () => {
      const guidance = await show({ description: description + "\n\n" + copy("retry_step_warning"), field: details.guidance ? copy("guidance") : undefined })
      return guidance === undefined ? cancelled : write(workflow + "retry_step", guidance ? { retry_context: guidance } : {})
    },
    diagnose: () => confirm("runs/" + run + "/diagnose"),
    copy_transcript: async () => clipboard(await artifact("transcript")),
    copy_run_identifier: () => clipboard("RUN-" + run),
    download_artifact: async () => {
      const choice = await show({ choices: details.artifacts })
      const name = details.artifacts.find((item) => item === choice)
      if (!name) return cancelled
      download(run, name, await artifact(name))
      return { status: "completed" }
    },
    explain_failure: async () => {
      await show({ readOnly: true, description: description + "\n\n" + details.explanation })
      return { status: "handoff" }
    },
    apply: () => confirm(feedback + "apply"),
    ignore: () => confirm(feedback + "ignore"),
    replace: async () => {
      const body = await show({ field: copy("replacement"), text: details.body })
      return body ? write(feedback + "replace", { body }) : cancelled
    },
    retry: () => confirm(feedback + "retry")
  }
  const handle = handlers[key]
  if (!handle) throw new TypeError()
  return handle()
}
