import { recordedState, toolStatus, type ToolStatus, ToolStatusPill, toolStatusLabel } from "../toolWorkStatus"
import { workerCapabilitiesText } from "../../../lib/workerCapabilities"
import i18n from "../../../i18n"
import { isPlainObject, type ToolCardContext, type ToolCardExample, type ToolCardRenderer } from "@app/pluginToolCards"
import { MarkdownPreview } from "../toolCardMarkdown"
import { Badge, CardShell, displayValue, EmptyState, EntityReference, Row, SectionLabel, StatePill } from "../toolCardUi"
import { stringFromInput, ToolFailureSummaryCard, toolFailureCollapsedSummary, toolFailureDetected, type ToolFailureConfig } from "../toolFailureSummaryCard"

type Workflow = { id: string; state: string; triggerKind: string | null; summary: string | null }
type Dependency = {
  key: string
  id: string | null
  kind: "job" | "epic" | null
  label: string
  status: ToolStatus | null
  pendingState: string | null
  pending: boolean
  detail: string | null
}
type Stage = { name: string; label: string; reached: boolean }
type Transcript = { head: string; tail: string; truncated: boolean; totalChunks: string | null; sampledChunks: string | null }
type JobCard = {
  id: string
  title: string
  status: ToolStatus
  prNumber: string | null
  repository: string | null
  branch: string | null
  priority: string | null
  provider: string | null
  closureReason: string | null
  landedSha: string | null
  commitsBehind: string | null
  execution: string | null
  goalChatId: string | null
  goalPrompt: string | null
  approvalEvidence: string | null
  invalidationEvidence: string | null
  landingOverride: string | null
  dependencies: Dependency[]
  stages: Stage[]
  latestWorkflow: Workflow | null
  workflows: Workflow[]
  workflowCount: string | null
  transcript: Transcript | null
}

const failureConfig: ToolFailureConfig = {
  title: i18n.t("chat:tool_card_job_read"),
  attempted: (context) => {
    const id = stringFromInput(context, ["job_id"])
    return id ? i18n.t("chat:tool_card_job_attempt", { id }) : i18n.t("chat:tool_card_job_attempt_default")
  },
  retrySafety: "unknown",
  recovery: i18n.t("chat:tool_card_job_recovery")
}

function detail(value: unknown) {
  if (value == null) return null
  if (typeof value === "string") return value
  try {
    return JSON.stringify(value, null, 2)
  } catch {
    return displayValue(value)
  }
}

function executionDetail(value: unknown) {
  if (!isPlainObject(value)) return null
  const parts = [displayValue(value.project), displayValue(value.target_label), workerCapabilitiesText(value.capabilities)].filter(Boolean)
  return parts.length ? parts.join(" · ") : detail(value)
}

function workflow(value: unknown): Workflow | null {
  if (!isPlainObject(value)) return null
  const id = displayValue(value.id)
  const state = displayValue(value.state)
  return id && state ? { id, state, triggerKind: displayValue(value.trigger_kind), summary: displayValue(value.summary) } : null
}

function dependencies(value: unknown): Dependency[] {
  if (!Array.isArray(value)) return []
  return value.flatMap((item, index) => {
    if (!isPlainObject(item)) return []
    const pending = item.pending === true
    const epic = item.epic_id !== undefined
    const id = displayValue(epic ? item.epic_id : item.id)
    const label = pending
      ? displayValue(item.unresolved_ref) || "pending dependency"
      : epic
        ? displayValue(item.display_number) || `EPIC-${id}`
        : id
          ? `JOB-${id}`
          : null
    if (!label) return []
    const mode = displayValue(item.satisfaction_mode)
    const required = displayValue(item.required_deployment_stage_name)
    const latest = isPlainObject(item.latest_deployment_stage)
      ? displayValue(item.latest_deployment_stage.label) || displayValue(item.latest_deployment_stage.name)
      : null
    return [
      {
        key: `${label}-${index}`,
        id,
        kind: pending ? null : epic ? "epic" : "job",
        label,
        status: !pending && recordedState(item) ? toolStatus(epic ? "epic" : "job", item) : null,
        pendingState: pending ? displayValue(item.unresolved_ref_state) : null,
        pending,
        detail: mode === "deployment_stage" ? `stage ${required || "unspecified"}${latest ? ` · latest ${latest}` : ""}` : mode
      }
    ]
  })
}

