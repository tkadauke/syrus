import { PluginBacklinks } from "../../components/PluginBacklinks"
import { RelativeTimestamp } from "../../components/RelativeTimestamp"
import { useMutation, useQuery } from "@tanstack/react-query"
import type { ReactNode } from "react"
import { useEffect, useRef, useState } from "react"
import { createPortal } from "react-dom"
import { Link, useNavigate } from "react-router-dom"
import { PluginUiSlot, pluginUiSlotComponentFor, type UiSlotPanel } from "../../pluginUiSlots"
import { matchingReviewContribution, renderReviewContribution, type ReviewContribution } from "../../pluginReviewContributions"
import { useT } from "../../hooks/useT"
import { useMediaQuery } from "../../hooks/useMediaQuery"
import { useDismissiblePopup } from "../../lib/useDismissiblePopup"
import { AnsiText } from "../../components/AnsiText"
import { CloseIcon } from "../../components/CloseIcon"
import { StatusPill, TonePill } from "../../components/StatusPill"
import { Markdown } from "../../lib/Markdown"
import { workflowSlug } from "../../lib/slugs"
import { Button, buttonClasses } from "../../components/Button"
import { Modal } from "../../components/Modal"
import { Textarea } from "../../components/Textarea"
import { CodeSurface, DescriptionList, Notice, Section, Surface, surfaceClasses, Text } from "../../components/ui"
import { pluginIconSrc } from "../../lib/pluginIcon"
import { RecoveryCard } from "./RecoveryCard"
import {
  fetchJobGradeLog,
  fetchJobRunArtifacts,
  fetchJobSourceFileContent,
  fetchWorkflowDetail,
  fetchWorkflowOutcomeOverrideCandidates,
  createWorkflowOutcomeOverride,
  type JobAdversarialReviewIteration,
  type JobCoworkerReviewIteration,
  type JobSecurityReviewIteration,
  type JobDetailPayload,
  type JobAffectingWorkflow,
  type JobPrLinkRole,
  type JobRun,
  type JobRunArtifactsPayload,
  type JobStep,
  type JobVisualReviewIteration,
  type JobWorkflow,
  type JobWorkIntent,
  type JobWorkUnit,
  type RunTestFailureSummary,
  type WorkflowWarning
} from "../../api/jobs"
import { errorMessage } from "../../lib/errorMessage"
import { CommandButton, useJobCommand } from "./command"
import {
  booleanValue,
  debugOnlyDetails,
  displayStepItemKey,
  effectiveStepStatus,
  gradeDisplayStatus,
  gradePhases,
  gradeSummaries,
  gradeSummaryCounts,
  graderFanoutSelections,
  humanize,
  humanizeGraderName,
  isActiveState,
  isDiagnosticRelevantRun,
  isDiagnosticRelevantStep,
  isRedundantRunStatus,
  isRedundantRunTiming,
  loopDisplayName,
  loopDisplayStatus,
  loopGradeSummaries,
  loopSoleGradeItem,
  objectDetails,
  prepareFailureDetails,
  prepareFailureStatus,
  softCommandFailures,
  sortedRunsNewestFirst,
  stepAgentic,
  stringify,
  stringValue,
  workflowDetectedPlugins,
  workflowStepItems,
  workflowWarningsForDisplay,
  type DisplayStepItem,
  type GradeStepItem,
  type GradeSummary,
  type LoopStepItem,
  type PrepareFailure
} from "./stepModel"
import { AgentDiff, ActiveRunBanner, PanelMessage, RunTranscriptLogs, SmallPill, TranscriptPagination } from "./components"
import { ProviderFailoverNotice } from "../../components/ProviderAvailabilityWarning"
import { WorkflowReference } from "../../components/WorkflowReference"
import {
  actionMenuClass,
  artifactPanelClass,
  disabledPaginationClass,
  formatCurrency,
  formatDuration,
  paginationLinkClass,
  shortSha,
  withRoutePrefix
} from "./formatting"
import {
  stepArtifactAdversarialReview,
  stepArtifactCoworkerReview,
  stepArtifactSecurityReview,
  stepArtifactTestPlan,
  stepArtifactVisualReview
} from "./stepArtifacts"
import type { BranchDivergence, BranchDivergenceCommitList, BranchDivergenceComparison } from "./branchDivergence"
import { workflowBranchDivergence } from "./branchDivergence"
import { mergeTranscriptLogs } from "./transcript"
import { jobWorkflowDetailQueryKey } from "./queryKeys"

// Workflow / step / run execution-graph rendering extracted from JobDetail.tsx.
//
// The WorkflowsTab entry point and its whole subtree (workflow cards, loop/grade
// groups, step and run rows, and the artifact/grade-log panels). Depends only on
// leaf modules (command spine, step/grade model, format helpers, shared
// micro-components) and shared UI imports, so it carries no circular edge back to
// the route file. Unused header imports were trimmed after the move.

export function WorkflowsTab({
  payload,
  command,
  prefix,
  loading = false,
  error = null
}: {
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  prefix: string
  loading?: boolean
  error?: unknown
}) {
  const { t } = useT("jobs")
  const workUnits = payload.work_units || []
  const externallyOwned = (payload.active_affecting_workflows || []).filter((workflow) => !workflow.directly_owned)
  if (loading) return <PanelMessage>{t("section_workflows_loading")}</PanelMessage>
  if (error) return <PanelMessage tone="error">{errorMessage(error, t("section_workflows_load_error"))}</PanelMessage>
  if (payload.workflows.length === 0 && workUnits.length === 0 && externallyOwned.length === 0 && !payload.current_intent)
    return <PanelMessage>{t("section_no_workflows")}</PanelMessage>

  return (
    <div className="space-y-4">
      <RecoveryCard command={command} payload={payload} />
      <DesiredWorkPanel intent={payload.current_intent || null} />
      <WorkUnitsPanel command={command} payload={payload} prefix={prefix} units={workUnits} />
      <AffectingWorkflowsPanel prefix={prefix} workflows={externallyOwned} />
      <WorkflowsPagination payload={payload} prefix={prefix} />
      {payload.workflows.map((workflow, index) => (
        <WorkflowCard
          command={command}
          defaultOpen={payload.workflows_pagination.page === 1 && index === 0}
          key={workflow.id}
          payload={payload}
          prefix={prefix}
          workflow={workflow}
        />
      ))}
      <WorkflowsPagination payload={payload} prefix={prefix} />
    </div>
  )
}

export function AffectingWorkflowsPanel({ workflows, prefix, summary = false }: { workflows: JobAffectingWorkflow[]; prefix: string; summary?: boolean }) {
  const { t } = useT("jobs")
  if (workflows.length === 0) return null

  return (
    <Section.Root padding="none" data-testid={summary ? "summary-affecting-workflows" : "affecting-workflows"}>
      <div className="border-b border-border px-4 py-3">
        <Text as="h3" variant="heading-sm">
          {t("affecting_workflows_title")}
        </Text>
        <Text className="mt-1" variant="muted">
          {t("affecting_workflows_description")}
        </Text>
      </div>
      <div className="divide-y divide-border">
        {workflows.map((item) => (
          <div className="min-w-0 px-4 py-3" key={item.workflow_id}>
            <div className="flex flex-wrap items-start justify-between gap-2">
              <div className="min-w-0">
                <div className="flex flex-wrap items-center gap-2">
                  <Link className="font-mono font-semibold text-brand hover:underline" to={withRoutePrefix(item.workflow_path, prefix)}>
                    {item.workflow_slug}
                  </Link>
                  <StatusPill state={item.workflow_state} />
                  <SmallPill>{item.workflow_label}</SmallPill>
                </div>
                <p className="mt-1 text-sm text-text-secondary">{item.progress_label}</p>
                {item.blocked_label ? <p className="mt-1 text-sm text-danger">{t("affecting_workflows_blocked", { reason: item.blocked_label })}</p> : null}
              </div>
              {item.responsible_for_summary_state ? (
                <TonePill active tone="blue">
                  {t("affecting_workflows_drives_state")}
                </TonePill>
              ) : null}
            </div>
            <div className="mt-2 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-text-muted">
              <span>{item.scope.label}</span>
              {!item.directly_owned ? (
                <span>{t("affecting_workflows_external_owner", { owner: item.scope.label || item.owning_job.slug })}</span>
              ) : (
                <span>{t("affecting_workflows_direct")}</span>
              )}
              {item.started_at ? (
                <span>
                  {t("affecting_workflows_started")} <RelativeTimestamp value={item.started_at} />
                </span>
              ) : null}
            </div>
            {item.other_members_count > 0 ? (
              <div className="mt-2 flex flex-wrap gap-1 text-xs text-text-muted">
                <span>{t("affecting_workflows_other_members")}</span>
                {item.other_members.map((member) => (
                  <Link className="font-mono text-brand hover:underline" key={member.id} to={withRoutePrefix(member.path, prefix)}>
                    {member.slug}
                  </Link>
                ))}
                {item.other_members_truncated ? (
                  <span>{t("affecting_workflows_more_members", { count: item.other_members_count - item.other_members.length })}</span>
                ) : null}
              </div>
            ) : null}
          </div>
        ))}
      </div>
    </Section.Root>
  )
}

function DesiredWorkPanel({ intent }: { intent: JobWorkIntent | null }) {
  if (!intent) return null
  const label = intent.label || humanize(intent.kind)
  const waitLabel = intent.wait_label || (intent.wait_reason ? humanize(intent.wait_reason) : null)
  const executionStatus = intent.execution_status || intent.state
  const showAttemptStatus = executionStatus !== intent.state
  const attemptLabel = executionStatus === "blocked" ? `Waiting${intent.execution_label ? `: ${intent.execution_label}` : ""}` : humanize(executionStatus)

  return (
    <Section.Root padding="none">
      <div className="border-b border-border px-4 py-3">
        <Text as="h3" variant="heading-sm">
          Current desired work
        </Text>
      </div>
      <div className="px-4 py-3">
        <div className="flex flex-wrap items-center justify-between gap-3 text-sm">
          <div className="min-w-0">
            <div className="flex flex-wrap items-center gap-2">
              <span className="font-medium text-text-primary">{label}</span>
              <SmallPill>{humanize(intent.state)}</SmallPill>
              {waitLabel ? <SmallPill>{waitLabel}</SmallPill> : null}
            </div>
            <div className="mt-1 flex flex-wrap items-center gap-2 text-xs text-text-muted">
              <span>WI-{intent.id}</span>
              {scopeLabel(intent.scope_type, intent.scope_id) ? <span>{scopeLabel(intent.scope_type, intent.scope_id)}</span> : null}
              {intent.wait_until ? (
                <span>
                  next check <RelativeTimestamp value={intent.wait_until} />
                </span>
              ) : null}
            </div>
            <WorkDiagnosticDetails details={intent.wait_details} />
          </div>
          <div className="flex flex-wrap items-center justify-end gap-2">
            <TonePill tone="gray">Desired {humanize(intent.state)}</TonePill>
            {showAttemptStatus ? (
              <TonePill active={executionStatus === "active" || executionStatus === "running"} tone={intentExecutionTone(executionStatus)}>
                Attempt {attemptLabel}
              </TonePill>
            ) : null}
          </div>
        </div>
      </div>
    </Section.Root>
  )
}

function intentExecutionTone(status: string): "red" | "green" | "blue" | "gray" | "amber" {
  const normalized = status.toLowerCase()
  if (normalized.includes("fail") || normalized.includes("cancel")) return "red"
  if (normalized.includes("success") || normalized.includes("satisfied")) return "green"
  if (normalized.includes("active") || normalized.includes("running") || normalized.includes("queued")) return "blue"
  if (normalized.includes("block") || normalized.includes("wait")) return "amber"
  return "gray"
}

function scopeLabel(scopeType: string | null | undefined, scopeId: number | null | undefined) {
  if (!scopeType && !scopeId) return null
  if (!scopeId) return scopeType ? humanize(scopeType) : null
  if (scopeType === "job") return `JOB-${scopeId}`
  if (scopeType === "epic") return `EPIC-${scopeId}`
  return `${scopeType ? humanize(scopeType) : "Scope"} ${scopeId}`
}

function WorkUnitsPanel({
  units,
  payload,
  command,
  prefix
}: {
  units: JobWorkUnit[]
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  prefix: string
}) {
  if (units.length === 0) return null

  return (
    <Section.Root padding="none">
      <div className="border-b border-border px-4 py-3">
        <Text as="h3" variant="heading-sm">
          Work attempts
        </Text>
      </div>
      <div className="divide-y divide-border">
        {units.map((unit) => (
          <WorkUnitRow command={command} key={unit.id} payload={payload} prefix={prefix} unit={unit} />
        ))}
      </div>
    </Section.Root>
  )
}

function WorkUnitRow({
  unit,
  payload,
  command,
  prefix
}: {
  unit: JobWorkUnit
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  prefix: string
}) {
  const workflowAnchor = unit.workflow_id ? `#workflow-${unit.workflow_id}` : ""
  const workflowPath = unit.workflow_id ? withRoutePrefix(`/jobs/${unit.workflow_attached_job_id || ""}?tab=workflows${workflowAnchor}`, prefix) : null
  const label = unit.label || humanize(unit.kind)
  const membership = unit.member_role === "member" ? "member" : "primary"
  const blockedLabel = unit.blocked_label || (unit.blocked_reason ? humanize(unit.blocked_reason) : null)

  return (
    <div className="px-4 py-3">
      <div className="flex flex-wrap items-center justify-between gap-3 text-sm">
        <div className="min-w-0">
          <div className="flex flex-wrap items-center gap-2">
            <span className="font-medium text-text-primary">{label}</span>
            <SmallPill>{membership}</SmallPill>
            {blockedLabel ? <SmallPill>{blockedLabel}</SmallPill> : null}
          </div>
          <div className="mt-1 flex flex-wrap items-center gap-2 text-xs text-text-muted">
            <span>WU-{unit.id}</span>
            {unit.parent_work_unit_id ? <span>child of WU-{unit.parent_work_unit_id}</span> : null}
            {workflowPath ? (
              <WorkflowReference path={workflowPath} slug={unit.workflow_slug || workflowSlug(unit.workflow_id!)} />
            ) : (
              <span>No workflow attached</span>
            )}
            {unit.workflow_attached_job_id && unit.workflow_attached_job_id !== unit.scope_id ? (
              <span>attached to {unit.workflow_attached_job_slug || `JOB-${unit.workflow_attached_job_id}`}</span>
            ) : null}
            {unit.preemption_reason ? <span>preempted: {humanize(unit.preemption_reason)}</span> : null}
            {unit.preempted_by_work_unit_id ? <span>by WU-{unit.preempted_by_work_unit_id}</span> : null}
            {unit.blocked_until ? (
              <span>
                next check <RelativeTimestamp value={unit.blocked_until} />
              </span>
            ) : null}
          </div>
          <WorkDiagnosticDetails details={unit.blocked_details} />
        </div>
        <StatusPill state={unit.state} />
      </div>
      {unit.workflow ? (
        <div className="mt-3">
          <WorkflowCard command={command} payload={payload} prefix={prefix} workflow={unit.workflow} />
        </div>
      ) : null}
    </div>
  )
}

