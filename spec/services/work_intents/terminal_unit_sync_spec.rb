require "rails_helper"

RSpec.describe WorkIntents::TerminalUnitSync do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository) }

  it "satisfies a requested WorkIntent when its WorkUnit succeeds" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    intent = workflow.work_unit.work_intent

    workflow.work_unit.mark_terminal!("succeeded")

    expect(intent.reload).to have_attributes(state: "satisfied")
    expect(intent.satisfied_at).to be_present
  end

  it "satisfies a waiting WorkIntent when its successful WorkUnit has no active siblings" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    intent = workflow.work_unit.work_intent
    intent.wait!(reason: "dependency", details: { "blocked_by_job_ids" => [ 123 ] })

    workflow.work_unit.mark_terminal!("succeeded")

    expect(intent.reload).to have_attributes(
      state: "satisfied",
      wait_reason: "dependency",
      wait_details: { "blocked_by_job_ids" => [ 123 ] }
    )
  end

  it "does not satisfy the WorkIntent while another WorkUnit for it is still active" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    intent = workflow.work_unit.work_intent
    # Two active WorkUnits for the same (scope, kind) can no longer arise
    # through the app's own launch path (the active_dedup_key
    # uniqueness prevents it) — this simulates a legacy row that predates
    # that guarantee, to keep exercising TerminalUnitSync's own defensive
    # "still has an active sibling" check.
    WorkUnit.new(
      work_intent: intent,
      kind: "initial",
      state: "queued",
      repository: repository,
      scope_type: "job",
      scope_id: job.id
    ).save!(validate: false)

    workflow.work_unit.mark_terminal!("succeeded")

    expect(intent.reload).to be_requested
  end

  it "fails a requested WorkIntent when its only WorkUnit fails" do
    failed = WorkUnits::Launcher.instantiate(kind: "initial", job: job)

    failed.work_unit.mark_terminal!("failed")

    expect(failed.work_unit.work_intent.reload).to be_failed
  end

  it "can re-request a terminal WorkIntent when its WorkUnit becomes active again" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    intent = workflow.work_unit.work_intent
    workflow.work_unit.mark_terminal!("failed")

    workflow.work_unit.mark_running!

    expect(intent.reload).to have_attributes(state: "requested")
  end

  it "does not fail the WorkIntent while another WorkUnit for it is still active" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    intent = workflow.work_unit.work_intent
    # Two active WorkUnits for the same (scope, kind) can no longer arise
    # through the app's own launch path (the active_dedup_key
    # uniqueness prevents it) — this simulates a legacy row that predates
    # that guarantee, to keep exercising TerminalUnitSync's own defensive
    # "still has an active sibling" check.
    WorkUnit.new(
      work_intent: intent,
      kind: "initial",
      state: "queued",
      repository: repository,
      scope_type: "job",
      scope_id: job.id
    ).save!(validate: false)

    workflow.work_unit.mark_terminal!("failed")

    expect(intent.reload).to be_requested
  end

  it "does not change WorkIntent state for ordinary cancelled WorkUnits" do
    other_job = Factories.job_record(user: user, repository: repository)
    cancelled = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: other_job)

    cancelled.work_unit.mark_terminal!("cancelled")

    expect(cancelled.work_unit.work_intent.reload).to be_requested
  end

  # Production had 87 requested intents whose only units were cancelled
  # because the work itself was over -- the Job closed, the parent unit
  # finished, the attempt was retired for an implementation retry. Nothing
  # relaunches those, so the intent stayed requested indefinitely.
  %w[job_closed terminal_parent_work_unit retired_for_implementation_retry].each do |reason|
    it "cancels a requested WorkIntent when its only WorkUnit ends for #{reason}" do
      workflow = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: job)
      intent = workflow.work_unit.work_intent

      workflow.work_unit.preempt!(reason: reason)

      expect(intent.reload).to be_cancelled
    end
  end

  it "keeps an Epic-conflict victim's intent requested for its relaunch" do
    workflow = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: job)
    intent = workflow.work_unit.work_intent

    workflow.work_unit.preempt!(reason: EpicWorkflowLock::BLOCK_REASON)

    expect(intent.reload).to be_requested
  end

  # Regression: closing a Job leaves an intent whose unit is still active to
  # that unit. If the unit is then cancelled for a reason that normally keeps
  # the intent for a relaunch (here the Epic-conflict victim), nothing
  # relaunches work on a closed Job, so the intent must end with the unit.
  # Production had an intent stranded exactly this way.
  it "cancels the intent of a closed Job when its last active unit is cancelled for any reason" do
    closing_job = Factories.job_record(user: user, repository: repository, state: "landing")
    workflow = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: closing_job)
    intent = workflow.work_unit.work_intent

    closing_job.close_with_reason!("pr_merged")
    expect(intent.reload).to be_requested
    expect(workflow.work_unit.reload).to be_active

    workflow.work_unit.preempt!(reason: EpicWorkflowLock::BLOCK_REASON)

    expect(intent.reload).to be_cancelled
  end

  it "cancels a requested WorkIntent when its only WorkUnit is superseded by a rebase" do
    workflow = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: job)
    intent = workflow.work_unit.work_intent

    workflow.work_unit.preempt!(reason: Workflow::SUPERSEDED_BY_REBASE_REASON)

    expect(intent.reload).to have_attributes(state: "cancelled")
    expect(intent.cancelled_at).to be_present
  end

  it "cancels a requested WorkIntent when its only WorkUnit is superseded by a newer workflow" do
    workflow = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: job)
    intent = workflow.work_unit.work_intent

    workflow.work_unit.preempt!(reason: Workflow::SUPERSEDED_BY_NEWER_WORKFLOW_REASON)

    expect(intent.reload).to have_attributes(state: "cancelled")
    expect(intent.cancelled_at).to be_present
  end

  it "cancels a requested retry WorkIntent when it is superseded by approval" do
    workflow = WorkUnits::Launcher.instantiate(kind: "retry", job: job)
    intent = workflow.work_unit.work_intent

    workflow.work_unit.preempt!(reason: "job_approved")

    expect(intent.reload).to have_attributes(state: "cancelled")
    expect(intent.cancelled_at).to be_present
  end

  it "does not cancel a superseded WorkIntent while another WorkUnit for it is still active" do
    workflow = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: job)
    intent = workflow.work_unit.work_intent
    # See the comment above: this simulates a legacy pre-dedup-guarantee row.
    WorkUnit.new(
      work_intent: intent,
      kind: "ci_failure",
      state: "queued",
      repository: repository,
      scope_type: "job",
      scope_id: job.id
    ).save!(validate: false)

    workflow.work_unit.preempt!(reason: Workflow::SUPERSEDED_BY_REBASE_REASON)

    expect(intent.reload).to be_requested
  end
end
