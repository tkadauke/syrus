import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render as renderView, screen, within, waitFor } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import type { JobDetailPayload } from "../../api/jobs"
import { jobDetailPayload } from "../../test/app/jobPayloads"
import { RecoveryCard } from "./RecoveryCard"

function render(view: React.ReactElement, overrides: unknown = { candidates: [], denied_reviews: [] }) {
  const client = new QueryClient({ defaultOptions: { queries: { staleTime: Infinity, retry: false } } })
  client.setQueryData(["workflow-outcome-overrides", jobDetailPayload().job.id], overrides)
  return renderView(<QueryClientProvider client={client}>{view}</QueryClientProvider>)
}

function command() {
  return { mutate: vi.fn(), isPending: false } as unknown as Parameters<typeof RecoveryCard>[0]["command"]
}

function payload(actions: Partial<JobDetailPayload["actions"]>, job: Record<string, unknown> = {}) {
  const base = jobDetailPayload() as JobDetailPayload
  return { ...base, job: { ...base.job, state: "failed" as const, ...job }, actions: { ...base.actions, can_write: true, retry_agent_options: [], ...actions } }
}

describe("RecoveryCard", () => {
  it.each(["Retry with codex", "Last check failed (invalid_credentials). Verify your credentials. Check codex credentials and retry once"])(
    "lets the full operator choice wrap and submits its bound retry — %s",
    (label) => {
      const control = command()
      const option = { path: "/retry?choice=bound", choice: "bound", label }
      const data = payload({
        recovery_decision: {
          kind: "undeclared",
          recommended_action: "operator_only",
          mode: "operator_only",
          explanation: "Turn limit reached",
          evidence: { source_workflow_id: 2 }
        },
        agent_retries: [option]
      })
      render(<RecoveryCard command={control} payload={data} />)
      const button = screen.getByRole("button", { name: option.label })
      expect(button).toHaveClass("h-auto!", "min-h-[var(--control-height-md)]", "wrap-anywhere")
      fireEvent.click(button)
      expect(control.mutate).toHaveBeenCalledWith({ method: "post", path: option.path })
    }
  )

  it("confirms closure separately from retry and binds release to the offered holder", () => {
    const control = command()
    const operations = ["close_no_change", "abandon", "hold", "release_lock"]
    const data = payload({
      recovery_decision: { kind: "no_changes_produced", mode: "closure", recommended_action: "close_no_change", explanation: "No changes", evidence: {} },
      repair_availability: Object.fromEntries(operations.map((operation) => [operation, { operation, status: "available" as const, available: true }])),
      releasable_work_unit_id: 83
    })
    render(<RecoveryCard command={control} payload={data} />)
    expect(screen.queryByText("Abandon Job")).toBeNull()
    const inlineOperations = operations.filter((operation) => operation !== "abandon")
    for (const [index, name] of ["Close as not needed", "Hold relaunches", "Release locks for WorkUnit 83"].entries()) {
      fireEvent.click(screen.getByRole("button", { name }))
      expect(control.mutate).toHaveBeenLastCalledWith({
        method: "post",
        path: `/api/v1/app/jobs/${data.job.id}/repair`,
        body: index === 2 ? { operation: "release_lock", work_unit_id: 83 } : { operation: inlineOperations[index] },
        confirm: expect.any(String)
      })
    }
  })

  it("leaves no repair row on an approved Job when only abandonment is available", () => {
    const data = payload(
      {
        recovery_decision: { kind: "no_verdict", mode: "wait", recommended_action: "wait", explanation: "", evidence: {} },
        repair_availability: { abandon: { operation: "abandon", status: "available", available: true } }
      },
      { state: "approved" }
    )
    const { container } = render(<RecoveryCard command={command()} payload={data} />)
    expect(container).toBeEmptyDOMElement()
  })

  it("does not feature abandonment even when recommended by recovery", () => {
    const data = payload({
      recovery_decision: {
        kind: "no_changes_produced",
        mode: "closure",
        recommended_action: "abandon",
        headline: "Abandon Job",
        explanation: "Cancel active work?",
        evidence: {}
      },
      repair_availability: { abandon: { operation: "abandon", status: "available", available: true } }
    })
    render(<RecoveryCard command={command()} payload={data} />)
    expect(screen.getByText("Automatic recovery stopped")).toBeInTheDocument()
    expect(screen.queryByText(/Abandon Job|Cancel active work/)).toBeNull()
  })

  it("describes hold and lock release history without exposing internal reason codes", () => {
    const actor = { actor: "Operator", actor_type: "human", origin: "UI" }
    const data = payload({
      recovery_decision: { kind: "no_changes_produced", mode: "closure", recommended_action: "close_no_change", explanation: "No changes", evidence: {} },
      recovery_timeline: [
        { ...actor, id: 1, action: "hold", reason: "scheduled_retry" },
        { ...actor, id: 2, action: "release_lock", reason: "inactive_holder" }
      ]
    })
    render(<RecoveryCard command={command()} payload={data} />)
    expect(screen.getByText("Relaunches held")).toBeVisible()
    expect(screen.getByText("Scheduled retry")).toBeVisible()
    expect(screen.getByText("Locks released")).toBeVisible()
    expect(screen.getByText("Inactive lock holder")).toBeVisible()
  })

  it("releases a hold through the existing unpause command", () => {
    const control = command()
    const data = payload({
      repair_availability: { hold: { operation: "hold", status: "hidden", available: false, reason_code: "already_paused" } }
    })
    render(<RecoveryCard command={control} payload={data} />)
    fireEvent.click(screen.getByRole("button", { name: "Unpause Job" }))
    expect(control.mutate).toHaveBeenCalledWith({ method: "post", path: `/api/v1/app/jobs/${data.job.id}/unpause` })
  })

  it("offers a hold outside failed Jobs and hides lock release without an authorized holder", () => {
    const data = payload(
      {
        repair_availability: {
          hold: { operation: "hold", status: "available", available: true },
          release_lock: { operation: "release_lock", status: "available", available: true }
        }
      },
      { state: "queued" }
    )
    render(<RecoveryCard command={command()} payload={data} />)
    expect(screen.getByRole("button", { name: "Hold relaunches" })).toBeVisible()
    expect(screen.queryByRole("button", { name: /Release locks/ })).toBeNull()
  })

  it("explains measured and excluded failures before execution metadata", () => {
    render(
      <RecoveryCard
        command={command()}
        payload={payload({
          recovery_decision: {
            kind: "grader_loop_no_progress",
            recommended_action: "repair_with_guidance",
            mode: "failed_step",
            explanation: "None of the previously failing test identities passed after repair.",
            measured_failures: ["frontend\0renders recovery"],
            inconclusive_infrastructure_failures: [{ name: "worker timeout", classification: "timeout", affected_decision: false }],
            evidence: {
              source_workflow_id: 9
            }
          },
          retry_failed_step_action: { key: "retry_failed_step", label: "Retry", path: "/retry" }
        })}
      />
    )
    expect(screen.getByText("None of the previously failing test identities passed after repair.")).toBeVisible()
    fireEvent.click(screen.getByText("Execution details"))
    expect(screen.getByText("frontend — renders recovery")).toBeVisible()
    expect(screen.getByText("worker timeout")).toBeVisible()
    expect(screen.getByText("Workflow WF-9")).toBeVisible()
  })

  it("labels an unnamed excluded infrastructure failure through i18n", () => {
    render(
      <RecoveryCard
        command={command()}
        payload={payload({
          recovery_decision: {
            kind: "infrastructure_only",
            recommended_action: "rerun_unchanged",
            mode: "failed_step",
            explanation: "No verdict.",
            inconclusive_infrastructure_failures: [{ name: null, classification: null, affected_decision: false } as never],
            evidence: {}
          },
          retry_failed_step_action: { key: "retry_failed_step", label: "Retry", path: "/retry" }
        })}
      />
    )
    fireEvent.click(screen.getByText("Execution details"))
    expect(screen.getByText("Infrastructure execution failure")).toBeVisible()
  })

  it("requires and prefills guidance for no-progress repair", () => {
    render(
      <RecoveryCard
        command={command()}
        payload={payload({
          recovery_decision: {
            kind: "grader_loop_no_progress",
            recommended_action: "repair_with_guidance",
            mode: "failed_step",
            explanation: "No progress.",
            guidance: "required",
            measured_failures: ["frontend\0assertion"],
            evidence: {}
          },
          retry_failed_step_action: { key: "retry_failed_step", label: "Retry", path: "/retry" }
        })}
      />
    )
    fireEvent.click(screen.getByRole("button", { name: "Repair with guidance" }))
    expect((screen.getByLabelText("Feedback") as HTMLTextAreaElement).value).toContain("Persistent failures to address")
    expect(screen.getByLabelText("Feedback")).toBeRequired()
  })

  it("submits repair guidance with Cmd+Enter while plain Enter remains multiline", () => {
    const recoveryCommand = command()
    render(
      <RecoveryCard
        command={recoveryCommand}
        payload={payload({
          recovery_decision: {
            kind: "measured_failure",
            recommended_action: "repair_with_guidance",
            mode: "failed_step",
            explanation: "A check failed.",
            guidance: "required",
            evidence: {}
          },
          retry_failed_step_action: { key: "retry_failed_step", label: "Retry", path: "/retry" }
        })}
      />
    )

    fireEvent.click(screen.getByRole("button", { name: "Repair with guidance" }))
    const feedback = screen.getByLabelText("Feedback")

    expect(fireEvent.keyDown(feedback, { key: "Enter" })).toBe(true)
    expect(recoveryCommand.mutate).not.toHaveBeenCalled()

    fireEvent.change(feedback, { target: { value: "   " } })
    expect(fireEvent.keyDown(feedback, { key: "Enter", metaKey: true })).toBe(false)
    expect(recoveryCommand.mutate).not.toHaveBeenCalled()

    fireEvent.change(feedback, { target: { value: "Fix the persistent assertion." } })
    expect(fireEvent.keyDown(feedback, { key: "Enter", metaKey: true })).toBe(false)
    expect(recoveryCommand.mutate).toHaveBeenCalledWith(
      { method: "post", path: "/retry", body: { retry_context: "Fix the persistent assertion." } },
      expect.any(Object)
    )
  })

  it("labels infrastructure-only recovery as an unchanged check rerun", () => {
    const recoveryCommand = command()
    render(
      <RecoveryCard
        command={recoveryCommand}
        payload={payload({
          recovery_decision: {
            kind: "infrastructure_only",
            recommended_action: "rerun_unchanged",
            mode: "failed_step",
            explanation: "No trustworthy verdict.",
            evidence: {}
          },
          recovery_action: { key: "rerun_unchanged", label: "Rerun check", path: "/retry", body: { recovery_action: "rerun_unchanged" } },
          retry_failed_step_action: { key: "retry_failed_step", label: "Retry", path: "/retry" }
        })}
      />
    )
    expect(screen.getByRole("button", { name: "Rerun check" })).toBeEnabled()
    fireEvent.click(screen.getByRole("button", { name: "Rerun check" }))
    fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Rerun check" }))
    expect(recoveryCommand.mutate).toHaveBeenCalledWith({ method: "post", path: "/retry", body: { recovery_action: "rerun_unchanged" } }, expect.any(Object))
  })

  it("hides provider selection and preserves the semantic action when answering a question", () => {
    const recoveryCommand = command()
    render(
      <RecoveryCard
        command={recoveryCommand}
        payload={payload({
          recovery_decision: {
            kind: "blocked",
            recommended_action: "answer_question",
            mode: "failed_step",
            explanation: "The agent needs an answer.",
            guidance: "required",
            evidence: { source_run_id: 42 }
          },
          recovery_action: {
            key: "answer_question",
            label: "Answer question",
            path: "/api/v1/app/agent_questions/7/answer",
            body: { answer_question: true }
          }
        })}
      />
    )

    fireEvent.click(screen.getByRole("button", { name: "Answer question" }))
    expect(screen.queryByLabelText("Agent provider")).not.toBeInTheDocument()
    fireEvent.change(screen.getByLabelText("Feedback"), { target: { value: "Use PostgreSQL." } })
    fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Answer question" }))

    expect(recoveryCommand.mutate).toHaveBeenCalledWith(
      {
        method: "post",
        path: "/api/v1/app/agent_questions/7/answer",
        body: { answers: ["Use PostgreSQL."] }
      },
      expect.any(Object)
    )
  })

  it("explains lost validated-head publication and offers the declared fresh-session retry", () => {
    render(
      <RecoveryCard
        command={command()}
        payload={payload({
          recovery_decision: {
            kind: "pr_open_validated_head_lost",
            headline: "Retry PR publication",
            recommended_action: "retry_fresh_session",
            mode: "failed_step",
            explanation: "Implementation and validation succeeded, but publication lost the validated implementation head.",
            evidence: { failure_classification: "pr_open_validated_head_lost" }
          },
          retry_failed_step_action: { key: "retry_failed_step", label: "Retry PR publication", path: "/retry" }
        })}
      />
    )

    expect(screen.getByRole("heading", { name: "Retry PR publication" })).toBeVisible()
    expect(screen.getByText(/Implementation and validation succeeded/)).toBeVisible()
    expect(screen.getByRole("button", { name: "Retry in a fresh session" })).toBeEnabled()
  })

  it("shows recovery history and disables actions without permission", () => {
    render(
      <RecoveryCard
        command={command()}
        payload={payload({
          can_write: false,
          recovery_decision: {
            kind: "measured_failure",
            recommended_action: "repair_with_guidance",
            mode: "failed_step",
            explanation: "A check failed.",
            evidence: {}
          },
          recovery_timeline: [{ id: 1, action: "retry_failed_step", actor: "Operator", actor_type: "operator", origin: "job_page" }]
        })}
      />
    )
    expect(screen.getByRole("heading", { name: "Recovery history" })).toBeVisible()
    expect(screen.getByText(/Operator · job page/)).toBeVisible()
    expect(screen.getByRole("button", { name: "Repair with guidance" })).toBeDisabled()
    expect(screen.getByText(/do not have permission/)).toBeVisible()
  })

  it("presents operator-directed recovery with an eligible implementation retry", () => {
    const recoveryCommand = command()
    render(
      <RecoveryCard
        command={recoveryCommand}
        payload={payload({
          recovery_decision: {
            kind: "undeclared",
            headline: "Operator decision needed",
            recommended_action: "operator_only",
            mode: "operator_only",
            explanation: "No recovery is declared for this failure.",
            guidance: "required",
            evidence: { source_workflow_id: 68251, failure_classification: "undeclared" }
          },
          recovery_action: null,
          retry_implementation_action: { key: "retry_implementation", label: "Retry", path: "/restart" }
        })}
      />
    )

    expect(screen.getByRole("heading", { name: "Automatic recovery stopped" })).toBeVisible()
    expect(screen.getByText(/Syrus will not retry it automatically/)).toBeVisible()
    expect(screen.getByText("Affected workflow: WF-68251")).toBeVisible()
    expect(screen.getByText("Available options")).toBeVisible()
    expect(screen.queryByText(/Recommended next step/)).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Operator decision needed" })).not.toBeInTheDocument()
    expect(screen.queryByText("This recovery action is not currently available.")).not.toBeInTheDocument()
    expect(screen.queryByText(/Decision: Operator decision needed/)).not.toBeInTheDocument()
    expect(screen.queryByRole("heading", { name: "Recovery history" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Retry with ..." }))
    expect(screen.getByText("Pick a provider and add the feedback required for this retry prompt.")).toBeVisible()
    expect(within(screen.getByRole("dialog")).getByRole("button", { name: "Retry with ..." })).toBeDisabled()
    fireEvent.change(screen.getByLabelText("Feedback"), { target: { value: "Try a fresh implementation." } })
    fireEvent.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Retry with ..." }))
    expect(recoveryCommand.mutate).toHaveBeenCalledWith(
      { method: "post", path: "/restart", body: { retry_context: "Try a fresh implementation." } },
      expect.any(Object)
    )
  })

  it("explains when operator-directed recovery has no available action", () => {
    render(
      <RecoveryCard
        command={command()}
        payload={payload({
          recovery_decision: {
            kind: "undeclared",
            recommended_action: "operator_only",
            mode: "operator_only",
            explanation: "No recovery is declared for this failure.",
            evidence: {}
          },
          recovery_action: null,
          retry_implementation_action: null
        })}
      />
    )

    expect(screen.getByText("No recovery option is available for this failure.")).toBeVisible()
    expect(screen.queryByRole("button")).not.toBeInTheDocument()
  })

  it("explains permission-disabled operator-directed recovery", () => {
    render(
      <RecoveryCard
        command={command()}
        payload={payload({
          can_write: false,
          recovery_decision: {
            kind: "undeclared",
            recommended_action: "operator_only",
            mode: "operator_only",
            explanation: "No automatic recovery is declared.",
            evidence: {}
          },
          recovery_action: null,
          retry_implementation_action: null
        })}
      />
    )

    expect(screen.getByText(/do not have permission/)).toBeVisible()
    expect(screen.queryByRole("button")).not.toBeInTheDocument()
    expect(screen.queryByText("No recovery option is available for this failure.")).not.toBeInTheDocument()
  })

  it("renders only recorded interventions as recovery history", () => {
    render(
      <RecoveryCard
        command={command()}
        payload={payload({
          recovery_decision: {
            kind: "undeclared",
            headline: "Operator decision needed",
            recommended_action: "operator_only",
            mode: "operator_only",
            explanation: "No automatic recovery is declared.",
            evidence: { source_workflow_id: 12 }
          },
          recovery_timeline: [{ id: 2, action: "retry_implementation", actor: "Operator", actor_type: "operator", origin: "job_page" }]
        })}
      />
    )

    expect(screen.getByRole("heading", { name: "Recovery history" })).toBeVisible()
    expect(screen.getByText("retry implementation")).toBeVisible()
    expect(screen.queryByText(/Original execution/)).not.toBeInTheDocument()
    expect(screen.queryByText(/Decision: Operator decision needed/)).not.toBeInTheDocument()
  })

  it("keeps recovery evidence visible and explains a temporary work blocker", () => {
    render(
      <RecoveryCard
        command={command()}
        payload={payload({
          recovery_decision: {
            kind: "measured_failure",
            recommended_action: "repair_with_guidance",
            mode: "failed_step",
            explanation: "A required check still fails.",
            measured_failures: ["spec/services/retry_spec.rb"],
            evidence: {}
          },
          retry_failed_step_action: null,
          retry_failed_step_blocker: {
            reason_code: "active_work_lock",
            workflow_id: 987,
            workflow_slug: "WF-987",
            work_unit_id: 654,
            message: "Available after WF-987 finishes."
          }
        })}
      />
    )

    expect(screen.getByText("A required check still fails.")).toBeVisible()
    fireEvent.click(screen.getByText("Execution details"))
    expect(screen.getByText("spec/services/retry_spec.rb")).toBeVisible()
    expect(screen.getByRole("button", { name: "Repair with guidance" })).toBeDisabled()
    expect(screen.getByText("Available after WF-987 finishes.")).toBeVisible()
  })

  it("recommends a direct snapshot rerun after cleanup and keeps restart behind its dialog", () => {
    const control = command()
    const path = "/api/v1/app/jobs/1/workflows/2/retry_step?mode=rerun_graders"
    const restart = { key: "retry_implementation", label: "Retry", path: "/restart" }
    const data = payload({
      recovery_decision: {
        kind: "cleaned_up",
        recommended_action: "fresh_implementation",
        mode: "implementation",
        headline: "The workflow workspace was cleaned up",
        explanation: "Start a fresh workflow because this attempt can no longer be resumed in place.",
        evidence: { source_workflow_id: 2 }
      },
      recovery_action: restart,
      retry_implementation_action: restart,
      rerun_graders_action: { key: "rerun_graders", label: "Rerun failed graders", path }
    })
    render(<RecoveryCard command={control} payload={data} />)

    expect(screen.getByText("Recommended next step: Rerun failed graders")).toBeVisible()
    expect(screen.getByText(/Only the workspace was removed/)).toBeVisible()
    expect(screen.queryByText(/Start a fresh workflow/)).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Rerun failed graders" }))
    expect(control.mutate).toHaveBeenCalledWith({ method: "post", path })
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument()

    vi.mocked(control.mutate).mockClear()
    fireEvent.click(screen.getByRole("button", { name: "Restart implementation" }))
    expect(screen.getByRole("dialog")).toBeVisible()
    expect(control.mutate).not.toHaveBeenCalled()
  })

  it("offers the snapshot rerun alone without claiming a retained workspace was removed", () => {
    const data = payload({
      recovery_decision: {
        kind: "no_progress",
        recommended_action: "operator_only",
        mode: "operator_only",
        explanation: "The grade loop stopped.",
        evidence: {}
      },
      recovery_action: null,
      retry_implementation_action: null,
      rerun_graders_action: { key: "rerun_graders", label: "Rerun failed graders", path: "/rerun" }
    })
    render(<RecoveryCard command={command()} payload={data} />)

    expect(screen.getByText(/same snapshot and keep passing results/)).toBeVisible()
    expect(screen.queryByText(/workspace was removed/)).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Rerun failed graders" })).toBeEnabled()
    expect(screen.queryByRole("button", { name: "Restart implementation" })).not.toBeInTheDocument()
  })

  it("uses the restart action when the workspace is unavailable", () => {
    render(
      <RecoveryCard
        command={command()}
        payload={payload({
          recovery_decision: {
            kind: "workspace_unavailable",
            recommended_action: "fresh_implementation",
            mode: "implementation",
            explanation: "Workspace unavailable.",
            evidence: {}
          },
          retry_implementation_action: { key: "retry_implementation", label: "Retry", path: "/restart" }
        })}
      />
    )
    expect(screen.getByRole("button", { name: "Restart implementation" })).toBeEnabled()
  })
})

describe("failed review recovery", () => {
  const review = {
    gate_kind: "required_review",
    label: "Skip required security review",
    consequence: "Continue without security approval on this commit.",
    fingerprint_digest: "exact-fingerprint",
    candidate_head_sha: "a".repeat(40),
    evidence_digest: "e".repeat(64),
    policy: "ask",
    technically_overridable: true
  }
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it("requires a reason and submits the selected review alongside retry", async () => {
    const data = payload({
      recovery_decision: { kind: "undeclared", recommended_action: "operator_only", mode: "operator_only", explanation: "Review failed", evidence: {} },
      agent_retries: [{ path: "/retry", choice: "bound", label: "Retry with codex" }]
    })
    const request = vi
      .fn()
      .mockResolvedValueOnce(Response.json({ override: { id: 1 } }))
      .mockResolvedValueOnce(Response.json({ candidates: [] }))
    vi.stubGlobal("fetch", request)
    render(<RecoveryCard command={command()} payload={data} />, { candidates: [review] })
    expect(screen.getByRole("button", { name: "Retry with codex" })).toBeVisible()
    expect(screen.getByText(review.label)).toBeVisible()
    expect(screen.getByText(review.consequence)).toBeVisible()
    const confirm = screen.getByRole("button", { name: "Confirm override" })
    const reason = screen.getByRole("textbox", { name: "Reason (required)" })
    fireEvent.change(reason, { target: { value: "  " } })
    expect(confirm).toBeDisabled()
    fireEvent.change(reason, { target: { value: " Verified outage " } })
    fireEvent.click(confirm)
    await waitFor(() => expect(screen.queryByText(review.label)).toBeNull())
    expect(request).toHaveBeenCalledWith(
      `/api/v1/app/jobs/${data.job.id}/workflow_outcome_overrides`,
      expect.objectContaining({ method: "POST", body: JSON.stringify({ fingerprint_digest: review.fingerprint_digest, reason: "Verified outage" }) })
    )
  })

  it("explains both stale evidence and denied permission without offering a skip", () => {
    render(<RecoveryCard command={command()} payload={payload({})} />, {
      candidates: [{ ...review, policy: "deny" }],
      denied_reviews: [{ step_id: 10, label: "Visual review", message: "The reviewed commit changed." }]
    })
    expect(screen.getByText("Visual review")).toBeVisible()
    expect(screen.getByText(/The reviewed commit changed/)).toBeVisible()
    expect(screen.getByText(/Your permission policy denies/)).toBeVisible()
    expect(screen.queryByRole("button", { name: "Confirm override" })).toBeNull()
    expect(screen.queryByLabelText("Reason (required)")).toBeNull()
  })

  it("offers only the failed panel’s member decisions alongside its skip denial", () => {
    const member = {
      ...review,
      step_id: 12,
      gate_kind: "review",
      label: "Security review — Codex",
      consequence: "Count only this vote as approved when retrying the panel."
    }
    render(<RecoveryCard command={command()} payload={payload({})} />, {
      candidates: [
        member,
        { ...member, step_id: 9, label: "Earlier panel", fingerprint_digest: "old" },
        {
          ...member,
          gate_kind: "reviewer_infrastructure",
          label: "Unavailable reviewer",
          consequence: "Accept the missing vote.",
          fingerprint_digest: "unavailable"
        }
      ],
      denied_reviews: [{ step_id: 12, label: "Security review", message: "A reviewer requested changes." }]
    })
    expect(screen.getByText(/A reviewer requested changes/)).toBeVisible()
    expect(screen.getByText(member.label)).toBeVisible()
    expect(screen.getByText(member.consequence)).toBeVisible()
    expect(screen.getByText("Unavailable reviewer")).toBeVisible()
    expect(screen.queryByText("Earlier panel")).toBeNull()
    const reasons = screen.getAllByRole("textbox", { name: "Reason (required)" })
    fireEvent.change(reasons[0], { target: { value: "Resolved the finding" } })
    const actions = screen.getAllByRole("button", { name: "Confirm override" })
    expect(actions[0]).toBeEnabled()
    expect(actions[1]).toBeDisabled()
  })

  it("leaves recovery unchanged when there are no candidates or denials", () => {
    render(<RecoveryCard command={command()} payload={payload({})} />)
    expect(screen.queryByRole("heading", { name: "Failed review overrides" })).toBeNull()
    expect(screen.queryByLabelText("Reason (required)")).toBeNull()
  })

  it("omits the review section when only a grader failed", () => {
    render(<RecoveryCard command={command()} payload={payload({})} />, { candidates: [{ ...review, gate_kind: "implementation_grader" }] })
    expect(screen.queryByRole("heading", { name: "Failed review overrides" })).toBeNull()
    expect(screen.queryByLabelText("Reason (required)")).toBeNull()
  })
})