function WorkDiagnosticDetails({ details }: { details: Record<string, unknown> | null | undefined }) {
  if (!details) return null

  const lines = workDiagnosticLines(details)
  return (
    <div className="mt-2 space-y-1 text-xs text-text-muted">
      {lines.length > 0 ? (
        <ul className="list-disc space-y-1 pl-4">
          {lines.map((line, index) => (
            <li key={`${index}-${line}`}>{line}</li>
          ))}
        </ul>
      ) : null}
      <details>
        <summary className="cursor-pointer select-none hover:text-text-primary">Diagnostic details</summary>
        <CodeSurface code={stringify(details)} className="mt-1" maxHeightClassName="max-h-40" mode="multiline" />
      </details>
    </div>
  )
}

function workDiagnosticLines(details: Record<string, unknown>) {
  const lines: string[] = []
  const blockedJobIds = numberArray(details.blocked_by_job_ids)
  const blockedEpicIds = numberArray(details.blocked_by_epic_ids)
  if (blockedJobIds.length > 0) lines.push(`Blocked by ${blockedJobIds.map((id) => `JOB-${id}`).join(", ")}.`)
  if (blockedEpicIds.length > 0) lines.push(`Blocked by ${blockedEpicIds.map((id) => `EPIC-${id}`).join(", ")}.`)

  const reason = stringDetail(details.reason)
  if (reason) lines.push(reasonSentence(reason))
  const kind = stringDetail(details.kind)
  if (kind && kind !== reason) lines.push(reasonSentence(kind))
  const message = stringDetail(details.message)
  if (message) lines.push(message.endsWith(".") ? message : `${message}.`)
  const dependencies = dependencyLines(details.dependencies)
  lines.push(...dependencies)

  const action = stringDetail(details.action)
  const delayUntil = stringDetail(details.delay_until)
  if (action === "delay_until" && delayUntil) lines.push(`Will check again at ${formatDiagnosticTime(delayUntil)}.`)
  else if (delayUntil) lines.push(`Delayed until ${formatDiagnosticTime(delayUntil)}.`)

  const activeRunCount = numberDetail(details.active_run_count)
  const healthyWorkerCount = numberDetail(details.healthy_worker_count)
  const repositoryActiveWorkflowCount = numberDetail(details.repository_active_workflow_count)
  const jobPriority = stringDetail(details.job_priority)
  const triggerKind = stringDetail(details.trigger_kind)
  const highCost = booleanDetail(details.candidate_high_cost)
  if (jobPriority || triggerKind)
    lines.push(`Work: ${[jobPriority && `${jobPriority} priority`, triggerKind && `${humanize(triggerKind)} workflow`].filter(Boolean).join(", ")}.`)
  if (activeRunCount !== null || healthyWorkerCount !== null || repositoryActiveWorkflowCount !== null) {
    lines.push(
      [
        activeRunCount !== null ? `${activeRunCount} active run${activeRunCount === 1 ? "" : "s"}` : null,
        healthyWorkerCount !== null ? `${healthyWorkerCount} healthy worker${healthyWorkerCount === 1 ? "" : "s"}` : null,
        repositoryActiveWorkflowCount !== null
          ? `${repositoryActiveWorkflowCount} active workflow${repositoryActiveWorkflowCount === 1 ? "" : "s"} in this repository`
          : null
      ]
        .filter(Boolean)
        .join("; ") + "."
    )
  }
  if (highCost !== null) lines.push(highCost ? "This workflow is predicted to be expensive." : "This workflow is not predicted to be expensive.")

  const fallbackReasons = stringArray(details.fallback_reasons).slice(0, 3)
  if (fallbackReasons.length > 0) lines.push(`Prediction fallback: ${fallbackReasons.map(humanize).join(", ")}.`)

  const pressure = objectDetail(details.pressure)
  const pressureLine = pressureSummary(pressure)
  if (pressureLine) lines.push(pressureLine)

  return lines
}

function reasonSentence(reason: string) {
  const labels: Record<string, string> = {
    predicted_budget_pressure_high: "Admission control predicts this would exceed the current worker budget.",
    resource_safety: "Resource safety is holding this work until capacity improves.",
    manual_pause: "The job is manually paused.",
    provider_availability: "The selected provider is below the configured availability threshold.",
    auto_retry_backoff: "Automatic retry is waiting for its backoff window.",
    dependency: "This work is waiting for dependencies.",
    stack_dependencies_not_ready: "This stack item is waiting for its parent branch to be ready.",
    stack_parent_not_ready: "This stack item is waiting for its parent branch to be ready."
  }
  return labels[reason] || `${humanize(reason)}.`
}

function pressureSummary(pressure: Record<string, unknown> | null) {
  if (!pressure) return null
  const host = objectDetail(pressure.host)
  const active = objectDetail(pressure.active)
  const hostBits = [
    numberDetail(host?.cpu_pressure) !== null ? `CPU ${numberDetail(host?.cpu_pressure)}` : null,
    numberDetail(host?.io_pressure) !== null ? `I/O ${numberDetail(host?.io_pressure)}` : null,
    numberDetail(host?.memory_used_percent) !== null ? `memory ${numberDetail(host?.memory_used_percent)}%` : null
  ].filter(Boolean)
  const activeBits = [
    numberDetail(active?.workflow_count) !== null ? `${numberDetail(active?.workflow_count)} active workflows` : null,
    numberDetail(active?.high_cost_count) !== null ? `${numberDetail(active?.high_cost_count)} high-cost` : null
  ].filter(Boolean)
  if (hostBits.length === 0 && activeBits.length === 0) return null
  return `Current pressure: ${[hostBits.join(", "), activeBits.join(", ")].filter(Boolean).join("; ")}.`
}

function dependencyLines(value: unknown) {
  if (!Array.isArray(value)) return []
  return value
    .filter((item): item is Record<string, unknown> => Boolean(objectDetail(item)))
    .map((dependency) => {
      const slug = stringDetail(dependency.slug)
      const jobId = numberDetail(dependency.job_id)
      const state = stringDetail(dependency.state)
      const label = slug || (jobId !== null ? `JOB-${jobId}` : "Dependency")
      return `${label}${state ? ` is ${humanize(state)}` : ""}.`
    })
}

function formatDiagnosticTime(value: string) {
  const date = new Date(value)
  if (Number.isNaN(date.getTime())) return value
  return date.toLocaleString()
}

function stringDetail(value: unknown) {
  return typeof value === "string" && value.length > 0 ? value : null
}

function numberDetail(value: unknown) {
  return typeof value === "number" && Number.isFinite(value) ? value : null
}

function booleanDetail(value: unknown) {
  return typeof value === "boolean" ? value : null
}

function objectDetail(value: unknown): Record<string, unknown> | null {
  return value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : null
}

function numberArray(value: unknown) {
  return Array.isArray(value) ? value.filter((item): item is number => typeof item === "number" && Number.isFinite(item)) : []
}

function stringArray(value: unknown) {
  return Array.isArray(value) ? value.filter((item): item is string => typeof item === "string" && item.length > 0) : []
}

function TargetGraphLink({
  children,
  jobId,
  prefix,
  targetLabel,
  workflowId
}: {
  children: ReactNode
  jobId: number
  prefix: string
  targetLabel: string
  workflowId: number
}) {
  return (
    <Link className="font-medium text-brand hover:underline" to={targetGraphNeighborhoodPath({ jobId, prefix, targetLabel, workflowId })}>
      {children}
    </Link>
  )
}

function targetGraphNeighborhoodPath({ jobId, prefix, targetLabel, workflowId }: { jobId: number; prefix: string; targetLabel: string; workflowId: number }) {
  const params = new URLSearchParams({
    tab: "target_graph",
    workflow_id: String(workflowId),
    focus_label: targetLabel
  })
  return withRoutePrefix(`/jobs/${jobId}?${params}`, prefix)
}

function WorkflowsPagination({ payload, prefix }: { payload: JobDetailPayload; prefix: string }) {
  const { t } = useT("jobs")
  const pagination = payload.workflows_pagination
  if (pagination.total_pages <= 1) return null

  return (
    <nav aria-label={t("aria_workflow_pagination")} className="flex items-center justify-between text-sm text-gray-600 dark:text-gray-400">
      <span>{t("workflows_showing", { first: pagination.first_item, last: pagination.last_item, total: pagination.total_workflows })}</span>
      <div className="flex gap-2">
        {pagination.previous_path ? (
          <Link className={paginationLinkClass()} to={withRoutePrefix(pagination.previous_path, prefix)}>
            {t("workflows_previous")}
          </Link>
        ) : (
          <span className={disabledPaginationClass()}>{t("workflows_previous")}</span>
        )}
        {pagination.next_path ? (
          <Link className={paginationLinkClass()} to={withRoutePrefix(pagination.next_path, prefix)}>
            {t("workflows_next")}
          </Link>
        ) : (
          <span className={disabledPaginationClass()}>{t("workflows_next")}</span>
        )}
      </div>
    </nav>
  )
}

function WorkflowCard({
  workflow,
  payload,
  command,
  prefix,
  defaultOpen = false
}: {
  workflow: JobWorkflow
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  prefix: string
  defaultOpen?: boolean
}) {
  const { t } = useT("jobs")
  const alreadyDetailed = workflow.steps.every((step) => Object.prototype.hasOwnProperty.call(step, "runs"))
  const [open, setOpen] = useState(alreadyDetailed || defaultOpen)
  const detailQuery = useQuery({
    queryKey: jobWorkflowDetailQueryKey(payload.job.id, workflow.id),
    queryFn: ({ signal }) => fetchWorkflowDetail(payload.job.id, workflow.id, signal),
    enabled: open && !alreadyDetailed
  })
  const detail = alreadyDetailed ? workflow : detailQuery.data
  const displayedWorkflow = detail || workflow
  const stepItems = workflowStepItems(displayedWorkflow.steps)
  const branchDivergence = workflowBranchDivergence(displayedWorkflow)
  const detectedPlugins = workflowDetectedPlugins(displayedWorkflow)
  const mobile = useMediaQuery("(max-width: 639px)")

  return (
    <Section.Root id={`workflow-${workflow.id}`}>
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0 flex-1">
          <h2 className="text-sm font-semibold text-text-primary">
            <WorkflowReference path={withRoutePrefix(workflow.path, prefix)} slug={workflow.slug || workflowSlug(workflow.id)} />
          </h2>
          <p className="text-xs text-text-muted">
            {workflow.trigger_kind} · {workflow.agent_provider || t("workflow_default_agent")} · {t("workflow_created")}{" "}
            <RelativeTimestamp value={workflow.created_at} />
          </p>
          <PluginBacklinks type="workflow" id={workflow.id} />
          <ProviderFailoverNotice className="mt-1" failover={workflow.provider_failover} />
          {detectedPlugins.length > 0 ? (
            <p className="mt-0.5 flex flex-wrap items-center gap-x-1.5 gap-y-0.5 text-xs text-text-muted">
              <span>{t("workflow_detected_plugins_label")}</span>
              {detectedPlugins.map((name) => (
                <span className="inline-flex items-center gap-1" key={name}>
                  <img alt="" aria-hidden="true" className="h-3.5 w-3.5 shrink-0" src={pluginIconSrc(name)} />
                  {name}
                </span>
              ))}
            </p>
          ) : null}
        </div>
        {mobile ? (
          <WorkflowMobileControls
            command={command}
            onToggleDetails={() => setOpen((value) => !value)}
            open={open}
            payload={payload}
            prefix={prefix}
            showDisclosure={!alreadyDetailed}
            workflow={workflow}
          />
        ) : (
          <div className="flex flex-wrap items-center gap-2">
            {workflow.state === "running" ? null : <StatusPill state={workflow.state} />}
            {workflow.outcome_overrides?.length ? <SmallPill>{t("outcome_override_effective_state")}</SmallPill> : null}
            <PluginUiSlot panels={payload.ui_workflow_actions} props={{ prefix, workflow }} />
            {workflow.retry_available ? (
              <CommandButton command={command} input={{ method: "post", path: workflow.app_retry_step_path }} tone="secondary">
                {t("retry_failed_step")}
              </CommandButton>
            ) : null}
            {workflow.state === "failed" && !workflow.cleaned_up_at ? (
              <CommandButton command={command} input={{ method: "post", path: workflow.app_push_commits_path }} tone="secondary">
                {t("push_commits")}
              </CommandButton>
            ) : null}
            {!alreadyDetailed ? (
              <Button aria-expanded={open} onClick={() => setOpen((value) => !value)} variant="secondary">
                {open ? t("common:show_less") : t("common:show_more")}
              </Button>
            ) : null}
          </div>
        )}
      </div>
      {open && detailQuery.isLoading ? <PanelMessage>{t("loading")}</PanelMessage> : null}
      {open && detailQuery.error ? <PanelMessage tone="error">{errorMessage(detailQuery.error, t("load_error"))}</PanelMessage> : null}
      {workflow.dismissable && workflow.app_dismiss_path ? (
        <div className="mt-2 flex flex-wrap items-center gap-x-3 gap-y-1" data-testid={`workflow-dismiss-${workflow.id}`}>
          {workflow.blocked_reason_text ? <p className="min-w-0 flex-1 truncate text-xs text-text-muted">{workflow.blocked_reason_text}</p> : null}
          <CommandButton
            command={command}
            input={{
              method: "post",
              path: workflow.app_dismiss_path,
              confirm: t(workflow.state === "blocked" ? "workflow_dismiss_confirm" : "workflow_cancel_confirm")
            }}
            tone="secondary"
          >
            {t(workflow.state === "blocked" ? "workflow_dismiss" : "workflow_cancel")}
          </CommandButton>
        </div>
      ) : null}
      {open && branchDivergence ? (
        <BranchDivergencePanel command={command} divergence={branchDivergence} payload={payload} prefix={prefix} workflow={displayedWorkflow} />
      ) : null}
      {open && displayedWorkflow.steps_truncated ? (
        <Notice className="mt-4 px-3 py-2 text-xs" tone="warning">
          {t("workflow_steps_truncated", {
            displayed: displayedWorkflow.steps_displayed || displayedWorkflow.steps.length,
            total: displayedWorkflow.steps_total || displayedWorkflow.steps.length
          })}
        </Notice>
      ) : null}
      {open && detail ? (
        <Surface className="mt-4 overflow-hidden" padding="none">
          {stepItems.map((item, index) =>
            item.type === "loop" ? (
              <LoopGroup
                command={command}
                item={item}
                key={item.loopId}
                numberLabel={index + 1}
                payload={payload}
                prefix={prefix}
                workflowArtifacts={displayedWorkflow.artifacts}
                workflowId={workflow.id}
              />
            ) : (
              <DisplayStepCard
                command={command}
                item={item}
                key={displayStepItemKey(item)}
                numberLabel={index + 1}
                payload={payload}
                prefix={prefix}
                workflowArtifacts={displayedWorkflow.artifacts}
                workflowId={workflow.id}
              />
            )
          )}
        </Surface>
      ) : null}
    </Section.Root>
  )
}