function stages(value: unknown): Stage[] {
  if (!Array.isArray(value)) return []
  return value.flatMap((item) => {
    if (!isPlainObject(item)) return []
    const name = displayValue(item.name)
    return name ? [{ name, label: displayValue(item.label) || name, reached: item.reached === true }] : []
  })
}

function transcript(value: unknown): Transcript | null {
  if (!isPlainObject(value)) return null
  return {
    head: typeof value.head === "string" ? value.head : "",
    tail: typeof value.tail === "string" ? value.tail : "",
    truncated: value.truncated === true,
    totalChunks: displayValue(value.total_chunks),
    sampledChunks: displayValue(value.sampled_chunks)
  }
}

function parseJob(context: ToolCardContext): JobCard | null {
  const parsed = context.parsedResult
  if (!isPlainObject(parsed) || !isPlainObject(parsed.job)) return null
  const job = parsed.job
  const id = displayValue(job.id)
  const state = recordedState(job)
  if (!id || !state) return null
  const status = toolStatus("job", job)
  const provenance = isPlainObject(job.goal_provenance) ? job.goal_provenance : null
  const prompt = provenance && isPlainObject(provenance.prompt_snapshot) ? provenance.prompt_snapshot : null
  const requestedBy = isPlainObject(job.landing_blocker_override_requested_by) ? job.landing_blocker_override_requested_by : null
  const override = [
    displayValue(job.landing_blocker_override_requested_at),
    requestedBy && (displayValue(requestedBy.display_name) || displayValue(requestedBy.email_address))
  ].filter(Boolean)
  return {
    id,
    status,
    title: displayValue(job.issue_title) || `JOB-${id}`,
    prNumber: displayValue(job.pr_number),
    repository: displayValue(job.repository_slug),
    branch: displayValue(job.branch_name),
    priority: displayValue(job.priority),
    provider: displayValue(job.agent_provider),
    closureReason: status.key === "restricted" ? null : displayValue(job.closure_reason),
    landedSha: displayValue(job.landed_sha),
    commitsBehind: displayValue(job.commits_behind_base),
    execution: executionDetail(job.planned_execution),
    goalChatId: provenance ? displayValue(provenance.chat_goal_id) : null,
    goalPrompt: prompt ? displayValue(prompt.prompt) : null,
    approvalEvidence: detail(job.approval_evidence),
    invalidationEvidence: detail(job.invalidation_evidence),
    landingOverride: override.length ? override.join(" · ") : null,
    dependencies: dependencies(job.dependencies),
    stages: stages(job.deployment_stages),
    latestWorkflow: workflow(parsed.latest_workflow),
    workflows: Array.isArray(parsed.workflows_index) ? parsed.workflows_index.flatMap((item) => workflow(item) || []) : [],
    workflowCount: displayValue(parsed.workflow_count),
    transcript: transcript(parsed.transcript)
  }
}

function collapsedSummary(context: ToolCardContext) {
  const failure = toolFailureCollapsedSummary(context, failureConfig)
  if (failure) return failure
  const job = parseJob(context)
  if (job) return `JOB-${job.id} (${toolStatusLabel(job.status)})`
  const requested = stringFromInput(context, ["job_id"])
  return context.parsedResult == null && !context.resultBody
    ? i18n.t("chat:tool_card_job_reading", { job: requested ? `JOB-${requested}` : i18n.t("chat:tool_card_job") })
    : null
}

function WorkflowSummary({ jobId, item, title }: { jobId: string; item: Workflow; title: string }) {
  return (
    <div className="min-w-0">
      <SectionLabel>{title}</SectionLabel>
      <div className="mt-1 flex flex-wrap items-center gap-2">
        <EntityReference id={item.id} jobId={jobId} kind="workflow" />
        <StatePill state={item.state} />
        {item.triggerKind ? <Badge>{i18n.t(`chat:tool_card_trigger_${item.triggerKind}`, { defaultValue: item.triggerKind })}</Badge> : null}
      </div>
      {item.summary ? <MarkdownPreview maxLines={4} modalLabel={i18n.t("chat:tool_card_workflow_summary", { id: item.id })} text={item.summary} /> : null}
    </div>
  )
}

