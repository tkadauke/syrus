import { exampleById, expectCardField, expectCatalogExamples } from "../../../../../spec/support/toolCardAssertions"
import { render, screen } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import { toolCardContextForExample, type ToolCardContext, type ToolCardRenderer } from "@app/pluginToolCards"
import { normalizedToolCardParsedResult } from "../toolRendering"
import retryJobCard, { examples as retryJobExamples } from "./retry_job"
import baseRefreshRetryJobCard from "./base_refresh_retry_job"
import runVisualReviewCard from "../../../../../plugins/browser/app/frontend/tool_cards/run_visual_review"
import runVisualDiffCard from "../../../../../plugins/browser/app/frontend/tool_cards/run_visual_diff"
import delegateIssueCard from "./delegate_issue"
import checkJobMergeabilityCard from "./check_job_mergeability"
import pauseLandingQueueCard from "./pause_landing_queue"
import resumeLandingQueueCard from "./resume_landing_queue"
import adminCleanupWorkspaceCard from "./admin_cleanup_workspace"
import adminClearGithubCacheCard from "./admin_clear_github_cache"
import adminPausePollingCard from "./admin_pause_polling"
import adminUnpausePollingCard from "./admin_unpause_polling"
import adminPauseRunsCard, { examples as adminPauseRunsExamples } from "./admin_pause_runs"
import adminUnpauseRunsCard from "./admin_unpause_runs"
import adminPauseUserSchedulingCard from "./admin_pause_user_scheduling"
import adminUnpauseUserSchedulingCard from "./admin_unpause_user_scheduling"
import adminReapStaleRunsCard from "./admin_reap_stale_runs"
import adminRefreshInstallationsCard from "./admin_refresh_installations"
import rerunCiRepairCard, { examples as rerunCiRepairExamples } from "./rerun_ci_repair"
import markCiRepairNoopCard from "./mark_ci_repair_noop"
import overrideLandingBlockerOnceCard, { examples as overrideLandingBlockerOnceExamples } from "./override_landing_blocker_once"
import forceLandingRecheckCard from "./force_landing_recheck"
import cancelStaleWorkCard from "./cancel_stale_work"
import holdJobCard from "./hold_job"
import reenqueueWorkCard from "./reenqueue_work"
import repairQueueAffinityCard, { examples as repairQueueAffinityExamples } from "./repair_queue_affinity"
import wakeLandingQueueCard from "./wake_landing_queue"
import wakeProviderAdmissionCard from "./wake_provider_admission"
import clearProviderCircuitCard, { examples as clearProviderCircuitExamples } from "./clear_provider_circuit"
import repairProviderCircuitEvidenceCard from "./repair_provider_circuit_evidence"
import adminKillProcessCard, { examples as adminKillProcessExamples } from "./admin_kill_process"
import adminRetryStepCard from "./admin_retry_step"
import adoptCurrentPrHeadCard, { examples as adoptCurrentPrHeadExamples } from "./adopt_current_pr_head"
import replacePrBranchWithWorkflowOutputCard, { examples as replacePrBranchExamples } from "./replace_pr_branch_with_workflow_output"
import retryFromCurrentPrBranchCard, { examples as retryFromCurrentPrBranchExamples } from "./retry_from_current_pr_branch"
import reconcileJobStateCard from "./reconcile_job_state"