function WorkflowMobileControls({
  command,
  onToggleDetails,
  open,
  payload,
  prefix,
  showDisclosure,
  workflow
}: {
  command: ReturnType<typeof useJobCommand>
  onToggleDetails: () => void
  open: boolean
  payload: JobDetailPayload
  prefix: string
  showDisclosure: boolean
  workflow: JobWorkflow
}) {
  const { t } = useT("jobs")
  const [menuOpen, setMenuOpen] = useState(false)
  const triggerRef = useRef<HTMLButtonElement>(null)
  const menuRef = useDismissiblePopup<HTMLDivElement>(menuOpen, () => {
    setMenuOpen(false)
    triggerRef.current?.focus()
  }, [triggerRef])
  const pluginActions = renderableWorkflowActions(payload.ui_workflow_actions, workflow.id)
  const hasCommands = Boolean(pluginActions.length || workflow.retry_available || (workflow.state === "failed" && !workflow.cleaned_up_at))
  const menuPosition = workflowMenuPosition(triggerRef.current)

  useEffect(() => {
    if (!menuOpen) return
    menuRef.current?.querySelector<HTMLElement>("[role='menuitem']:not([disabled])")?.focus()
  }, [menuOpen, menuRef])

  function handleMenuKeyDown(event: React.KeyboardEvent<HTMLDivElement>) {
    if (!["ArrowDown", "ArrowUp", "Home", "End"].includes(event.key)) return

    const items = Array.from(menuRef.current?.querySelectorAll<HTMLElement>("[role='menuitem']:not([disabled])") || [])
    if (items.length === 0) return

    event.preventDefault()
    const currentIndex = items.indexOf(document.activeElement as HTMLElement)
    const nextIndex =
      event.key === "Home"
        ? 0
        : event.key === "End"
          ? items.length - 1
          : event.key === "ArrowDown"
            ? (currentIndex + 1) % items.length
            : (currentIndex - 1 + items.length) % items.length
    items[nextIndex]?.focus()
  }

  return (
    <div className="flex shrink-0 items-center gap-1">
      {workflow.state === "running" ? null : <StatusPill state={workflow.state} />}
      {workflow.outcome_overrides?.length ? <SmallPill>{t("outcome_override_effective_state")}</SmallPill> : null}
      {hasCommands ? (
        <div>
          <Button
            aria-expanded={menuOpen}
            aria-haspopup="menu"
            aria-label={t("workflow_actions")}
            className="h-11 min-w-11 text-lg"
            disabled={command.isPending}
            onClick={() => setMenuOpen((value) => !value)}
            ref={triggerRef}
            variant="secondary"
          >
            ⋯
          </Button>
          {menuOpen && menuPosition
            ? createPortal(
                <div
                  className={`${actionMenuClass()} [&_button]:!flex [&_button]:!h-11 [&_button]:!w-full [&_button]:!justify-start [&_button]:!rounded-none [&_button]:!border-0 [&_button]:!bg-transparent [&_button]:!px-4 [&_button]:!py-2 [&_button]:!text-left [&_button]:!text-sm [&_button]:hover:!bg-surface-raised [&>div]:!w-full [&>div]:!max-w-none`}
                  aria-label={t("workflow_actions")}
                  onClick={() => setMenuOpen(false)}
                  onKeyDown={handleMenuKeyDown}
                  ref={menuRef}
                  role="menu"
                  style={menuPosition}
                >
                  <PluginUiSlot panels={pluginActions} props={{ prefix, role: "menuitem", tabIndex: -1, workflow }} />
                  {workflow.retry_available ? (
                    <CommandButton
                      command={command}
                      input={{ method: "post", path: workflow.app_retry_step_path }}
                      role="menuitem"
                      tabIndex={-1}
                      tone="secondary"
                    >
                      {t("retry_failed_step")}
                    </CommandButton>
                  ) : null}
                  {workflow.state === "failed" && !workflow.cleaned_up_at ? (
                    <CommandButton
                      command={command}
                      input={{ method: "post", path: workflow.app_push_commits_path }}
                      role="menuitem"
                      tabIndex={-1}
                      tone="secondary"
                    >
                      {t("push_commits")}
                    </CommandButton>
                  ) : null}
                </div>,
                document.body
              )
            : null}
        </div>
      ) : null}
      {showDisclosure ? (
        <Button
          aria-expanded={open}
          aria-label={open ? t("common:show_less") : t("common:show_more")}
          className="h-11 w-11 px-0 text-lg"
          onClick={onToggleDetails}
          size="icon"
          variant="secondary"
        >
          <span aria-hidden="true">{open ? "⌃" : "⌄"}</span>
        </Button>
      ) : null}
    </div>
  )
}

function workflowMenuPosition(trigger: HTMLButtonElement | null) {
  const rect = trigger?.getBoundingClientRect()
  if (!rect) return null

  const menuWidth = 224
  const viewportPadding = 16
  const left = Math.min(Math.max(viewportPadding, rect.right - menuWidth), window.innerWidth - menuWidth - viewportPadding)
  return { left, top: rect.bottom + 4 }
}

function renderableWorkflowActions(panels: UiSlotPanel[] | undefined, workflowId: number) {
  return (panels || []).filter((panel) => {
    if (!pluginUiSlotComponentFor(panel.component)) return false

    const availabilityByWorkflow = panel.props?.availability_by_workflow_id
    if (!availabilityByWorkflow || typeof availabilityByWorkflow !== "object") return true

    const availability = (availabilityByWorkflow as Record<string, unknown>)[String(workflowId)]
    if (!availability || typeof availability !== "object") return true

    return (availability as { available?: unknown }).available !== false
  })
}

function BranchDivergencePanel({
  divergence,
  workflow,
  payload,
  command,
  prefix
}: {
  divergence: BranchDivergence
  workflow: JobWorkflow
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  prefix: string
}) {
  const { t } = useT("jobs")
  const sourcePath = withRoutePrefix(`/jobs/${payload.job.id}/source`, prefix)
  const branch = divergence.branch || t("workflow_pr_branch_fallback")
  const resolved = divergence.recovery
  const canChooseRecovery = workflow.state === "failed" && !resolved
  const resolvedActionLabel = resolved ? branchDivergenceRecoveryActionLabel(resolved.action, t) : null

  return (
    <Notice className="mt-4" tone="warning">
      <div className="font-semibold">{t("workflow_divergence_title")}</div>
      <p className="mt-1">{resolved ? t("workflow_divergence_resolved_review") : t("workflow_divergence_review")}</p>
      <DescriptionList.Root className="mt-2 text-warning-text sm:grid-cols-3" density="compact">
        <DescriptionList.Item descriptionClassName="font-mono text-xs text-warning-text" label={t("workflow_divergence_branch")}>
          {branch}
        </DescriptionList.Item>
        <DescriptionList.Item descriptionClassName="font-mono text-xs text-warning-text" label={t("workflow_divergence_remote")}>
          {shortSha(divergence.remote_sha)}
        </DescriptionList.Item>
        <DescriptionList.Item descriptionClassName="font-mono text-xs text-warning-text" label={t("workflow_divergence_local")}>
          {shortSha(divergence.local_sha)}
        </DescriptionList.Item>
      </DescriptionList.Root>
      <BranchDivergenceComparisonView
        comparison={divergence.comparison}
        localSha={divergence.local_sha}
        remoteSha={divergence.remote_sha}
        sourcePath={sourcePath}
      />
      {divergence.recovery_pending ? (
        <Text className="mt-2 text-xs font-medium" tone="info">
          {t("workflow_replace_pending")}
        </Text>
      ) : null}
      {divergence.recovery_error?.message ? (
        <Text className="mt-2 text-xs font-medium" tone="danger">
          {t("workflow_replace_failed", { message: divergence.recovery_error.message })}
        </Text>
      ) : null}
      {resolved ? (
        <Text className="mt-2 text-xs font-medium" tone="info">
          {t("workflow_divergence_resolved", { action: resolvedActionLabel })}
        </Text>
      ) : null}
      <div className="mt-3 flex flex-wrap gap-2">
        <Link className={buttonClasses("secondary")} to={sourcePath}>
          {t("workflow_open_source")}
        </Link>
        {canChooseRecovery ? (
          <>
            <CommandButton
              command={command}
              input={{ method: "post", path: payload.paths.app_run_again_path, body: { branch_divergence_workflow_id: workflow.id } }}
              tone="secondary"
            >
              {t("workflow_retry_from_pr")}
            </CommandButton>
            {divergence.recovery_pending ? (
              <Button disabled variant="secondary">
                {t("workflow_replace_queued")}
              </Button>
            ) : (
              <CommandButton
                command={command}
                input={{ method: "post", path: workflow.app_force_push_branch_path, confirm: t("workflow_replace_confirm", { branch }) }}
                tone="danger"
              >
                {t("workflow_replace_pr_branch")}
              </CommandButton>
            )}
            <CommandButton command={command} input={{ method: "post", path: workflow.app_discard_branch_output_path }} tone="secondary">
              {t("workflow_discard_stale")}
            </CommandButton>
          </>
        ) : null}
        {workflow.state !== "failed" && !resolved ? (
          <Text className="self-center text-xs font-medium" tone="info">
            {t("workflow_divergence_recovery_unavailable")}
          </Text>
        ) : null}
      </div>
    </Notice>
  )
}

function branchDivergenceRecoveryActionLabel(action: string | undefined, t: (key: string) => string) {
  const labels: Record<string, string> = {
    force_pushed: t("workflow_divergence_action_force_pushed"),
    discarded: t("workflow_divergence_action_discarded"),
    superseded_by_current_pr_branch: t("workflow_divergence_action_retry_current_pr"),
    adopted_current_pr_head: t("workflow_divergence_action_adopt_current_pr")
  }
  return action ? labels[action] || humanize(action) : t("workflow_divergence_action_resolved")
}

// The decision this banner asks for is destructive and irreversible, so it has
// to show what is at stake rather than two SHAs the operator cannot diff. The
// commit lists are captured at detection time (see Steps::PrOpen), because by
// the time anyone reads this the workspace they came from is usually on
// another worker.
function BranchDivergenceComparisonView({
  comparison,
  localSha,
  remoteSha,
  sourcePath
}: {
  comparison: BranchDivergenceComparison | null
  localSha: string | null
  remoteSha: string | null
  sourcePath: string
}) {
  const { t } = useT("jobs")
  // GitHub compares three-dot, so base...head is "what head has that base does
  // not". Replacing discards what the remote holds (local...remote); it
  // publishes what this workflow holds (remote...local).
  const discardsDiff = localSha && remoteSha ? `${sourcePath}?diff_base=${localSha}&diff_head=${remoteSha}` : null
  const publishesDiff = localSha && remoteSha ? `${sourcePath}?diff_base=${remoteSha}&diff_head=${localSha}` : null

  return (
    <div className="mt-3 grid gap-3 sm:grid-cols-2">
      <section>
        <h4 className="text-xs font-semibold uppercase tracking-wide text-red-800 dark:text-red-300">
          {t("workflow_divergence_discarded", { count: comparison?.discarded?.commits.length ?? 0 })}
        </h4>
        {comparison?.discarded ? <BranchDivergenceCommitLines list={comparison.discarded} /> : <p className="mt-1 text-xs">{t("workflow_divergence_none")}</p>}
        {comparison?.discardedFiles ? (
          <details className="mt-1">
            <summary className="cursor-pointer text-xs underline">{t("workflow_divergence_files", { count: comparison.discardedFiles.files.length })}</summary>
            <ul className="mt-1 space-y-0.5 font-mono text-[11px]">
              {comparison.discardedFiles.files.map((file) => (
                <li key={file}>{file}</li>
              ))}
              {comparison.discardedFiles.truncated ? <li className="italic">{t("workflow_divergence_truncated")}</li> : null}
            </ul>
          </details>
        ) : null}
        {discardsDiff ? (
          <Link className="mt-1 inline-block text-xs font-medium underline" to={discardsDiff}>
            {t("workflow_divergence_view_discarded")}
          </Link>
        ) : null}
      </section>
      <section>
        <h4 className="text-xs font-semibold uppercase tracking-wide">
          {t("workflow_divergence_published", { count: comparison?.published?.commits.length ?? 0 })}
        </h4>
        {comparison?.published ? <BranchDivergenceCommitLines list={comparison.published} /> : <p className="mt-1 text-xs">{t("workflow_divergence_none")}</p>}
        {publishesDiff ? (
          <Link className="mt-1 inline-block text-xs font-medium underline" to={publishesDiff}>
            {t("workflow_divergence_view_published")}
          </Link>
        ) : null}
      </section>
    </div>
  )
}

function BranchDivergenceCommitLines({ list }: { list: BranchDivergenceCommitList }) {
  const { t } = useT("jobs")

  return (
    <ul className="mt-1 space-y-1">
      {list.commits.map((commit) => (
        <li className="text-xs" key={commit.sha}>
          <span className="font-mono font-semibold">{commit.sha}</span> <span>{commit.subject}</span>
          {commit.author ? <span className="opacity-80"> - {commit.author}</span> : null}
        </li>
      ))}
      {list.truncated ? <li className="text-xs italic opacity-80">{t("workflow_divergence_truncated")}</li> : null}
    </ul>
  )
}

function LoopGroup({
  item,
  payload,
  command,
  numberLabel,
  prefix,
  workflowArtifacts,
  workflowId
}: {
  item: LoopStepItem
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  numberLabel: number | string
  prefix: string
  workflowArtifacts?: Record<string, unknown> | null
  workflowId: number
}) {
  const { t } = useT("jobs")
  const [open, setOpen] = useState(false)
  const status = loopDisplayStatus(item)
  const summaries = loopGradeSummaries(item)
  const soleGrade = loopSoleGradeItem(item)
  const progress = soleGrade ? gradeBatchProgress(soleGrade) : null

  return (
    <WorkflowGroup
      numberLabel={numberLabel}
      onToggle={() => setOpen((current) => !current)}
      open={open}
      pills={
        <>
          <SmallPill>{t("loop_iteration_count", { count: item.iterations.length })}</SmallPill>
          {progress ? (
            <SmallPill>
              {progress.completed}/{progress.total} complete
            </SmallPill>
          ) : null}
          {summaries.length > 0 ? <GradeSummaryPills summaries={summaries} /> : null}
        </>
      }
      status={status}
      title={loopDisplayName(item, t)}
    >
      {open ? (
        soleGrade ? (
          <>
            {progress ? <GradeBatchProgressPanel progress={progress} /> : null}
            <GradePhasesList
              command={command}
              payload={payload}
              phases={gradePhases(soleGrade, t)}
              prefix={prefix}
              workflowArtifacts={workflowArtifacts}
              workflowId={workflowId}
            />
          </>
        ) : (
          <div className="space-y-3 border-t border-border bg-surface-inset p-3">
            {item.iterations.map((iteration) => (
              <Surface className="overflow-hidden" padding="none" key={iteration.iteration}>
                <div className="border-b border-border bg-surface-subtle px-3 py-2 text-xs font-semibold uppercase text-text-muted">
                  {t("loop_iteration", { n: iteration.iteration })}
                </div>
                {iteration.items.map((stepItem, index) => (
                  <DisplayStepCard
                    command={command}
                    item={stepItem}
                    key={displayStepItemKey(stepItem)}
                    numberLabel={index + 1}
                    payload={payload}
                    prefix={prefix}
                    workflowArtifacts={workflowArtifacts}
                    workflowId={workflowId}
                  />
                ))}
              </Surface>
            ))}
          </div>
        )
      ) : null}
    </WorkflowGroup>
  )
}