function renderExpanded(context: ToolCardContext) {
  if (toolFailureDetected(context)) return <ToolFailureSummaryCard config={failureConfig} context={context} />
  const job = parseJob(context)
  if (!job) return context.parsedResult == null && !context.resultBody ? <EmptyState>{i18n.t("chat:tool_card_job_waiting")}</EmptyState> : null
  const repoUrl = job.repository ? `https://github.com/${job.repository.split("/").map(encodeURIComponent).join("/")}` : null
  const prUrl = job.prNumber && repoUrl ? `${repoUrl}/pull/${encodeURIComponent(job.prNumber)}` : null
  const transcriptText = job.transcript ? [job.transcript.head, job.transcript.tail].filter(Boolean).join(job.transcript.truncated ? "\n\n…\n\n" : "") : ""
  return (
    <CardShell>
      <div className="flex flex-wrap items-center gap-2">
        <EntityReference id={job.id} kind="job" />
        <ToolStatusPill status={job.status} />
        {job.priority ? (
          <Badge>{i18n.t("chat:tool_card_priority", { priority: i18n.t(`chat:tool_card_priority_${job.priority}`, { defaultValue: job.priority }) })}</Badge>
        ) : null}
        {job.provider ? <Badge>{job.provider}</Badge> : null}
      </div>
      <div className="break-words text-sm font-medium text-text-primary">{job.title}</div>
      <dl className="grid gap-2 sm:grid-cols-2 lg:grid-cols-3">
        {job.repository ? (
          <div>
            <SectionLabel>{i18n.t("chat:tool_card_repository")}</SectionLabel>
            <EntityReference href={repoUrl} kind="repository" repositorySlug={job.repository} />
          </div>
        ) : null}
        {job.prNumber ? (
          <div>
            <SectionLabel>PR</SectionLabel>
            <EntityReference id={job.prNumber} kind="pull_request" prUrl={prUrl} />
          </div>
        ) : null}
        {job.branch ? <Row label={i18n.t("chat:tool_card_branch")} value={job.branch} wrap /> : null}
        {job.closureReason ? <Row label={i18n.t("chat:tool_card_closure_reason")} value={job.closureReason} /> : null}
        {job.landedSha ? <Row label={i18n.t("chat:tool_card_landed_sha")} value={job.landedSha} wrap /> : null}
        {job.commitsBehind ? <Row label={i18n.t("chat:tool_card_commits_behind")} value={job.commitsBehind} /> : null}
        {job.execution ? <Row label={i18n.t("chat:tool_card_planned_execution")} value={job.execution} /> : null}
        {job.goalChatId ? (
          <div>
            <SectionLabel>{i18n.t("chat:tool_card_goal_provenance")}</SectionLabel>
            <EntityReference id={job.goalChatId} kind="chat" />
          </div>
        ) : null}
      </dl>
      {job.goalPrompt ? <MarkdownPreview maxLines={3} text={job.goalPrompt} title={i18n.t("chat:tool_card_goal_prompt")} /> : null}
      {job.latestWorkflow ? (
        <WorkflowSummary jobId={job.id} item={job.latestWorkflow} title={i18n.t("chat:tool_card_latest_workflow")} />
      ) : (
        <EmptyState>{i18n.t("chat:tool_card_no_workflows")}</EmptyState>
      )}
      {job.workflows.length ? (
        <div>
          <SectionLabel>{i18n.t("chat:tool_card_workflow_history_count", { count: Number(job.workflowCount || job.workflows.length) })}</SectionLabel>
          <div className="mt-1 space-y-2">
            {job.workflows.map((item) => (
              <WorkflowSummary jobId={job.id} item={item} key={item.id} title={i18n.t("chat:tool_card_workflow_id", { id: item.id })} />
            ))}
          </div>
        </div>
      ) : null}
      {job.transcript ? (
        <div>
          <MarkdownPreview
            maxLines={6}
            modalLabel={i18n.t("chat:tool_card_workflow_transcript")}
            text={transcriptText}
            title={i18n.t("chat:tool_card_transcript")}
          />
          {job.transcript.totalChunks ? (
            <div className="mt-1 text-2xs text-text-muted">
              {i18n.t(job.transcript.truncated ? "chat:tool_card_chunks_shown_truncated" : "chat:tool_card_chunks_shown", {
                shown: job.transcript.sampledChunks || job.transcript.totalChunks,
                total: job.transcript.totalChunks
              })}
            </div>
          ) : null}
        </div>
      ) : null}
      {job.dependencies.length ? (
        <div>
          <SectionLabel>{i18n.t("chat:tool_card_dependencies")}</SectionLabel>
          <div className="mt-1 flex flex-wrap gap-1">
            {job.dependencies.map((dependency) => (
              <span
                className={`inline-flex max-w-full flex-wrap items-center gap-1 rounded-full px-2 py-0.5 text-2xs ${dependency.pending ? "bg-warning-surface text-warning-text" : "bg-surface text-text-secondary"}`}
                key={dependency.key}
              >
                {dependency.kind ? (
                  <EntityReference id={dependency.id} kind={dependency.kind} label={dependency.label} slug={dependency.label} />
                ) : (
                  dependency.label
                )}
                {dependency.status && <ToolStatusPill status={dependency.status} />}
                {dependency.pendingState ? ` · ${dependency.pendingState}` : ""}
                {dependency.detail ? ` · ${dependency.detail}` : ""}
              </span>
            ))}
          </div>
        </div>
      ) : null}
      {job.stages.length ? (
        <div>
          <SectionLabel>{i18n.t("chat:tool_card_deployment_stage")}</SectionLabel>
          <div className="mt-1 flex flex-wrap items-center gap-1">
            {job.stages.map((stage, index) => (
              <span className="flex items-center gap-1" key={stage.name}>
                <span
                  className={`rounded-full px-2 py-0.5 text-2xs ${stage.reached ? "bg-emerald-100 text-emerald-700 dark:bg-emerald-950/40 dark:text-emerald-200" : "bg-gray-100 text-gray-500 dark:bg-gray-800 dark:text-gray-400"}`}
                >
                  {stage.label}
                </span>
                {index < job.stages.length - 1 ? <span aria-hidden>→</span> : null}
              </span>
            ))}
          </div>
        </div>
      ) : null}
      {job.approvalEvidence ? <Row label={i18n.t("chat:tool_card_approval_evidence")} value={job.approvalEvidence} /> : null}
      {job.invalidationEvidence ? <Row label={i18n.t("chat:tool_card_invalidation_evidence")} value={job.invalidationEvidence} /> : null}
      {job.landingOverride ? <Row label={i18n.t("chat:tool_card_landing_override")} value={job.landingOverride} /> : null}
    </CardShell>
  )
}