// Parity guard for the pending-action tool card family (the pending-action tool-card work /
// Each card is a thin re-export of ../pendingActionToolCard, so
// the per-shape behavior is covered once in pendingActionToolCard.test.tsx;
// what can still silently rot here is the tool-name binding (a copy/paste
// slip registers a card the sidecar never dispatches to), plus the wiring
// from each module through to the shared parser.
//
// This file exports no ToolCardRenderer of its own; pluginToolCards.tsx
// excludes *.test.tsx from its card glob, so it is never discovered.
const CARDS: Array<[string, ToolCardRenderer]> = [
  ["retry_job", retryJobCard],
  ["base_refresh_retry_job", baseRefreshRetryJobCard],
  ["run_visual_review", runVisualReviewCard],
  ["run_visual_diff", runVisualDiffCard],
  ["delegate_issue", delegateIssueCard],
  ["check_job_mergeability", checkJobMergeabilityCard],
  ["pause_landing_queue", pauseLandingQueueCard],
  ["resume_landing_queue", resumeLandingQueueCard],
  ["admin_cleanup_workspace", adminCleanupWorkspaceCard],
  ["admin_clear_github_cache", adminClearGithubCacheCard],
  ["admin_pause_polling", adminPausePollingCard],
  ["admin_unpause_polling", adminUnpausePollingCard],
  ["admin_pause_runs", adminPauseRunsCard],
  ["admin_unpause_runs", adminUnpauseRunsCard],
  ["admin_pause_user_scheduling", adminPauseUserSchedulingCard],
  ["admin_unpause_user_scheduling", adminUnpauseUserSchedulingCard],
  ["admin_reap_stale_runs", adminReapStaleRunsCard],
  ["admin_refresh_installations", adminRefreshInstallationsCard],
  ["rerun_ci_repair", rerunCiRepairCard],
  ["mark_ci_repair_noop", markCiRepairNoopCard],
  ["override_landing_blocker_once", overrideLandingBlockerOnceCard],
  ["force_landing_recheck", forceLandingRecheckCard],
  ["cancel_stale_work", cancelStaleWorkCard],
  ["hold_job", holdJobCard],
  ["reenqueue_work", reenqueueWorkCard],
  ["repair_queue_affinity", repairQueueAffinityCard],
  ["wake_landing_queue", wakeLandingQueueCard],
  ["wake_provider_admission", wakeProviderAdmissionCard],
  ["clear_provider_circuit", clearProviderCircuitCard],
  ["repair_provider_circuit_evidence", repairProviderCircuitEvidenceCard],
  ["admin_kill_process", adminKillProcessCard],
  ["admin_retry_step", adminRetryStepCard],
  ["adopt_current_pr_head", adoptCurrentPrHeadCard],
  ["replace_pr_branch_with_workflow_output", replacePrBranchWithWorkflowOutputCard],
  ["retry_from_current_pr_branch", retryFromCurrentPrBranchCard],
  ["reconcile_job_state", reconcileJobStateCard]
]

function context(toolName: string, parsedResult: unknown): ToolCardContext {
  return { toolName, resultBody: "", resultError: false, parsedResult }
}