function DisplayStepCard({
  item,
  payload,
  command,
  numberLabel,
  prefix,
  workflowArtifacts,
  workflowId
}: {
  item: DisplayStepItem
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  numberLabel: number | string
  prefix: string
  workflowArtifacts?: Record<string, unknown> | null
  workflowId: number
}) {
  if (item.type === "grade")
    return (
      <GradeGroup
        command={command}
        item={item}
        numberLabel={numberLabel}
        payload={payload}
        prefix={prefix}
        workflowArtifacts={workflowArtifacts}
        workflowId={workflowId}
      />
    )

  return (
    <StepCard
      command={command}
      numberLabel={numberLabel}
      payload={payload}
      prefix={prefix}
      step={item.step}
      workflowArtifacts={workflowArtifacts}
      workflowId={workflowId}
    />
  )
}

function GradeGroup({
  item,
  payload,
  command,
  numberLabel,
  prefix,
  workflowArtifacts,
  workflowId
}: {
  item: GradeStepItem
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  numberLabel: number | string
  prefix: string
  workflowArtifacts?: Record<string, unknown> | null
  workflowId: number
}) {
  const { t } = useT("jobs")
  const [open, setOpen] = useState(false)
  const status = gradeDisplayStatus(item)
  const phases = gradePhases(item, t)
  const summaries = gradeSummaries(item)
  const progress = gradeBatchProgress(item)

  return (
    <WorkflowGroup
      numberLabel={numberLabel}
      onToggle={() => setOpen((current) => !current)}
      open={open}
      pills={
        <>
          {item.graders.length > 0 ? <SmallPill>{t("grade_check_count", { count: item.graders.length })}</SmallPill> : null}
          {progress ? (
            <SmallPill>
              {progress.completed}/{progress.total} complete
            </SmallPill>
          ) : null}
          {summaries.length > 0 ? <GradeSummaryPills summaries={summaries} /> : null}
        </>
      }
      status={status}
      title={item.preflight ? t("preflight_grade_label") : t("grade_label")}
    >
      {open ? (
        <>
          {progress ? <GradeBatchProgressPanel progress={progress} /> : null}
          <GradePhasesList command={command} payload={payload} phases={phases} prefix={prefix} workflowArtifacts={workflowArtifacts} workflowId={workflowId} />
        </>
      ) : null}
    </WorkflowGroup>
  )
}

function GradeBatchProgressPanel({ progress }: { progress: NonNullable<ReturnType<typeof gradeBatchProgress>> }) {
  const waiting = Math.max(progress.queued, 0)
  const running = Math.max(progress.running, 0)
  const failed = Math.max(progress.failed + progress.cancelled, 0)
  const warning = Math.max(progress.warning || 0, 0)

  return (
    <div className="border-t border-border bg-surface-inset px-3 pt-3 text-xs text-text-muted">
      <div className="flex flex-wrap items-center gap-2">
        <span className="font-medium text-text-primary">Batch progress</span>
        <SmallPill>
          {progress.completed}/{progress.total} complete
        </SmallPill>
        {running > 0 ? <SmallPill>{running} running</SmallPill> : null}
        {waiting > 0 ? <SmallPill>{waiting} waiting</SmallPill> : null}
        {failed > 0 ? <SmallPill>{failed} failed</SmallPill> : null}
        {warning > 0 ? <SmallPill>{warning} warning</SmallPill> : null}
      </div>
    </div>
  )
}

function gradeBatchProgress(item: GradeStepItem) {
  const collectStep =
    item.steps.find((step) => isGradeCollectStep(step) && step.dependencies?.barrier_progress) || item.steps.find((step) => step.dependencies?.barrier_progress)
  if (collectStep?.dependencies?.barrier_progress) return collectStep.dependencies.barrier_progress
  if (item.graders.length === 0) return null

  const counts = item.graders.reduce(
    (memo, grader) => {
      const status = effectiveStepStatus(grader) || grader.state
      memo[status] = (memo[status] || 0) + 1
      return memo
    },
    {} as Record<string, number>
  )

  return {
    total: item.graders.length,
    completed: item.graders.filter((grader) => ["succeeded", "warning", "failed", "cancelled", "skipped"].includes(effectiveStepStatus(grader) || grader.state))
      .length,
    queued: counts.queued || 0,
    running: counts.running || 0,
    succeeded: counts.succeeded || 0,
    failed: counts.failed || 0,
    warning: counts.warning || 0,
    cancelled: counts.cancelled || 0,
    skipped: counts.skipped || 0
  }
}

function isGradeCollectStep(step: JobStep) {
  return step.kind === "grader_collect" || step.kind === "preflight_grader_collect"
}

function GradePhasesList({
  phases,
  payload,
  command,
  prefix,
  workflowArtifacts,
  workflowId
}: {
  phases: ReturnType<typeof gradePhases>
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  prefix: string
  workflowArtifacts?: Record<string, unknown> | null
  workflowId: number
}) {
  return (
    <div className="border-t border-border bg-surface-inset p-3">
      <Surface className="overflow-hidden" padding="none">
        {phases.map((phase, index) => (
          <StepCard
            command={command}
            displayName={phase.displayName}
            key={phase.step.id}
            metadataLabel={phase.metadataLabel}
            numberLabel={index + 1}
            payload={payload}
            prefix={prefix}
            step={phase.step}
            workflowArtifacts={workflowArtifacts}
            workflowId={workflowId}
          />
        ))}
      </Surface>
    </div>
  )
}

function WorkflowGroup({
  title,
  numberLabel,
  pills,
  status,
  open,
  onToggle,
  children
}: {
  title: string
  numberLabel: number | string
  pills?: ReactNode
  status: string | null
  open: boolean
  onToggle: () => void
  children: ReactNode
}) {
  return (
    <section className="border-b border-border bg-surface last:border-b-0">
      <button
        aria-expanded={open}
        className="flex w-full items-center justify-between gap-3 bg-surface-subtle px-3 py-2 text-left hover:bg-surface-raised focus:outline-none focus-visible:ring-2 focus-visible:ring-brand"
        onClick={onToggle}
        type="button"
      >
        <span className="flex min-w-0 items-center gap-2">
          <span className="w-6 shrink-0 text-right font-mono text-xs text-text-subtle">{numberLabel}.</span>
          <span className="truncate text-sm font-medium text-text-primary">{title}</span>
          {pills}
        </span>
        <span className="flex shrink-0 items-center gap-2">
          {status ? <StatusPill state={status} /> : null}
          <span aria-hidden="true" className="text-text-subtle">
            {open ? "-" : "+"}
          </span>
        </span>
      </button>
      {children}
    </section>
  )
}

function GradeSummaryPills({ summaries }: { summaries: GradeSummary[] }) {
  const { t } = useT("jobs")
  const counts = gradeSummaryCounts(summaries)
  return (
    <span className="hidden items-center gap-1 sm:inline-flex">
      {counts.passed > 0 ? <SmallPill>{t("grade_passed", { count: counts.passed })}</SmallPill> : null}
      {counts.warning > 0 ? <SmallPill>{counts.warning} warning</SmallPill> : null}
      {counts.failed > 0 ? <SmallPill>{t("grade_failed", { count: counts.failed })}</SmallPill> : null}
      {counts.error > 0 ? <SmallPill>{t("grade_error", { count: counts.error })}</SmallPill> : null}
    </span>
  )
}

const GRADER_DESCRIPTION_LIMIT = 220

// Consolidated, human-friendly view of a grader Step's identity and
// gating behavior: exact target id, required/gating status, description
// (collapsed with "Read more" when long), and command — one metadata panel
// instead of scattering target identity, requirement, description, and
// command across separate zones. The raw fields (output, log_path,
// exit_code, duration_s, log_bytes, timeout_minutes) are intentionally
// hidden — the grade log button on the run exposes the output.
function GraderDetails({ details, jobId, prefix, workflowId }: { details: Record<string, unknown>; jobId: number; prefix: string; workflowId: number }) {
  const { t } = useT("jobs")
  const [expanded, setExpanded] = useState(false)
  const description = (stringValue(details.description) || "").replace(/\s+/g, " ").trim()
  const command = (stringValue(details.command) || "").trim()
  const required = booleanValue(details.required)
  const targetLabel = stringValue(details.target_label)
  const isLong = description.length > GRADER_DESCRIPTION_LIMIT
  const shownDescription = expanded || !isLong ? description : `${description.slice(0, GRADER_DESCRIPTION_LIMIT).trimEnd()}…`

  return (
    <Surface className="mt-2 space-y-2 text-xs" padding="sm" variant="panel">
      <DescriptionList.Root density="compact">
        {targetLabel ? (
          <DescriptionList.Item descriptionClassName="break-words" label={t("grader_target_label")}>
            <TargetGraphLink jobId={jobId} prefix={prefix} targetLabel={targetLabel} workflowId={workflowId}>
              <code className="font-mono">{targetLabel}</code>
            </TargetGraphLink>
          </DescriptionList.Item>
        ) : null}
        <DescriptionList.Item label={t("grader_status_label")}>
          <SmallPill>{required === false ? t("grader_optional") : t("grader_required")}</SmallPill>
        </DescriptionList.Item>
      </DescriptionList.Root>
      {description ? (
        <p className="text-gray-700 dark:text-gray-300">
          {shownDescription}
          {isLong ? (
            <button
              className="ml-1 font-medium text-brand hover:text-brand-emphasis focus:outline-none focus-visible:ring-2 focus-visible:ring-brand"
              onClick={() => setExpanded((current) => !current)}
              type="button"
            >
              {expanded ? t("grader_read_less") : t("grader_read_more")}
            </button>
          ) : null}
        </p>
      ) : (
        <p className="italic text-gray-400 dark:text-gray-500">{t("grader_no_description")}</p>
      )}
      {command ? (
        <div>
          <div className="mb-1 font-medium uppercase tracking-wide text-gray-400 dark:text-gray-500">{t("grader_command_label")}</div>
          <CodeSurface code={command} maxHeightClassName="max-h-32" mode="command" />
        </div>
      ) : null}
      <OutcomeOverrideAction jobId={jobId} stepId={Number(details.step_id || 0)} />
    </Surface>
  )
}

// Semantic summary for a grader_fanout/preflight_grader_fanout Step: how
// many graders this iteration selected vs. skipped, with the skip reason for
// each skipped grader (a skipped grader never gets its own child Step, so
// this is the only place that explains it). Selected graders aren't listed
// again here — the materialized grader child Steps already show them as
// siblings in the same grade group.
function GraderFanoutSummary({ step }: { step: JobStep }) {
  const { t } = useT("jobs")
  const [skippedExpanded, setSkippedExpanded] = useState(false)
  const selections = graderFanoutSelections(step)
  const debugDetails = debugOnlyDetails(step)

  if (!selections || selections.length === 0) {
    return debugDetails ? <RawStepDetailsDisclosure details={debugDetails} /> : null
  }

  const selectedCount = selections.filter((selection) => selection.affected).length
  const skipped = selections.filter((selection) => !selection.affected)

  return (
    <div className="mt-2 space-y-2 text-xs">
      <div className="flex flex-wrap items-center gap-2">
        {selectedCount > 0 ? <SmallPill>{t("grader_fanout_selected_count", { count: selectedCount })}</SmallPill> : null}
        {skipped.length > 0 ? <SmallPill>{t("grader_fanout_skipped_count", { count: skipped.length })}</SmallPill> : null}
        {skipped.length > 0 ? (
          <button
            aria-expanded={skippedExpanded}
            className="font-medium text-brand hover:text-brand-emphasis focus:outline-none focus-visible:ring-2 focus-visible:ring-brand"
            onClick={() => setSkippedExpanded((current) => !current)}
            type="button"
          >
            {t(skippedExpanded ? "grader_fanout_hide_skipped" : "grader_fanout_show_skipped", { count: skipped.length })}
          </button>
        ) : null}
      </div>
      {skippedExpanded ? (
        <ul className="list-disc space-y-0.5 pl-4 text-text-muted">
          {skipped.map((selection, index) => (
            <li key={selection.targetLabel || selection.name || index}>
              <span className="font-medium text-text-primary">
                {selection.displayName || (selection.name ? humanizeGraderName(selection.name) : t("grader_unknown_name"))}
              </span>
              {selection.reason ? <> — {selection.reason}</> : null}
            </li>
          ))}
        </ul>
      ) : null}
      {debugDetails ? <RawStepDetailsDisclosure details={debugDetails} /> : null}
    </div>
  )
}

// Roles `JobPrLink` records for the non-`pr_open` steps that land a PR
// through the durable link registry (see app/models/job_pr_link.rb) rather
// than the plain job.pr_number/pr_url columns `pr_open` writes.
const PUBLISH_STEP_PR_LINK_ROLE: Record<string, JobPrLinkRole> = {
  promotion_publish: "promotion",
  hotfix_sync_publish: "hotfix_sync",
  upstream_export_publish: "upstream_export"
}

// Outcome-first panel for steps whose entire point is producing a durable
// artifact (a PR link today; the same slot fits a future deploy URL or other
// external link) — rendered unconditionally, since a succeeded `pr_open`
// step ordinarily carries no `step.details` at all and would otherwise show
// nothing. Reads data Syrus already tracks on the Job (`job.pr_number`/`pr_url`)
// or in the `JobPrLink` registry instead of stashing a duplicate copy on the
// step.
function StepOutcomePanel({ step, payload }: { step: JobStep; payload: JobDetailPayload }) {
  if (step.kind === "pr_open") {
    return <PrOutcomeNotice number={payload.job.pr_number} url={payload.job.pr_url} />
  }

  const role = PUBLISH_STEP_PR_LINK_ROLE[step.kind]
  if (role) {
    const link = payload.pr_links.find((candidate) => candidate.role === role)
    return <PrOutcomeNotice number={link?.pr_number ?? null} roleLabelKey={`delivery.role_${role}`} url={link?.pr_url ?? null} />
  }

  return null
}

function PrOutcomeNotice({ number, url, roleLabelKey }: { number: number | null; url: string | null; roleLabelKey?: string }) {
  const { t } = useT("jobs")
  if (!number) return null

  const label = roleLabelKey ? t("step_outcome_pr_opened_role", { number, role: t(roleLabelKey) }) : t("step_outcome_pr_opened", { number })

  return (
    <Notice className="mt-2 p-3 text-xs" tone="success">
      {url ? (
        <a className="font-medium text-brand hover:underline" href={url} rel="noopener" target="_blank">
          {label}
        </a>
      ) : (
        <span className="font-medium">{label}</span>
      )}
    </Notice>
  )
}