const readJobToolCard: ToolCardRenderer = { toolName: "read_job", collapsedSummary, renderExpanded }
export default readJobToolCard

export const examples: ToolCardExample[] = [
  {
    id: "complete_job",
    label: i18n.t("chat:tool_card_job_example_details"),
    input: { job_id: 71 },
    parsedResult: {
      job: {
        id: 71,
        issue_title: "Improve Job details",
        state: "closed",
        repository_slug: "tkadauke/syrus",
        pr_number: 407,
        branch_name: "syrus/issue-71-with-a-long-responsive-branch-name",
        priority: "medium",
        agent_provider: "codex",
        closure_reason: "implemented",
        landed_sha: "abc123def456",
        commits_behind_base: 2,
        planned_execution: { project: "repo", target_label: "//:test", capabilities: { os: ["linux"] } },
        goal_provenance: {
          chat_goal_id: 12,
          prompt_snapshot: { prompt: "Ship the **complete** tool card with enough detail to review the responsive layout." }
        },
        approval_evidence: { rule: "if_graders_pass" },
        invalidation_evidence: ["classification reviewed"],
        landing_blocker_override_requested_at: "2026-08-10T09:00:00Z",
        landing_blocker_override_requested_by: { display_name: "Operator" }
      },
      workflow_count: 2,
      latest_workflow: {
        id: 91,
        state: "succeeded",
        trigger_kind: "initial",
        summary: "Implemented **all requested details** and verified the responsive card. ".repeat(12)
      },
      workflows_index: [
        { id: 91, state: "succeeded", trigger_kind: "initial", summary: "Current attempt completed with all checks passing." },
        { id: 90, state: "failed", trigger_kind: "retry", summary: "Earlier attempt exposed the missing catalog fixture." }
      ],
      transcript: {
        head: "Starting focused implementation.\n\nValidated the **real payload** shape. ".repeat(12),
        tail: "Focused tests and type-check completed successfully.",
        truncated: true,
        total_chunks: 42,
        sampled_chunks: 40
      }
    }
  },
  {
    id: "not_found",
    label: i18n.t("chat:tool_card_job_example_not_found"),
    input: { job_id: 999999 },
    resultError: true,
    parsedResult: { error: "Job not found" }
  },
  {
    id: "missing_input",
    label: i18n.t("chat:tool_card_job_example_loading"),
    input: {},
    resultBody: "",
    parsedResult: null
  }
]