describe("pending action tool card family", () => {
  it("registers distinct tool names", () => {
    const names = CARDS.map(([, card]) => card.toolName)
    expect(new Set(names).size).toBe(CARDS.length)
  })

  it.each(CARDS)("%s registers under its exact MCP tool name", (name, card) => {
    expect(card.toolName).toBe(name)
  })

  it.each(CARDS)("%s falls back to null for a malformed payload", (name, card) => {
    expect(card.collapsedSummary?.(context(name, { oops: true }))).toBeNull()
    expect(card.renderExpanded(context(name, { oops: true }))).toBeNull()
  })

  it.each(CARDS)("%s falls back to null for a non-object payload", (name, card) => {
    expect(card.collapsedSummary?.(context(name, "not json"))).toBeNull()
    expect(card.renderExpanded(context(name, "not json"))).toBeNull()
  })

  it("registers every visual-review state for the landing blocker override card", () => {
    expectCatalogExamples(overrideLandingBlockerOnceExamples, [
      "pending_override",
      "applied_override",
      "validation_error",
      "missing_input"
    ])
  })

  it("registers every retry Job state for visual review", () => {
    expectCatalogExamples(retryJobExamples, ["single_pending", "bulk_pending", "retry_started", "ineligible", "missing_input"])
  })

  it("registers every visual-review state for the queue affinity repair card", () => {
    expectCatalogExamples(repairQueueAffinityExamples, ["pending_repair", "validation_error", "missing_input"])
  })

  it("registers reviewable retry-from-current-PR-branch states", () => {
    expectCatalogExamples(retryFromCurrentPrBranchExamples, ["pending_retry", "dry_run_evidence", "missing_input"])
  })

  it.each([
    [
      "text content",
      { content: [{ type: "text", text: JSON.stringify({ pending_action_id: 504, state: "pending", message: "Repair RUN-9876?" }) }], structured_content: null }
    ],
    ["structured content", { content: [], structured_content: { pending_action_id: 504, state: "pending", message: "Repair RUN-9876?" } }]
  ])("renders queue affinity request links and Markdown reason from a normalized %s envelope", (_label, envelope) => {
    const cardContext = {
      ...context("repair_queue_affinity", normalizedToolCardParsedResult(envelope)),
      input: { job_id: 4222, run_id: 9876, reason: "Worker is **offline**." }
    }

    render(<>{repairQueueAffinityCard.renderExpanded(cardContext)}</>)

    expect(screen.getByRole("link", { name: "JOB-4222" })).toHaveAttribute("href", "/jobs/4222")
    expect(screen.getByRole("link", { name: "RUN-9876" })).toHaveAttribute("href", "/admin/runs/9876/transcript")
    expect(screen.getByText("offline", { selector: "strong" })).toBeInTheDocument()
  })

  it("preserves queue affinity request details in a structured error state", () => {
    render(
      <>
        {repairQueueAffinityCard.renderExpanded({
          ...context("repair_queue_affinity", { error: "invalid_request", message: "The Run is no longer queued." }),
          input: { job_id: 4222, run_id: 9876, reason: "Worker is **offline**." }
        })}
      </>
    )

    expect(screen.getByText("invalid_request")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "JOB-4222" })).toHaveAttribute("href", "/jobs/4222")
    expect(screen.getByRole("link", { name: "RUN-9876" })).toHaveAttribute("href", "/admin/runs/9876/transcript")
    expect(screen.getByText("offline", { selector: "strong" })).toBeInTheDocument()
  })

  it("labels every unavailable queue affinity request field when input is missing", () => {
    render(<>{repairQueueAffinityCard.renderExpanded(context("repair_queue_affinity", { pending_action_id: 505, state: "pending" }))}</>)

    for (const field of ["Job", "Run", "Reason"]) expectCardField(field, "Not provided")
  })

  it.each([
    [
      "text content",
      { content: [{ type: "text", text: JSON.stringify({ pending_action_id: 601, state: "pending", message: "Failing: https://ci.example.test/run/1" }) }] }
    ],
    ["structured content", { content: [], structured_content: { pending_action_id: 601, state: "pending", message: "Failing: https://ci.example.test/run/1" } }]
  ])("renders complete CI repair input from a normalized %s envelope", (_label, envelope) => {
    render(
      <>
        {rerunCiRepairCard.renderExpanded({
          ...context("rerun_ci_repair", normalizedToolCardParsedResult(envelope)),
          input: exampleById(rerunCiRepairExamples, "pending_repair").input
        })}
      </>
    )

    expect(screen.getByRole("link", { name: "JOB-4201" })).toHaveAttribute("href", "/jobs/4201")
    expect(screen.getByText("codex")).toBeInTheDocument()
    expect(screen.getByText("Enabled")).toBeInTheDocument()
    expect(screen.getByText("Disabled")).toBeInTheDocument()
    expect(screen.getByText("first repair", { selector: "strong" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "https://ci.example.test/run/1" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Show more" })).toBeInTheDocument()
  })

  it("renders effective defaults for required-only CI repair input", () => {
    const example = exampleById(rerunCiRepairExamples, "required_only")
    render(<>{rerunCiRepairCard.renderExpanded(toolCardContextForExample(rerunCiRepairCard.toolName, example))}</>)

    expect(screen.getByText("Enabled")).toBeInTheDocument()
    expect(screen.getByText("Disabled")).toBeInTheDocument()
    expectCardField("Agent provider", "Not provided")
    expectCardField("Instructions", "Not provided")
  })

  it("preserves CI repair details in errors and labels wholly missing input", () => {
    render(<>{rerunCiRepairCard.renderExpanded(toolCardContextForExample(rerunCiRepairCard.toolName, exampleById(rerunCiRepairExamples, "validation_error")))}</>)
    expect(screen.getByText("invalid_request")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "JOB-4201" })).toHaveAttribute("href", "/jobs/4201")
    expect(screen.getByText("manual review", { selector: "strong" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "https://ci.example.test/help/repairs" })).toBeInTheDocument()

    render(<>{rerunCiRepairCard.renderExpanded(toolCardContextForExample(rerunCiRepairCard.toolName, exampleById(rerunCiRepairExamples, "missing_input")))}</>)
    for (const field of ["Job", "Agent provider", "Clear handled SHA", "Override repeated SHA", "Reason", "Instructions"]) {
      expectCardField(field, "Not provided")
    }
  })

  it("registers every CI repair rerun catalog state", () => {
    expectCatalogExamples(rerunCiRepairExamples, ["pending_repair", "required_only", "validation_error", "missing_input"])
  })

  it("wires a standard-shape tool through to the shared card", () => {
    const parsedResult = {
      pending_confirmation_id: 501,
      pending_action_id: 501,
      state: "pending",
      message: "Rebase JOB-322 onto main?"
    }

    expect(retryJobCard.collapsedSummary?.(context("retry_job", parsedResult))).toBe("Rebase JOB-322 onto main?")
    render(<>{retryJobCard.renderExpanded(context("retry_job", parsedResult))}</>)
    expect(screen.getByText("Pending action #501")).toBeInTheDocument()
    expect(screen.getByText("pending")).toBeInTheDocument()
  })

  it("wires a bulk-shape tool through to the shared card", () => {
    const parsedResult = {
      pending_action_group_id: 88,
      pending_action_id: 501,
      pending_confirmation_id: 501,
      state: "pending",
      member_count: 3,
      message: "Kill 3 processes?"
    }

    expect(adminKillProcessCard.collapsedSummary?.(context("admin_kill_process", parsedResult))).toBe("Kill 3 processes? · 3 actions")
    render(<>{adminKillProcessCard.renderExpanded(context("admin_kill_process", parsedResult))}</>)
    expect(screen.getByText("Pending action group #88")).toBeInTheDocument()
    expect(screen.getByText("3 actions")).toBeInTheDocument()
  })

  it("publishes catalog examples for linked targets, long Markdown, and tool errors", () => {
    expectCatalogExamples(adminKillProcessExamples, ["bulk_process_targets"])
    expectCatalogExamples(clearProviderCircuitExamples, ["long_markdown_evidence"])
    expectCatalogExamples(adminPauseRunsExamples, ["provider_error"])

    const processContext = toolCardContextForExample("admin_kill_process", exampleById(adminKillProcessExamples, "bulk_process_targets"))
    render(<>{adminKillProcessCard.renderExpanded(processContext)}</>)
    expect(screen.getByRole("link", { name: "41" })).toHaveAttribute("href", "/admin/processes/41")
    expect(screen.getByRole("link", { name: "43" })).toHaveAttribute("href", "/admin/processes/43")

    const circuitContext = toolCardContextForExample("clear_provider_circuit", exampleById(clearProviderCircuitExamples, "long_markdown_evidence"))
    render(<>{clearProviderCircuitCard.renderExpanded(circuitContext)}</>)
    expect(screen.getByRole("link", { name: "7" })).toHaveAttribute("href", "/admin/users/7")
    expect(screen.getAllByRole("button", { name: "Show more" }).length).toBeGreaterThan(0)

    const errorContext = toolCardContextForExample("admin_pause_runs", exampleById(adminPauseRunsExamples, "provider_error"))
    render(<>{adminPauseRunsCard.renderExpanded(errorContext)}</>)
    expect(screen.getByText("failed")).toBeInTheDocument()
    expect(screen.getByText(/Run control is temporarily unavailable/)).toBeInTheDocument()
  })

  it("wires a dry-run-evidence tool through to the shared card", () => {
    const parsedResult = {
      action: "adopt_current_pr_head",
      job_id: 4222,
      evidence: {
        remote_sha: "abc123abc123abc123",
        workflow_local_sha: "def456def456def456",
        base_sha: "111222111222111222",
        diff_summary: { available: true, files: ["app/models/job.rb"] }
      }
    }

    expect(adoptCurrentPrHeadCard.collapsedSummary?.(context("adopt_current_pr_head", parsedResult))).toBe("Dry run: adopt_current_pr_head for JOB-4222")
    render(<>{adoptCurrentPrHeadCard.renderExpanded(context("adopt_current_pr_head", parsedResult))}</>)
    expect(screen.getByText("Adopt current pr head")).toBeInTheDocument()
    expect(screen.getAllByRole("link", { name: /JOB-4222/ })).toHaveLength(2)
    for (const link of screen.getAllByRole("link", { name: /JOB-4222/ })) expect(link).toHaveAttribute("href", "/jobs/4222")
    expect(screen.getByText("1 changed file")).toBeInTheDocument()
  })

  it("registers reviewable adopt-current-PR-head catalog states", () => {
    expectCatalogExamples(adoptCurrentPrHeadExamples, ["dry_run_evidence", "pending_input_fallback", "structured_error", "empty_result"])
  })

  it.each([
    ["dry_run_evidence", "Dry run"],
    ["pending_input_fallback", "pending"],
    ["structured_error", "invalid_base"]
  ])("renders the %s adopt-current-PR-head catalog fixture", (id, expected) => {
    const example = adoptCurrentPrHeadExamples.find((candidate) => candidate.id === id)
    if (!example) throw new Error(`missing fixture: ${id}`)

    const card = adoptCurrentPrHeadCard.renderExpanded(toolCardContextForExample(adoptCurrentPrHeadCard.toolName, example))
    expect(card).not.toBeNull()
    render(<>{card}</>)
    expect(screen.getByText(expected)).toBeInTheDocument()
  })

  it("keeps the completed empty-result fixture on the generic fallback path", () => {
    const example = adoptCurrentPrHeadExamples.find((candidate) => candidate.id === "empty_result")
    if (!example) throw new Error("missing empty fixture")

    expect(adoptCurrentPrHeadCard.renderExpanded(toolCardContextForExample(adoptCurrentPrHeadCard.toolName, example))).toBeNull()
  })

  it("keeps the long pending catalog summary to one bounded line", () => {
    const example = adoptCurrentPrHeadExamples.find((candidate) => candidate.id === "pending_input_fallback")
    if (!example) throw new Error("missing pending fixture")

    const summary = adoptCurrentPrHeadCard.collapsedSummary?.(toolCardContextForExample(adoptCurrentPrHeadCard.toolName, example))
    expect(summary).toHaveLength(160)
    expect(summary).not.toContain("\n")
    expect(summary).toMatch(/…$/)
  })

  it("wires the destructive dry-run tool through to the shared card", () => {
    const parsedResult = {
      action: "replace_pr_branch_with_workflow_output",
      job_id: 4222,
      evidence: { remote_sha: "abc123abc123abc123", diff_summary: { available: true, files: [] } },
      destructive_confirmation: "REPLACE PR BRANCH"
    }

    render(<>{replacePrBranchWithWorkflowOutputCard.renderExpanded(context("replace_pr_branch_with_workflow_output", parsedResult))}</>)
    expect(screen.getByText("REPLACE PR BRANCH")).toBeInTheDocument()
  })

  it("registers reviewable PR-branch replacement states", () => {
    expectCatalogExamples(replacePrBranchExamples, ["dry_run_evidence", "pending_replacement", "structured_error"])
  })

  it("warns that a pending replacement force-pushes the PR branch", () => {
    const example = replacePrBranchExamples.find((candidate) => candidate.id === "pending_replacement")
    if (!example) throw new Error("missing pending replacement fixture")

    render(<>{replacePrBranchWithWorkflowOutputCard.renderExpanded(toolCardContextForExample(replacePrBranchWithWorkflowOutputCard.toolName, example))}</>)
    expect(screen.getByText("Destructive action")).toBeInTheDocument()
    expect(screen.getByText(/force-push the workflow output/)).toBeInTheDocument()
    expect(screen.getByText("REPLACE PR BRANCH")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: /JOB-4222/ })).toHaveAttribute("href", "/jobs/4222")
    expect(screen.getByRole("link", { name: /WF-26123/ })).toHaveAttribute("href", "/jobs/4222?tab=workflows#workflow-26123")
  })

  it("surfaces the structured confirmation error message", () => {
    const example = replacePrBranchExamples.find((candidate) => candidate.id === "structured_error")
    if (!example) throw new Error("missing structured error fixture")

    render(<>{replacePrBranchWithWorkflowOutputCard.renderExpanded(toolCardContextForExample(replacePrBranchWithWorkflowOutputCard.toolName, example))}</>)
    expect(screen.getByText("missing_destructive_confirmation")).toBeInTheDocument()
    expect(screen.getByText("destructive_confirmation must be exactly REPLACE PR BRANCH")).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "syrus/direct-322" })).toHaveAttribute("href", "https://github.com/acme/widgets/tree/syrus%2Fdirect-322")
    expect(screen.getByRole("link", { name: "abc123abc123abc123abc123abc123abc123abcd" })).toHaveAttribute(
      "href",
      "https://github.com/acme/widgets/commit/abc123abc123abc123abc123abc123abc123abcd"
    )
  })

  it("renders a provider-normalized pending envelope with its destructive warning", () => {
    const parsedResult = normalizedToolCardParsedResult({
      content: [
        {
          type: "text",
          text: JSON.stringify({ pending_action_id: 501, pending_confirmation_id: 501, state: "pending", message: "Replace the PR branch?" })
        }
      ]
    })

    render(
      <>
        {replacePrBranchWithWorkflowOutputCard.renderExpanded({
          ...context("replace_pr_branch_with_workflow_output", parsedResult),
          input: { job_id: 4222, workflow_id: 26123, destructive_confirmation: "REPLACE PR BRANCH", dry_run: false }
        })}
      </>
    )
    expect(screen.getByText("Replace the PR branch?")).toBeInTheDocument()
    expect(screen.getByText("Destructive action")).toBeInTheDocument()
  })
})