// Typed/semantic rendering path for `step.details`, replacing an
// unconditional raw JSON dump. Grader steps keep their consolidated
// GraderDetails panel; grader_fanout/preflight_grader_fanout get a
// selected/skipped summary instead of the raw target-selection JSON;
// grader_collect/preflight_grader_collect render nothing — their own
// details are internal bookkeeping, and the result is already visible on
// their sibling grader child Steps. Every other kind gets its known
// soft-failure entries rendered as readable notices, with anything left
// over (cancellation metadata, target-health planner output, and any other
// payload with no semantic renderer yet) tucked behind an explicit debug
// affordance instead of shown by default.
function StepDetailsSection({ step, jobId, prefix, workflowId }: { step: JobStep; jobId: number; prefix: string; workflowId: number }) {
  if (step.kind === "grader" || step.kind === "preflight_grader") {
    return (
      <>
        <GraderDetails details={{ ...objectDetails(step.details), step_id: step.id }} jobId={jobId} prefix={prefix} workflowId={workflowId} />
      </>
    )
  }
  if (step.kind === "grader_collect" || step.kind === "preflight_grader_collect") {
    return null
  }
  if (step.kind === "grader_fanout" || step.kind === "preflight_grader_fanout") {
    return <GraderFanoutSummary step={step} />
  }

  const softFailures = softCommandFailures(step)
  const debugDetails = debugOnlyDetails(step)

  return (
    <>
      <OutcomeOverrideAction jobId={jobId} stepId={step.id} />
      {softFailures.map((failure, index) => (
        <SoftCommandFailurePanel failure={failure} key={index} />
      ))}
      {debugDetails ? <RawStepDetailsDisclosure details={debugDetails} /> : null}
    </>
  )
}

function OutcomeOverrideAction({ jobId, stepId }: { jobId: number; stepId: number }) {
  const { t } = useT("jobs")
  const [selectedFingerprint, setSelectedFingerprint] = useState<string | null>(null)
  const [reason, setReason] = useState("")
  const query = useQuery({
    queryKey: ["workflow-outcome-overrides", jobId],
    queryFn: () => fetchWorkflowOutcomeOverrideCandidates(jobId),
    enabled: stepId > 0
  })
  const candidates = query.data?.candidates?.filter((item) => item.step_id === stepId) || []
  const candidate = candidates.find((item) => item.fingerprint_digest === selectedFingerprint)
  const mutation = useMutation({
    mutationFn: () => createWorkflowOutcomeOverride(jobId, candidate!.fingerprint_digest, reason.trim()),
    onSuccess: () => {
      setSelectedFingerprint(null)
      void query.refetch()
    }
  })
  if (candidates.length === 0) return null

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
      <Modal label={t("outcome_override_title")} onClose={() => setSelectedFingerprint(null)} open={Boolean(candidate)}>
        {candidate ? (
          <div className="space-y-3 text-sm">
            <h2 className="text-lg font-semibold text-text-primary">{t("outcome_override_title")}</h2>
            <Notice tone="warning">
              <p className="font-medium">{candidate.label}</p>
              <p>{candidate.consequence}</p>
            </Notice>
            <DescriptionList.Root density="compact">
              <DescriptionList.Item label={t("outcome_override_scope")}>{candidate.gate_kind.replaceAll("_", " ")}</DescriptionList.Item>
              <DescriptionList.Item label={t("outcome_override_revision")}>
                <code>{candidate.candidate_head_sha.slice(0, 12)}</code>
              </DescriptionList.Item>
              <DescriptionList.Item label={t("outcome_override_evidence")}>
                <code>{candidate.evidence_digest.slice(0, 12)}</code>
              </DescriptionList.Item>
            </DescriptionList.Root>
            <label className="block font-medium" htmlFor={`override-reason-${stepId}`}>
              {t("outcome_override_reason")}
            </label>
            <Textarea id={`override-reason-${stepId}`} onChange={(event) => setReason(event.target.value)} required value={reason} />
            {mutation.error ? <p className="text-danger-text">{errorMessage(mutation.error, t("outcome_override_error"))}</p> : null}
            <div className="flex justify-end gap-2">
              <Button onClick={() => setSelectedFingerprint(null)} variant="secondary">
                {t("outcome_override_cancel")}
              </Button>
              <Button disabled={!reason.trim() || mutation.isPending} onClick={() => mutation.mutate()} variant="danger">
                {mutation.isPending ? t("outcome_override_confirming") : t("outcome_override_confirm")}
              </Button>
            </div>
          </div>
        ) : null}
      </Modal>
    </div>
  )
}

// Positive semantic renderer for non-fatal command failures recorded outside
// the dedicated prepare-failure panel (format/generate autofix commands, the
// secondary mise install failure) — visible by default, since these are
// meaningful outcomes ("this fixer command failed"), unlike the debug-only
// planner output routed through RawStepDetailsDisclosure below.
function SoftCommandFailurePanel({ failure }: { failure: PrepareFailure }) {
  const { t } = useT("jobs")
  const status = prepareFailureStatus(failure, t)

  return (
    <Notice className="mt-2 p-3 text-xs" tone="warning">
      <div className="font-semibold">{t("command_failure_title")}</div>
      <DescriptionList.Root className="mt-2" density="compact">
        <DescriptionList.Item descriptionClassName="break-words font-mono text-xs text-warning-text" label={t("prepare_failure_command")}>
          {failure.command || "-"}
        </DescriptionList.Item>
        <DescriptionList.Item descriptionClassName="text-xs text-warning-text" label={t("prepare_failure_status_label")}>
          {status}
        </DescriptionList.Item>
      </DescriptionList.Root>
      {failure.output_tail ? <CodeSurface code={failure.output_tail} className="mt-3" maxHeightClassName="max-h-64" /> : null}
    </Notice>
  )
}

function RawStepDetailsDisclosure({ details }: { details: Record<string, unknown> }) {
  const { t } = useT("jobs")
  return (
    <details className="mt-2 text-xs text-text-muted">
      <summary className="cursor-pointer select-none hover:text-text-primary">{t("step_debug_details_toggle")}</summary>
      <CodeSurface code={stringify(details)} className="mt-1" maxHeightClassName="max-h-64" />
    </details>
  )
}

function StepCard({
  step,
  payload,
  command,
  numberLabel,
  prefix,
  displayName,
  metadataLabel,
  workflowArtifacts,
  workflowId
}: {
  step: JobStep
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  numberLabel: number | string
  prefix: string
  displayName?: string
  metadataLabel?: string
  workflowArtifacts?: Record<string, unknown> | null
  workflowId: number
}) {
  const { t } = useT("jobs")
  const [open, setOpen] = useState(false)
  const runs = sortedRunsNewestFirst(step.runs)
  const activeRun = runs.find((run) => isActiveState(run.state))
  const displayStatus = effectiveStepStatus(step)
  const prepareFailure = prepareFailureDetails(step)
  const cancellationNotice = stepCancellationNotice(step)
  const agentic = stepAgentic(step)
  const diagnosticRelevant = Boolean(activeRun) || isDiagnosticRelevantStep(step)
  const stepDisplayName = collectorDecisionLabel(step, workflowId, payload, t) || displayName || step.display_name

  const artifacts = workflowArtifacts ?? {}
  const summaryArtifact =
    step.kind === "summarize" || step.kind === "summarize_amend"
      ? typeof artifacts.summary === "string" && artifacts.summary
        ? artifacts.summary
        : null
      : null
  const testPlanArtifact = step.kind === "test_plan" ? stepArtifactTestPlan(artifacts.test_plan) : null
  const adversarialReviewArtifact = step.kind === "adversarial_review" ? stepArtifactAdversarialReview(artifacts.adversarial_review_iterations) : null
  const securityReviewArtifact = step.kind === "security_review" ? stepArtifactSecurityReview(artifacts.security_review_iterations) : null
  const coworkerReviewArtifact = step.kind === "coworker_review" ? stepArtifactCoworkerReview(artifacts.coworker_review_iterations) : null
  const visualReviewArtifactsForRun = (run: JobRun) =>
    step.kind === "visual_review"
      ? stepArtifactVisualReview(artifacts.visual_review_iterations, { stepId: step.id, runId: run.id, iteration: step.iteration })
      : null

  return (
    <div className="border-b border-border bg-surface last:border-b-0">
      <button
        aria-expanded={open}
        className="flex w-full items-center justify-between gap-3 px-3 py-2 text-left hover:bg-surface-subtle focus:outline-none focus-visible:ring-2 focus-visible:ring-brand"
        onClick={() => setOpen((current) => !current)}
        type="button"
      >
        <span className="flex min-w-0 items-center gap-2">
          <span className="w-6 shrink-0 text-right font-mono text-xs text-text-subtle">{numberLabel}.</span>
          <span className="truncate text-sm font-medium text-text-primary">{stepDisplayName}</span>
        </span>
        <span className="flex shrink-0 items-center gap-2">
          {displayStatus ? <StatusPill state={displayStatus} /> : null}
          <span aria-hidden="true" className="text-text-subtle">
            {open ? "-" : "+"}
          </span>
        </span>
      </button>
      {open ? (
        <div className="border-t border-border bg-surface-inset p-3">
          <div className="flex flex-wrap items-center gap-2 text-xs text-text-muted">
            <span>STEP-{step.id}</span>
            <span>{metadataLabel || step.kind}</span>
            {step.placement?.projected_target_label ? (
              <SmallPill>
                <TargetGraphLink jobId={payload.job.id} prefix={prefix} targetLabel={step.placement.projected_target_label} workflowId={workflowId}>
                  Target {step.placement.projected_target_label}
                </TargetGraphLink>
              </SmallPill>
            ) : null}
            {step.placement?.admission ? <SmallPill>Placement waiting</SmallPill> : null}
            {step.loop_id ? <span>{t("step_metadata_iteration", { n: step.iteration ?? 1 })}</span> : null}
            {activeRun && step.state !== activeRun.state ? <SmallPill>{t("step_state_display", { state: step.state.replaceAll("_", " ") })}</SmallPill> : null}
            {step.latest ? <SmallPill>{t("step_latest")}</SmallPill> : null}
            <span>
              <RelativeTimestamp value={step.started_at || step.created_at} />
            </span>
            {step.finished_at ? <span>{formatDuration(step.started_at, step.finished_at)}</span> : null}
          </div>
          {activeRun ? <ActiveRunBanner run={activeRun} /> : null}
          <StepPlacementPanel defaultOpen={diagnosticRelevant} jobId={payload.job.id} prefix={prefix} step={step} workflowId={workflowId} />
          {cancellationNotice ? <CancellationNotice message={cancellationNotice} /> : null}
          {prepareFailure ? <PrepareFailurePanel failure={prepareFailure} /> : null}
          {workflowWarningsForDisplay(step).map((warning) => (
            <WarningPanel command={command} jobId={payload.job.id} key={warning.id} warning={warning} />
          ))}
          <StepOutcomePanel payload={payload} step={step} />
          {step.details ? <StepDetailsSection jobId={payload.job.id} prefix={prefix} step={step} workflowId={workflowId} /> : null}
          {step.runs_truncated ? (
            <Notice className="mt-3 px-2 py-1 text-xs" tone="warning">
              {t("step_runs_truncated", { displayed: step.runs_displayed || runs.length, total: step.runs_total || runs.length })}
            </Notice>
          ) : null}
          {runs.length > 0 ? (
            <div className="mt-3 space-y-2">
              {runs.map((run, idx) => (
                <RunRow
                  active={activeRun?.id === run.id}
                  agentic={agentic}
                  command={command}
                  key={run.id}
                  payload={payload}
                  prefix={prefix}
                  redundantStatus={isRedundantRunStatus(step, run)}
                  redundantTiming={isRedundantRunTiming(step, run)}
                  run={run}
                  stepAdversarialReviewArtifact={idx === 0 ? adversarialReviewArtifact : null}
                  stepSecurityReviewArtifact={idx === 0 ? securityReviewArtifact : null}
                  stepCoworkerReviewArtifact={idx === 0 ? coworkerReviewArtifact : null}
                  stepSummaryArtifact={idx === 0 ? summaryArtifact : null}
                  stepTestPlanArtifact={idx === 0 ? testPlanArtifact : null}
                  stepVisualReviewArtifact={visualReviewArtifactsForRun(run)}
                  targetLabel={step.placement?.projected_target_label || null}
                  workflowId={workflowId}
                />
              ))}
            </div>
          ) : (
            <Text className="mt-2 text-xs" muted>
              {t("section_no_runs")}
            </Text>
          )}
        </div>
      ) : null}
    </div>
  )
}

function collectorDecisionLabel(step: JobStep, workflowId: number, payload: JobDetailPayload, t: (key: string) => string) {
  if (step.kind !== "grader_collect" && step.kind !== "preflight_grader_collect") return null
  if (step.state !== "failed" || !payload.actions.recovery_decision) return null
  if (payload.actions.recovery_decision.evidence.source_workflow_id !== workflowId) return null
  if (payload.actions.recovery_decision.kind === "grader_loop_no_progress") return t("grader_loop_decision_stopped")
  return t("grader_loop_decision_continued")
}

function CancellationNotice({ message }: { message: string }) {
  return (
    <div className="mt-2 rounded border border-amber-200 bg-amber-50 px-3 py-2 text-xs text-amber-900 dark:border-amber-900/60 dark:bg-amber-950/30 dark:text-amber-100">
      <span className="font-semibold">Cancelled:</span> {message}
    </div>
  )
}

function stepCancellationNotice(step: JobStep) {
  if (step.state !== "cancelled") return null

  const details = objectDetails(step.details)
  const sourceKind = stringValue(details.cancelled_source_step_kind)
  const rawSourceStepId = details.cancelled_source_step_id
  const sourceStepId = typeof rawSourceStepId === "number" || typeof rawSourceStepId === "string" ? String(rawSourceStepId) : null
  const reason = stringValue(details.cancelled_reason) || stringValue(details.reason) || stringValue(details.cancel_reason)
  const workflowState = stringValue(details.cancelled_workflow_state)

  if (sourceKind || sourceStepId) {
    const source = [sourceKind ? humanize(sourceKind) : null, sourceStepId ? `STEP-${sourceStepId}` : null].filter(Boolean).join(" ")
    return `parent workflow ${workflowState || "ended"} after ${source}; ${humanize(reason || "terminal workflow cleanup")}.`
  }

  if (reason) return humanize(reason)
  return "parent workflow ended before this step could run."
}

// PLACEMENT/WORKER/STORAGE/source-ref/cache/dependency rows are execution
// locality trivia, not outcome — compressed into one collapsible cluster
// instead of a prominent always-visible panel. `defaultOpen` keeps it
// expanded for steps where that trivia is actually diagnostic (active,
// failed, retried, or otherwise flagged relevant by the caller).
function StepPlacementPanel({
  step,
  jobId,
  prefix,
  workflowId,
  defaultOpen
}: {
  step: JobStep
  jobId: number
  prefix: string
  workflowId: number
  defaultOpen: boolean
}) {
  const { t } = useT("jobs")
  const placement = step.placement
  const dependencies = step.dependencies
  if (!placement && !dependencies) return null

  const rows: Array<[string, ReactNode]> = []
  rows.push(["Step", `STEP-${step.id}`])
  if (placement?.projected_target_label)
    rows.push([
      "Target",
      <TargetGraphLink jobId={jobId} prefix={prefix} targetLabel={placement.projected_target_label} workflowId={workflowId}>
        <code className="font-mono">{placement.projected_target_label}</code>
      </TargetGraphLink>
    ])
  if (placement?.policy) rows.push(["Placement", humanize(placement.policy)])
  if (placement?.source_snapshot?.source_sha) rows.push(["Source", <code className="font-mono">{shortSha(placement.source_snapshot.source_sha)}</code>])
  if (placement?.source_snapshot?.source_ref) rows.push(["Source ref", <code className="font-mono">{placement.source_snapshot.source_ref}</code>])
  if (placement?.worker_hostname) rows.push(["Worker", placement.worker_hostname])
  if (placement?.worker_storage_key) rows.push(["Storage", placement.worker_storage_key])
  if (placement?.prepare_cache) rows.push(["Prepare cache", prepareCacheLabel(placement.prepare_cache)])
  if (placement?.admission) rows.push(["Admission", admissionLabel(placement.admission)])
  if (dependencies?.depends_on_step_ids?.length) rows.push(["Waits for", dependencies.depends_on_step_ids.map((id) => `STEP-${id}`).join(", ")])
  if (dependencies?.barrier_progress)
    rows.push(["Barrier", `${dependencies.barrier_progress.completed}/${dependencies.barrier_progress.total} dependencies complete`])

  return (
    <details className="mt-2" open={defaultOpen}>
      <summary className="cursor-pointer select-none text-xs text-text-muted hover:text-text-primary">{t("step_execution_details_toggle")}</summary>
      <Surface className="mt-2" padding="sm" variant="panel">
        <DescriptionList.Root density="compact">
          {rows.map(([label, value]) => (
            <DescriptionList.Item descriptionClassName="break-words text-xs" key={label} label={label}>
              {value}
            </DescriptionList.Item>
          ))}
        </DescriptionList.Root>
      </Surface>
    </details>
  )
}

function prepareCacheLabel(cache: Record<string, unknown>) {
  const status = stringDetail(cache.status) || stringDetail(cache.source)
  const hit = booleanDetail(cache.hit)
  if (hit !== null) return hit ? "hit" : "miss"
  return status ? humanize(status) : "unknown"
}

function admissionLabel(admission: Record<string, unknown>) {
  const reason = stringDetail(admission.reason)
  const retryAt = stringDetail(admission.retry_at)
  return [reason ? humanize(reason) : "blocked", retryAt ? `retry ${formatDiagnosticTime(retryAt)}` : null].filter(Boolean).join(" - ")
}

function StepSummaryPanel({ summary, onClose }: { summary: string; onClose: () => void }) {
  const { t } = useT("jobs")
  return (
    <section className={artifactPanelClass()}>
      <ArtifactPanelHeader onClose={onClose}>{t("artifact_header_summary")}</ArtifactPanelHeader>
      <div className="overflow-auto p-3 max-md:min-h-0 max-md:flex-1">
        <Markdown className="chat-prose text-sm text-gray-700 dark:text-gray-300" text={summary} />
      </div>
    </section>
  )
}

function StepTestPlanPanel({ testPlan, onClose }: { testPlan: { steps: string[]; notes: string | null }; onClose: () => void }) {
  const { t } = useT("jobs")
  return (
    <section className={artifactPanelClass()}>
      <ArtifactPanelHeader onClose={onClose}>{t("artifact_header_test_plan")}</ArtifactPanelHeader>
      <div className="overflow-auto p-3 max-md:min-h-0 max-md:flex-1">
        {testPlan.steps.length > 0 ? (
          <ol className="min-w-0 max-w-full list-decimal space-y-1 pl-5 text-sm text-gray-700 dark:text-gray-300">
            {testPlan.steps.map((step, index) => (
              <li className="min-w-0 break-words [overflow-wrap:anywhere]" key={`${index}-${step}`}>
                {step}
              </li>
            ))}
          </ol>
        ) : null}
        {testPlan.notes ? <Markdown className="chat-prose mt-3 text-sm text-gray-700 dark:text-gray-300" text={testPlan.notes} /> : null}
      </div>
    </section>
  )
}

export function StepAdversarialReviewPanel({ iterations, onClose }: { iterations: JobAdversarialReviewIteration[]; onClose: () => void }) {
  return <StepTextReviewPanel iterations={iterations} kind="adversarial_review" onClose={onClose} />
}

export function StepSecurityReviewPanel({ iterations, onClose }: { iterations: JobSecurityReviewIteration[]; onClose: () => void }) {
  return <StepTextReviewPanel iterations={iterations} kind="security_review" onClose={onClose} />
}

export function StepCoworkerReviewPanel({
  iterations,
  onClose,
  contributions = []
}: {
  iterations: JobCoworkerReviewIteration[]
  onClose: () => void
  contributions?: ReviewContribution[]
}) {
  const { t } = useT("jobs")
  return (
    <section aria-label={t("coworker_review_panel_accessibility")} className={artifactPanelClass()}>
      <ArtifactPanelHeader onClose={onClose}>{t("artifact_header_coworker_review")}</ArtifactPanelHeader>
      <div className="divide-y divide-border overflow-auto max-md:min-h-0 max-md:flex-1">
        {iterations.map((iteration) => (
          <div className="space-y-3 p-3" key={`${iteration.run_id || "legacy"}-${iteration.iteration}`}>
            {(() => {
              const contribution = matchingReviewContribution(contributions, "evidence", {
                targetType: iteration.reviewer?.type || undefined
              })
              return contribution ? renderReviewContribution(contribution, iteration) : null
            })()}
            {(() => {
              const contribution = matchingReviewContribution(contributions, "audit", {
                targetType: iteration.reviewer?.type || undefined
              })
              return contribution && iteration.persistence_receipt ? renderReviewContribution(contribution, iteration.persistence_receipt) : null
            })()}
            <div className="flex flex-wrap items-center gap-2">
              <h5 className="text-xs font-semibold uppercase text-text-muted">{t("coworker_review_round", { n: iteration.iteration })}</h5>
              <SmallPill>{t(`coworker_review_verdict_${iteration.verdict}`)}</SmallPill>
              {iteration.review_evidence?.state === "stale" ? <SmallPill tone="warning">{t("coworker_review_stale")}</SmallPill> : null}
            </div>
            <p className="text-sm font-medium text-text-primary">{iteration.reviewer?.label || t("coworker_review_unknown_reviewer")}</p>
            <p className="text-xs text-text-secondary">
              {t("coworker_review_provider_model", {
                provider: iteration.reviewer?.provider || iteration.review_evidence?.provider || "—",
                model: iteration.reviewer?.model || iteration.review_evidence?.model || t("coworker_review_default_model")
              })}
            </p>
            {iteration.critique ? <Markdown className="chat-prose text-sm text-text-secondary" text={iteration.critique} /> : null}
            <dl className="grid gap-2 text-xs sm:grid-cols-2">
              <div>
                <dt className="font-medium text-text-muted">{t("coworker_review_revisions")}</dt>
                <dd className="break-all text-text-secondary">
                  {shortSha(iteration.review_evidence?.reviewed_base_sha || "")} → {shortSha(iteration.review_evidence?.reviewed_head_sha || "")}
                </dd>
              </div>
              <div>
                <dt className="font-medium text-text-muted">{t("coworker_review_diff_hash")}</dt>
                <dd className="break-all text-text-secondary">{iteration.review_evidence?.canonical_diff_sha256 || "—"}</dd>
              </div>
              <div>
                <dt className="font-medium text-text-muted">{t("coworker_review_memory")}</dt>
                <dd className="text-text-secondary">
                  {iteration.memory_persistence?.state || "—"}
                  {iteration.memory_persistence?.persisted_commit_sha ? ` · ${shortSha(iteration.memory_persistence.persisted_commit_sha)}` : ""}
                </dd>
              </div>
              <div>
                <dt className="font-medium text-text-muted">{t("coworker_review_context")}</dt>
                <dd className="text-text-secondary">
                  {iteration.review_context_manifest
                    ? t("coworker_review_context_safe", { count: Object.keys(iteration.review_context_manifest).length })
                    : "—"}
                </dd>
              </div>
              <div>
                <dt className="font-medium text-text-muted">{t("coworker_review_cost")}</dt>
                <dd className="text-text-secondary">{iteration.cost_usd == null ? "—" : formatCurrency(iteration.cost_usd)}</dd>
              </div>
              <div>
                <dt className="font-medium text-text-muted">{t("coworker_review_repair_response")}</dt>
                <dd className="text-text-secondary">{iteration.repair_response || "—"}</dd>
              </div>
            </dl>
            {iteration.review_evidence?.terminal_failure_code || iteration.memory_persistence?.error_code ? (
              <Notice tone="danger">{iteration.review_evidence?.terminal_failure_code || iteration.memory_persistence?.error_code}</Notice>
            ) : null}
            {iteration.operator_links?.journal || iteration.operator_links?.restricted_context ? (
              <div className="flex flex-wrap gap-2">
                {iteration.operator_links.journal ? (
                  <a className={buttonClasses("secondary")} href={iteration.operator_links.journal} target="_blank" rel="noreferrer">
                    {t("coworker_review_open_journal")}
                  </a>
                ) : null}
                {iteration.operator_links.restricted_context ? (
                  <a className={buttonClasses("secondary")} href={iteration.operator_links.restricted_context} target="_blank" rel="noreferrer">
                    {t("coworker_review_inspect_evidence")}
                  </a>
                ) : null}
              </div>
            ) : null}
          </div>
        ))}
      </div>
    </section>
  )
}

function StepTextReviewPanel({
  iterations,
  kind,
  onClose
}: {
  iterations: JobAdversarialReviewIteration[]
  kind: "adversarial_review" | "security_review"
  onClose: () => void
}) {
  const { t } = useT("jobs")
  const lastIndex = iterations.length - 1
  return (
    <section className={artifactPanelClass()}>
      <ArtifactPanelHeader onClose={onClose}>{t(`artifact_header_${kind}`)}</ArtifactPanelHeader>
      <div className="divide-y divide-gray-200 overflow-auto max-md:min-h-0 max-md:flex-1 dark:divide-gray-700">
        {iterations.map((iteration, index) => {
          const isFinal = index === lastIndex
          const isApproved = iteration.verdict === "approved"
          const isSkipped = iteration.verdict === "skipped"
          const verdictLabel = t(`${kind}_verdict_${iteration.verdict}`)
          return (
            <div className="p-3" key={iteration.iteration}>
              <div className="flex items-center gap-2">
                <h5 className="text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{t(`${kind}_round`, { n: iteration.iteration })}</h5>
                <SmallPill tone={isFinal ? (isApproved || isSkipped ? "success" : "warning") : "neutral"}>{verdictLabel}</SmallPill>
              </div>
              {iteration.aggregate ? (
                <details className="mt-2 text-sm">
                  <summary className="cursor-pointer text-gray-600 dark:text-gray-300">
                    {t("review_panel_members", { count: iteration.members?.length || 0 })} ·{" "}
                    {t("review_panel_consensus", { rule: panelConsensusLabel(iteration.consensus, t) })}
                    {iteration.vote_breakdown ? (
                      <span className="mt-1 block text-xs">
                        {t("review_panel_vote_breakdown", {
                          approved: iteration.vote_breakdown.approved,
                          needsWork: iteration.vote_breakdown.needs_work,
                          skipped: iteration.vote_breakdown.skipped,
                          count: iteration.vote_breakdown.required_approvals
                        })}
                      </span>
                    ) : null}
                  </summary>
                  <div className="mt-2 space-y-2">
                    {(iteration.members || []).map((member, memberIndex) => (
                      <div
                        className="border-l-2 border-gray-200 pl-3 dark:border-gray-700"
                        key={`${member.provider}-${member.model || "default"}-${memberIndex}`}
                      >
                        <div className="flex flex-wrap items-center gap-2 text-xs font-medium text-gray-700 dark:text-gray-300">
                          <span>
                            {member.provider}
                            {member.model ? ` / ${member.model}` : ""}
                          </span>
                          {member.verdict ? <SmallPill>{t(`${kind}_verdict_${member.verdict}`)}</SmallPill> : null}
                        </div>
                        {member.critique ? <Markdown className="chat-prose mt-1 text-sm text-gray-700 dark:text-gray-300" text={member.critique} /> : null}
                      </div>
                    ))}
                    {(iteration.dropped_members || []).map((member, memberIndex) => (
                      <p className="text-xs text-gray-500 dark:text-gray-400" key={`dropped-${member.provider}-${memberIndex}`}>
                        {t("review_panel_member_dropped", { member: member.model ? `${member.provider} / ${member.model}` : member.provider })}
                      </p>
                    ))}
                    {(iteration.non_blocking_findings || []).length > 0 ? (
                      <div className="pt-1">
                        <p className="text-xs font-semibold text-gray-600 dark:text-gray-300">{t("review_panel_non_blocking")}</p>
                        {(iteration.non_blocking_findings || []).map((finding, findingIndex) => (
                          <Markdown
                            className="chat-prose mt-1 text-sm text-gray-700 dark:text-gray-300"
                            key={`${finding.provider}-${findingIndex}`}
                            text={`${finding.provider}${finding.model ? ` / ${finding.model}` : ""}: ${finding.critique}`}
                          />
                        ))}
                      </div>
                    ) : null}
                  </div>
                </details>
              ) : (
                <Markdown className="chat-prose mt-2 text-sm text-gray-700 dark:text-gray-300" text={iteration.critique} />
              )}
            </div>
          )
        })}
      </div>
    </section>
  )
}

function panelConsensusLabel(consensus: JobAdversarialReviewIteration["consensus"], t: (key: string, options?: Record<string, unknown>) => string) {
  if (typeof consensus === "string") return consensus.replaceAll("_", " ")
  if (consensus && typeof consensus.at_least === "number") return t("review_panel_at_least", { count: consensus.at_least })
  return t("review_panel_configured_rule")
}

export function StepVisualReviewPanel({ iterations, onClose }: { iterations: JobVisualReviewIteration[]; onClose: () => void }) {
  const { t } = useT("jobs")
  const lastIndex = iterations.length - 1
  return (
    <section className={artifactPanelClass()}>
      <ArtifactPanelHeader onClose={onClose}>{t("artifact_header_visual_review")}</ArtifactPanelHeader>
      <div className="divide-y divide-gray-200 overflow-auto max-md:min-h-0 max-md:flex-1 dark:divide-gray-700">
        {iterations.map((iteration, index) => {
          const isFinal = index === lastIndex
          const isApproved = iteration.verdict === "approved"
          const isSkipped = iteration.verdict === "skipped"
          const verdictLabel = isApproved
            ? t("visual_review_verdict_approved")
            : isSkipped
              ? t("visual_review_verdict_skipped")
              : t("visual_review_verdict_needs_work")
          return (
            <div className="p-3" key={iteration.iteration}>
              <div className="flex items-center gap-2">
                <h5 className="text-xs font-semibold uppercase text-gray-500 dark:text-gray-400">{t("visual_review_round", { n: iteration.iteration })}</h5>
                <SmallPill tone={isFinal ? (isApproved || isSkipped ? "success" : "warning") : "neutral"}>{verdictLabel}</SmallPill>
              </div>
              <Markdown className="chat-prose mt-2 text-sm text-gray-700 dark:text-gray-300" text={iteration.critique} />
              {iteration.artifacts.length > 0 ? (
                <div className="mt-3 grid gap-3 md:grid-cols-2">
                  {iteration.artifacts.map((artifact) =>
                    artifact.image_url ? (
                      <figure className={surfaceClasses("panel", "sm")} key={artifact.type}>
                        <a href={artifact.image_url} rel="noreferrer" target="_blank">
                          <img
                            alt={artifact.title || t("visual_review_screenshot_alt")}
                            className="max-h-80 w-full rounded object-contain"
                            src={artifact.image_url}
                          />
                        </a>
                        <figcaption className="mt-2 text-xs text-text-muted">
                          {artifact.title || t("visual_review_screenshot_alt")}
                          {artifact.target_name || artifact.provider_key ? (
                            <span className="mt-1 block">
                              {t("visual_review_evidence_target", {
                                target: artifact.target_name || artifact.provider_key,
                                generation: artifact.screen_generation ?? t("visual_review_evidence_generation_unknown")
                              })}
                            </span>
                          ) : null}
                        </figcaption>
                      </figure>
                    ) : null
                  )}
                </div>
              ) : null}
            </div>
          )
        })}
      </div>
    </section>
  )
}

function PrepareFailurePanel({ failure }: { failure: PrepareFailure }) {
  const { t } = useT("jobs")
  const status = prepareFailureStatus(failure, t)

  return (
    <Notice className="mt-2 p-3 text-xs" tone="warning">
      <div className="font-semibold">{failure.soft ? t("prepare_failure_soft_title") : t("prepare_failure_hard_title")}</div>
      {failure.soft ? (
        <p className="mt-1">
          {t("prepare_failure_soft_body")} <code className="font-mono">{t("prepare_failure_soft_syrus_yml")}</code>{" "}
          <code className="font-mono">{t("prepare_failure_soft_prepare")}</code> {t("prepare_failure_soft_suffix")}
        </p>
      ) : null}
      <DescriptionList.Root className="mt-2" density="compact">
        <DescriptionList.Item descriptionClassName="break-words font-mono text-xs text-warning-text" label={t("prepare_failure_command")}>
          {failure.command || "-"}
        </DescriptionList.Item>
        <DescriptionList.Item descriptionClassName="break-words font-mono text-xs text-warning-text" label={t("prepare_failure_workdir")}>
          {failure.workdir || "-"}
        </DescriptionList.Item>
        <DescriptionList.Item descriptionClassName="text-xs text-warning-text" label={t("prepare_failure_status_label")}>
          {status}
        </DescriptionList.Item>
      </DescriptionList.Root>
      {failure.output_tail ? <CodeSurface code={failure.output_tail} className="mt-3" maxHeightClassName="max-h-64" /> : null}
    </Notice>
  )
}

const WARNING_SEVERITY_CLASSES: Record<string, string> = {
  high: "border-red-200 bg-red-50 text-red-900 dark:border-red-900/70 dark:bg-red-950/40 dark:text-red-200",
  medium: "border-amber-200 bg-amber-50 text-amber-900 dark:border-amber-900/70 dark:bg-amber-950/40 dark:text-amber-200",
  low: "border-gray-200 bg-gray-50 text-gray-900 dark:border-gray-700 dark:bg-gray-900 dark:text-gray-200"
}

// Generic — rendering is driven entirely by kind/title/evidence/suggested_prompt,
// with no per-kind branching, so new WorkflowWarning kinds need zero new
// frontend code. See config/syrus_docs/workflow_warnings.md.
function WarningPanel({ warning, jobId, command }: { warning: WorkflowWarning; jobId: number; command: ReturnType<typeof useJobCommand> }) {
  const { t } = useT("jobs")
  const [promptExpanded, setPromptExpanded] = useState(false)
  const [prompt, setPrompt] = useState(warning.suggested_prompt || "")
  const severityClass = WARNING_SEVERITY_CLASSES[warning.severity] || WARNING_SEVERITY_CLASSES.medium
  const filePath = `/api/v1/app/jobs/${jobId}/workflow_warnings/${warning.id}/file_job`
  const dismissPath = `/api/v1/app/jobs/${jobId}/workflow_warnings/${warning.id}/dismiss`
  const reviewRetryPath = `/api/v1/app/jobs/${jobId}/workflow_warnings/${warning.id}/retry_review`
  const reviewSkipPath = `/api/v1/app/jobs/${jobId}/workflow_warnings/${warning.id}/skip_review`
  const reviewRecovery = warning.kind === "post_implementation_review_failed"
  const resolved = warning.state !== "pending"
  const resolution = stringValue(objectDetails(warning.evidence).resolution)
  const resolvedLabel =
    reviewRecovery && resolution === "retry_succeeded"
      ? t("warning_review_retry_succeeded")
      : reviewRecovery && resolution === "skipped"
        ? t("warning_review_skipped")
        : t("warning_resolved")

  return (
    <section className={`mt-2 rounded-[var(--radius-panel)] border border-[length:var(--border-width)] p-3 text-xs ${severityClass}`}>
      <div className="flex min-w-0 flex-col items-start gap-2 sm:flex-row sm:items-center sm:justify-between">
        <div className="min-w-0 break-words font-semibold">{warning.title}</div>
        <SmallPill className="max-w-full break-words" wrap>
          {humanize(warning.kind)}
        </SmallPill>
      </div>
      {warning.evidence != null ? <CodeSurface code={stringify(warning.evidence)} className="mt-2" maxHeightClassName="max-h-48" /> : null}
      {resolved ? (
        <div className="mt-3">
          <TonePill tone="green">{resolvedLabel}</TonePill>
        </div>
      ) : warning.created_job_id ? (
        <p className="mt-2">{t("warning_already_filed")}</p>
      ) : (
        <div className="mt-3">
          {warning.suggested_prompt ? (
            <>
              <button className="flex items-center gap-1 underline" onClick={() => setPromptExpanded((current) => !current)} type="button">
                {promptExpanded ? t("warning_hide_prompt") : t("warning_edit_prompt")}
              </button>
              {promptExpanded ? (
                <textarea
                  aria-label={t("warning_prompt_label")}
                  className="mt-1 w-full rounded border border-gray-300 p-2 font-mono text-2xs text-gray-900 dark:border-gray-600 dark:bg-gray-900 dark:text-gray-100"
                  onChange={(event) => setPrompt(event.target.value)}
                  rows={5}
                  value={prompt}
                />
              ) : null}
            </>
          ) : null}
          <div className="mt-2 flex gap-2">
            {reviewRecovery ? (
              <Button disabled={command.isPending} onClick={() => command.mutate({ method: "post", path: reviewRetryPath })} variant="primary">
                {t("warning_retry_review")}
              </Button>
            ) : null}
            {warning.suggested_prompt ? (
              <Button
                disabled={command.isPending || !prompt.trim()}
                onClick={() => command.mutate({ method: "post", path: filePath, body: { prompt } })}
                variant="primary"
              >
                {t("warning_file_fix_job")}
              </Button>
            ) : null}
            <Button
              disabled={command.isPending}
              onClick={() => command.mutate({ method: "post", path: reviewRecovery ? reviewSkipPath : dismissPath })}
              variant="secondary"
            >
              {reviewRecovery ? t("warning_skip_review") : t("warning_dismiss")}
            </Button>
          </div>
        </div>
      )}
    </section>
  )
}

function RunRow({
  run,
  payload,
  command,
  prefix,
  active = false,
  agentic = true,
  redundantStatus = false,
  redundantTiming = false,
  stepSummaryArtifact = null,
  stepTestPlanArtifact = null,
  stepAdversarialReviewArtifact = null,
  stepSecurityReviewArtifact = null,
  stepCoworkerReviewArtifact = null,
  stepVisualReviewArtifact = null,
  targetLabel = null,
  workflowId
}: {
  run: JobRun
  payload: JobDetailPayload
  command: ReturnType<typeof useJobCommand>
  prefix: string
  active?: boolean
  agentic?: boolean
  redundantStatus?: boolean
  redundantTiming?: boolean
  stepSummaryArtifact?: string | null
  stepTestPlanArtifact?: { steps: string[]; notes: string | null } | null
  stepAdversarialReviewArtifact?: JobAdversarialReviewIteration[] | null
  stepSecurityReviewArtifact?: JobSecurityReviewIteration[] | null
  stepCoworkerReviewArtifact?: JobCoworkerReviewIteration[] | null
  stepVisualReviewArtifact?: JobVisualReviewIteration[] | null
  targetLabel?: string | null
  workflowId: number
}) {
  const { t } = useT("jobs")
  const diagnosticRun = isDiagnosticRelevantRun(run)
  const hasMeaningfulArtifact = Boolean(
    stepSummaryArtifact ||
    stepTestPlanArtifact ||
    stepAdversarialReviewArtifact ||
    stepSecurityReviewArtifact ||
    stepCoworkerReviewArtifact ||
    stepVisualReviewArtifact ||
    run.agent_diff_present ||
    run.step_agent_diff_present ||
    run.test_failure_summary
  )
  // Non-agentic happy-path runs (prepare, format, grader, pr_open, ...) have
  // nothing to inspect but a log stream — fold the Transcript action into
  // the same collapsed execution-details cluster as the agent metadata line
  // instead of giving it equal billing with real artifact buttons.
  const deemphasizeTranscript = !agentic && !diagnosticRun && !hasMeaningfulArtifact && run.job_log_count > 0
  const showAgentMetadataInline = agentic || diagnosticRun
  const agentMetadataLine = (
    <>
      {run.agent_provider || t("run_agent_fallback")} · {t("run_turns", { count: run.agent_turns ?? 0 })} · {run.job_log_count}{" "}
      {t("run_log_line", { count: run.job_log_count })} · {run.cost_usd == null ? "-" : formatCurrency(run.cost_usd)}
    </>
  )
  const [gradeLogOpen, setGradeLogOpen] = useState(false)
  const [artifactView, setArtifactView] = useState<
    "transcript" | "diff" | "step_diff" | "summary" | "test_plan" | "adversarial_review" | "security_review" | "coworker_review" | "visual_review" | null
  >(null)
  const [transcriptPage, setTranscriptPage] = useState(1)
  const [fullDiff, setFullDiff] = useState(false)
  const transcriptSequenceRef = useRef<number | undefined>(undefined)
  const [liveTranscriptLogs, setLiveTranscriptLogs] = useState<JobRunArtifactsPayload["logs"]>(undefined)
  const isRunArtifactView = artifactView === "transcript" || artifactView === "diff" || artifactView === "step_diff"
  const gradeLog = useMutation({
    mutationFn: (path: string) => fetchJobGradeLog(path),
    onSuccess: () => {
      setArtifactView(null)
      setGradeLogOpen(true)
    }
  })
  const artifacts = useQuery({
    queryKey: ["job_run_artifacts", String(payload.job.id), String(run.id), artifactView, transcriptPage, fullDiff],
    queryFn: async () => {
      const payload = await fetchJobRunArtifacts(
        run.app_artifacts_path,
        artifactView === "diff" ? "agent_diff" : artifactView === "step_diff" ? "step_agent_diff" : "transcript",
        transcriptPage,
        artifactView === "transcript" && transcriptPage === 1 ? transcriptSequenceRef.current : undefined,
        fullDiff
      )
      if (artifactView === "transcript" && transcriptPage === 1) {
        setLiveTranscriptLogs((current) => {
          if (transcriptSequenceRef.current == null) return payload.logs
          return mergeTranscriptLogs(current, payload.logs)
        })
        if (payload.logs_max_sequence != null) transcriptSequenceRef.current = payload.logs_max_sequence
      }
      return payload
    },
    enabled: isRunArtifactView,
    staleTime: 0,
    refetchInterval: artifactView === "transcript" && transcriptPage === 1 && isActiveState(run.state) ? 2000 : false
  })
  const artifactsLoading = isRunArtifactView && artifacts.isFetching && !artifacts.data

  function showArtifacts(view: "transcript" | "diff" | "step_diff") {
    setGradeLogOpen(false)
    setFullDiff(false)
    if (view === "transcript") {
      transcriptSequenceRef.current = undefined
      setLiveTranscriptLogs(undefined)
      setTranscriptPage(1)
    }
    setArtifactView((current) => (current === view ? null : view))
  }

  function toggleStepArtifact(view: "summary" | "test_plan" | "adversarial_review" | "security_review" | "coworker_review" | "visual_review") {
    setGradeLogOpen(false)
    setArtifactView((current) => (current === view ? null : view))
  }

  function showGradeLog(path: string) {
    setArtifactView(null)
    if (gradeLogOpen) {
      setGradeLogOpen(false)
    } else if (gradeLog.data) {
      setGradeLogOpen(true)
    } else {
      gradeLog.mutate(path)
    }
  }

  return (
    <Surface className={`rounded ${active ? "border-brand/30 ring-1 ring-brand/20" : ""}`} padding="sm">
      <div className="space-y-3">
        <div className="min-w-0">
          <div className="flex flex-wrap items-center gap-2">
            <span className="font-medium text-text-primary">{t("run_number", { id: run.id })}</span>
            {redundantStatus && !diagnosticRun ? null : <StatusPill state={run.state} />}
            {run.rate_limited ? <SmallPill>{t("run_rate_limited")}</SmallPill> : null}
          </div>
          <PluginBacklinks type="run" id={run.id} />
          {showAgentMetadataInline ? (
            <p className="mt-1 text-xs text-text-muted">{agentMetadataLine}</p>
          ) : (
            <details className="mt-1 text-xs text-text-muted">
              <summary className="cursor-pointer select-none hover:text-text-primary">{t("run_execution_details_toggle")}</summary>
              <div className="mt-2 space-y-2">
                <p>{agentMetadataLine}</p>
                {deemphasizeTranscript ? (
                  <Button disabled={artifactsLoading} onClick={() => showArtifacts("transcript")} variant="secondary">
                    {artifactsLoading && artifactView === "transcript" ? t("run_loading") : t("run_transcript")}
                  </Button>
                ) : null}
              </div>
            </details>
          )}
          {redundantTiming && !diagnosticRun ? null : (
            <p className="mt-1 flex flex-wrap items-center gap-1 text-xs text-text-muted">
              {run.started_at ? (
                <>
                  <span>{t("run_started_at")}</span>
                  <RelativeTimestamp value={run.started_at} />
                </>
              ) : (
                <span>{t("run_not_started")}</span>
              )}
              {run.finished_at ? (
                <>
                  <span>·</span>
                  <span>{t("run_finished_at")}</span>
                  <RelativeTimestamp value={run.finished_at} />
                  <span>({formatDuration(run.started_at, run.finished_at)})</span>
                </>
              ) : null}
            </p>
          )}
          {run.agent_summary ? <Markdown className="chat-prose mt-2 text-sm text-text-muted" text={run.agent_summary} /> : null}
          {run.skill_source ? (
            <p className="mt-1 text-xs text-text-muted">
              {t("run_skill_source")} {run.skill_source === "repo_override" ? t("run_skill_source_repo_override") : t("run_skill_source_built_in")}
              {run.skill_resolved_path ? ` (${run.skill_resolved_path})` : ""}
              {run.skill_resolved_class ? ` (${run.skill_resolved_class})` : ""}
            </p>
          ) : null}
          {run.health_snapshots.at(-1) ? (
            <p className="mt-2 text-xs text-text-muted">
              {t("run_health")} {run.health_snapshots.at(-1)?.health_status || "unknown"}{" "}
              {run.health_snapshots.at(-1)?.hint ? `- ${run.health_snapshots.at(-1)?.hint}` : ""}
            </p>
          ) : null}
          {run.failure_classification ? (
            <p className="mt-1 text-xs text-text-muted">
              {t("run_failure_label")} {humanize(run.failure_classification.classification)} ·{" "}
              {run.failure_classification.retryable ? t("run_classification_retryable") : t("run_classification_not_retryable")}
              {run.failure_classification.reason ? ` - ${run.failure_classification.reason}` : ""}
            </p>
          ) : null}
          {targetLabel && (run.state === "failed" || run.state === "cancelled" || run.state === "skipped" || run.failure_classification) ? (
            <p className="mt-1 text-xs">
              <TargetGraphLink jobId={payload.job.id} prefix={prefix} targetLabel={targetLabel} workflowId={workflowId}>
                Open target graph neighborhood
              </TargetGraphLink>
            </p>
          ) : null}
          {run.run_diagnostic?.present ? (
            <p className="mt-1 text-xs text-warning-text">
              {t("run_diagnostic_captured")} <RelativeTimestamp value={run.run_diagnostic.created_at} />
              {run.run_diagnostic.error_message ? `: ${run.run_diagnostic.error_message}` : ""}
            </p>
          ) : null}
          {run.test_failure_summary ? <TestFailureSummary prefix={prefix} summary={run.test_failure_summary} /> : null}
          {run.command_spans_truncated ? (
            <p className="mt-1 text-xs text-warning-text">
              {t("run_command_spans_truncated", {
                displayed: run.command_spans_displayed || run.command_spans?.length || 0,
                total: run.command_spans_total || run.command_spans?.length || 0
              })}
            </p>
          ) : null}
        </div>
        <div className="flex flex-wrap justify-end gap-2">
          {run.job_log_count > 0 && !deemphasizeTranscript ? (
            <Button disabled={artifactsLoading} onClick={() => showArtifacts("transcript")} variant="secondary">
              {artifactsLoading && artifactView === "transcript" ? t("run_loading") : t("run_transcript")}
            </Button>
          ) : null}
          {stepSummaryArtifact !== null ? (
            <Button onClick={() => toggleStepArtifact("summary")} variant="secondary">
              {t("step_btn_summary")}
            </Button>
          ) : null}
          {stepTestPlanArtifact !== null ? (
            <Button onClick={() => toggleStepArtifact("test_plan")} variant="secondary">
              {t("step_btn_test_plan")}
            </Button>
          ) : null}
          {stepAdversarialReviewArtifact !== null ? (
            <Button onClick={() => toggleStepArtifact("adversarial_review")} variant="secondary">
              {t("step_btn_adversarial_review")}
            </Button>
          ) : null}
          {stepSecurityReviewArtifact !== null ? (
            <Button onClick={() => toggleStepArtifact("security_review")} variant="secondary">
              {t("step_btn_security_review")}
            </Button>
          ) : null}
          {stepCoworkerReviewArtifact !== null ? (
            <Button onClick={() => toggleStepArtifact("coworker_review")} variant="secondary">
              {t("step_btn_coworker_review")}
            </Button>
          ) : null}
          {stepVisualReviewArtifact !== null ? (
            <Button onClick={() => toggleStepArtifact("visual_review")} variant="secondary">
              {t("step_btn_visual_review")}
            </Button>
          ) : null}
          {run.agent_diff_present ? (
            <Button disabled={artifactsLoading} onClick={() => showArtifacts("diff")} variant="secondary">
              {artifactsLoading && artifactView === "diff" ? t("run_loading") : t("run_diff")}
            </Button>
          ) : null}
          {run.step_agent_diff_present && !(run.agent_diff_present && run.step_diff_matches_diff) ? (
            <Button disabled={artifactsLoading} onClick={() => showArtifacts("step_diff")} variant="secondary">
              {artifactsLoading && artifactView === "step_diff" ? t("run_loading") : t("run_step_diff")}
            </Button>
          ) : null}
          {run.can_stop ? (
            <CommandButton command={command} input={{ method: "post", path: run.app_stop_path }} tone="danger">
              {t("run_stop")}
            </CommandButton>
          ) : null}
          {run.can_diagnose ? (
            <CommandButton command={command} input={{ method: "post", path: run.app_diagnose_path }} tone="secondary">
              {t("run_diagnose")}
            </CommandButton>
          ) : null}
          {run.can_resume ? (
            <CommandButton command={command} input={{ method: "post", path: payload.paths.app_resume_path, body: { source_run_id: run.id } }} tone="secondary">
              {t("run_resume")}
            </CommandButton>
          ) : null}
          {run.app_grade_log_path ? (
            <Button disabled={gradeLog.isPending} onClick={() => showGradeLog(run.app_grade_log_path!)} variant="secondary">
              {gradeLog.isPending ? t("run_loading_log") : t("run_grade_log")}
            </Button>
          ) : null}
        </div>
      </div>
      {artifacts.isError ? (
        <Text className="mt-3 text-xs" tone="danger">
          {errorMessage(artifacts.error, t("run_artifacts_error"))}
        </Text>
      ) : null}
      {isRunArtifactView && artifacts.data ? (
        <RunArtifactsPanel
          agentic={agentic}
          onClose={() => setArtifactView(null)}
          onLoadFullDiff={() => setFullDiff(true)}
          onTranscriptPageChange={(page) => {
            transcriptSequenceRef.current = undefined
            setLiveTranscriptLogs(undefined)
            setTranscriptPage(page)
          }}
          payload={
            artifactView === "transcript" && transcriptPage === 1 && liveTranscriptLogs ? { ...artifacts.data, logs: liveTranscriptLogs } : artifacts.data
          }
          view={artifactView as "transcript" | "diff" | "step_diff"}
        />
      ) : null}
      {artifactView === "summary" && stepSummaryArtifact ? <StepSummaryPanel onClose={() => setArtifactView(null)} summary={stepSummaryArtifact} /> : null}
      {artifactView === "test_plan" && stepTestPlanArtifact ? (
        <StepTestPlanPanel onClose={() => setArtifactView(null)} testPlan={stepTestPlanArtifact} />
      ) : null}
      {artifactView === "adversarial_review" && stepAdversarialReviewArtifact ? (
        <StepAdversarialReviewPanel iterations={stepAdversarialReviewArtifact} onClose={() => setArtifactView(null)} />
      ) : null}
      {artifactView === "security_review" && stepSecurityReviewArtifact ? (
        <StepSecurityReviewPanel iterations={stepSecurityReviewArtifact} onClose={() => setArtifactView(null)} />
      ) : null}
      {artifactView === "coworker_review" && stepCoworkerReviewArtifact ? (
        <StepCoworkerReviewPanel contributions={payload.review_contributions} iterations={stepCoworkerReviewArtifact} onClose={() => setArtifactView(null)} />
      ) : null}
      {artifactView === "visual_review" && stepVisualReviewArtifact ? (
        <StepVisualReviewPanel iterations={stepVisualReviewArtifact} onClose={() => setArtifactView(null)} />
      ) : null}
      {gradeLog.isError ? (
        <Text className="mt-3 text-xs" tone="danger">
          {errorMessage(gradeLog.error, t("run_grade_log_error"))}
        </Text>
      ) : null}
      {gradeLogOpen && gradeLog.data ? <RunGradeLogPanel onClose={() => setGradeLogOpen(false)} payload={gradeLog.data} /> : null}
    </Surface>
  )
}

function TestFailureSummary({ prefix, summary }: { prefix: string; summary: RunTestFailureSummary }) {
  const { t } = useT("jobs")
  const acceptedAsKnownFlaky = summary.accepted_failure_reason === "known_flaky_failure"
  const toneClasses = acceptedAsKnownFlaky
    ? "border-warning-border bg-warning-surface text-warning-text"
    : "border-danger-border bg-danger-surface text-danger-text"

  return (
    <div className={`mt-2 rounded border p-2 text-xs ${toneClasses}`} data-testid="run-test-failure-summary">
      <p className="font-semibold">{t("run_test_failure_count", { count: summary.failed_count })}</p>
      {acceptedAsKnownFlaky ? <p className="mt-1">{t("run_test_failure_known_flaky")}</p> : null}
      {summary.base_retry_status === "not_configured" ? <p className="mt-1">{t("run_test_failure_brr_not_configured")}</p> : null}
      {summary.base_retry_status === "unavailable" ? <p className="mt-1">{t("run_test_failure_brr_unavailable")}</p> : null}
      <ul className="mt-1 space-y-0.5">
        {summary.failures.map((failure, index) => (
          <li className="truncate" key={index}>
            {failure.app_path ? (
              <Link className="hover:underline" to={withRoutePrefix(failure.app_path, prefix)}>
                <TestFailureLabel failure={failure} />
              </Link>
            ) : (
              <TestFailureLabel failure={failure} />
            )}
          </li>
        ))}
      </ul>
      {summary.omitted_count > 0 ? <p className="mt-1">{t("run_test_failure_more", { count: summary.omitted_count })}</p> : null}
    </div>
  )
}

function TestFailureLabel({ failure }: { failure: RunTestFailureSummary["failures"][number] }) {
  return (
    <>
      {failure.file_path || failure.suite_name ? <span className="font-mono">{failure.file_path || failure.suite_name}</span> : null}
      {failure.name ? (
        <span>
          {failure.file_path || failure.suite_name ? " — " : ""}
          {failure.name}
        </span>
      ) : null}
    </>
  )
}

// Diffs in the workflow tab are read-only inspection artifacts, not a review
// surface -- comment threads and "Submit feedback" belong to the Review
// Workspace and Source tabs (see DiffReviewFeedback.tsx), so this panel never
// wires up useDiffReviewFeedback.
function RunArtifactsPanel({
  agentic,
  payload,
  view,
  onClose,
  onLoadFullDiff,
  onTranscriptPageChange
}: {
  agentic: boolean
  payload: Awaited<ReturnType<typeof fetchJobRunArtifacts>>
  view: "transcript" | "diff" | "step_diff"
  onClose: () => void
  onLoadFullDiff: () => void
  onTranscriptPageChange: (page: number) => void
}) {
  const { t } = useT("jobs")
  const diffViewerClass = "max-md:flex max-md:min-h-0 max-md:flex-1 max-md:flex-col"

  if (view === "diff") {
    return (
      <section className={artifactPanelClass()}>
        <ArtifactPanelHeader onClose={onClose}>{t("artifact_header_diff")}</ArtifactPanelHeader>
        {payload.agent_diff ? (
          <AgentDiff
            className={diffViewerClass}
            diff={payload.agent_diff}
            onLoadFileContext={payload.head_ref ? (file) => fetchJobSourceFileContent(payload.job_id, payload.head_ref!, file.path) : undefined}
            showFileHeaders
          />
        ) : (
          <p className="p-3 text-sm text-text-muted">{t("artifact_no_diff")}</p>
        )}
        {payload.agent_diff_truncated ? <TruncatedDiffNotice onLoadFullDiff={onLoadFullDiff} /> : null}
      </section>
    )
  }

  if (view === "step_diff") {
    return (
      <section className={artifactPanelClass()}>
        <ArtifactPanelHeader onClose={onClose}>{t("artifact_header_step_diff")}</ArtifactPanelHeader>
        {payload.step_agent_diff ? (
          <AgentDiff
            className={diffViewerClass}
            diff={payload.step_agent_diff}
            onLoadFileContext={payload.head_ref ? (file) => fetchJobSourceFileContent(payload.job_id, payload.head_ref!, file.path) : undefined}
            showFileHeaders
          />
        ) : (
          <p className="p-3 text-sm text-text-muted">{t("artifact_no_diff")}</p>
        )}
        {payload.step_agent_diff_truncated ? <TruncatedDiffNotice onLoadFullDiff={onLoadFullDiff} /> : null}
      </section>
    )
  }

  return (
    <section className={artifactPanelClass()}>
      <ArtifactPanelHeader onClose={onClose}>{t("artifact_header_transcript")}</ArtifactPanelHeader>
      {payload.logs && payload.logs.length > 0 ? (
        <RunTranscriptLogs agentic={agentic} logs={payload.logs} />
      ) : (
        <p className="p-3 text-sm text-text-muted">{t("artifact_no_transcript")}</p>
      )}
      <TranscriptPagination
        hasOlder={payload.logs_has_older || false}
        onPageChange={onTranscriptPageChange}
        page={payload.logs_page || 1}
        totalPages={payload.logs_total_pages || 1}
      />
    </section>
  )
}

function TruncatedDiffNotice({ onLoadFullDiff }: { onLoadFullDiff: () => void }) {
  const { t } = useT("jobs")
  return (
    <div className="flex items-center justify-between gap-3 p-3 text-xs text-warning-text">
      <p>{t("artifact_diff_truncated")}</p>
      <button className="shrink-0 underline hover:no-underline" onClick={onLoadFullDiff} type="button">
        {t("artifact_diff_load_full")}
      </button>
    </div>
  )
}

function RunGradeLogPanel({ payload, onClose }: { payload: Awaited<ReturnType<typeof fetchJobGradeLog>>; onClose: () => void }) {
  const { t } = useT("jobs")
  return (
    <section className={artifactPanelClass()}>
      <ArtifactPanelHeader onClose={onClose}>
        {payload.name || t("run_number", { id: payload.run_id })} {t("artifact_grade_log_title")}
      </ArtifactPanelHeader>
      <div className="max-md:min-h-0 max-md:flex-1 max-md:max-h-none" data-testid="run-grade-log-stream">
        <CodeSurface
          code={payload.contents}
          copyLabel={t("artifact_grade_log_title")}
          maxHeightClassName="max-h-96 max-md:min-h-0 max-md:flex-1 max-md:max-h-none"
        >
          <AnsiText text={payload.contents} />
        </CodeSurface>
      </div>
    </section>
  )
}

function ArtifactPanelHeader({ children, onClose }: { children: ReactNode; onClose: () => void }) {
  const { t } = useT("jobs")
  return (
    <div className="flex shrink-0 items-center justify-between gap-3 border-b border-border px-3 py-2">
      <h4 className="text-xs font-semibold uppercase text-text-muted">{children}</h4>
      <button
        aria-label={t("artifact_close")}
        className="hidden rounded p-2 text-text-muted hover:bg-surface-subtle hover:text-text-primary max-md:block"
        onClick={onClose}
        type="button"
      >
        <CloseIcon className="h-5 w-5" />
      </button>
    </div>
  )
}
