require "rails_helper"

RSpec.describe WorkUnits::TerminalWorkflowSync do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository) }

  it "keeps the lock while a terminal Workflow still has a running descendant" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job:)
    workflow.update_columns(state: "failed")
    step = workflow.steps.create!(kind: "implement", position: 1, state: "running")
    step.runs.create!(job:, trigger_kind: "initial", agent_provider: job.agent_provider, state: "running")
    lock = workflow.work_unit.work_unit_locks.active.find_by!(lock_key: "job:#{job.id}")
    expect(described_class.call(workflow)).to be(false)
    expect(lock.reload).to be_active
  end

  it "marks an active WorkUnit terminal when its workflow is already terminal" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.update_columns(state: "cancelled", finished_at: 1.minute.ago)
    workflow.work_unit.work_unit_locks.create!(lock_key: "spec:terminal-sync:#{workflow.id}")

    changed = described_class.call(workflow)

    expect(changed).to be(true)
    expect(workflow.work_unit.reload).to have_attributes(state: "cancelled")
    expect(workflow.work_unit.work_unit_locks.active).to be_empty
  end

  # Regression: Workflow#terminal? and Workflow.terminal both count `blocked`,
  # but WorkUnit has no blocked outcome, so mark_terminal!("blocked") raised
  # ArgumentError. This runs inside the reconciler's classification pass, so a
  # single blocked Workflow with an active WorkUnit crashed every reconciler
  # run -- stale runs went unreaped and nothing self-healed until it cleared.
  it "leaves a blocked workflow's WorkUnit alone instead of raising" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.update_columns(state: "blocked")

    expect { described_class.call(workflow) }.not_to raise_error
    expect(workflow.work_unit.reload).to be_active
  end

  it "survives a blocked workflow when sweeping a whole job" do
    blocked = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    blocked.update_columns(state: "blocked")

    expect { described_class.for_job(job.reload) }.not_to raise_error
  end

  it "marks an active Workflow terminal when its WorkUnit is already terminal" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago)
    workflow.work_unit.mark_terminal!("failed")

    stub_const("Job::MAX_CONSECUTIVE_FAILED_WORKFLOWS", 1)
    expect { described_class.call(workflow) }
      .to have_enqueued_job(WorkEngine::ReconcileJob).with(hash_including(job_id: job.id, workflow_id: workflow.id))

    expect(job.reload).to be_failed
    expect(job.runaway_protection).to eq("too_many_failed_workflows")

    expect(workflow.reload).to be_failed
    expect(workflow.finished_at).to be_present
    expect(workflow.problem).to have_attributes(code: "application_error", provenance: "inferred")
    expect(workflow.problem.evidence).to include(source: "terminal_work_unit", work_unit_id: workflow.work_unit.id)
  end

  it "runs completion callbacks when a WorkUnit succeeds a queued Workflow" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.update_columns(state: "queued", started_at: nil)
    workflow.work_unit.mark_terminal!("succeeded")

    sleeper = WorkUnits::Launcher.instantiate(kind: "initial", job: Factories.job_record)
    sleeper.work_unit.block!(reason: "admission_control")

    expect {
      WorkflowActivity.synchronously do
        described_class.call(workflow)
      end
    }.to have_enqueued_job(WorkflowAdmissionCapacityWakeupJob)

    expect(WorkflowActivityEvent.where(workflow_id: workflow.id, event_type: "workflow_finished"))
      .to include(have_attributes(workflow_state: "succeeded"))
    expect(workflow.reload).to be_succeeded
    expect(workflow).to have_attributes(started_at: be_present, finished_at: be_present)
  end

  it "cancels an active Workflow when its WorkUnit is already cancelled" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.update_columns(state: "queued")
    workflow.work_unit.mark_terminal!("cancelled")

    described_class.call(workflow)

    expect(workflow.reload).to be_cancelled
    expect(workflow.artifact("cancelled_reason")).to eq("terminal_work_unit")
  end

  it "does not terminalize a Workflow owned by an active replacement WorkUnit" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago)
    stale_unit = workflow.work_unit
    stale_unit.mark_terminal!("cancelled")
    replacement_intent = WorkIntent.create!(
      kind: "initial",
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    replacement = WorkUnit.new(
      work_intent: replacement_intent,
      kind: "initial",
      state: "running",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      workflow: workflow
    )
    replacement.save!(validate: false)

    described_class.call(workflow)

    expect(workflow.reload).to be_running
  end

  it "does not change non-terminal workflow ownership" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)

    expect(described_class.for_job(job)).to be(false)
    expect(workflow.work_unit.reload).to be_active
  end

  it "normalizes all terminal workflows for a job" do
    first = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    first.update_columns(state: "succeeded", finished_at: 2.minutes.ago)
    first.work_unit.work_unit_locks.create!(lock_key: "spec:terminal-sync:first:#{first.id}")
    first.work_unit.mark_running!
    first.work_unit.work_unit_locks.active.find_each(&:release!)
    second = WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: job)
    second.update_columns(state: "cancelled", finished_at: 1.minute.ago)
    second.work_unit.mark_running!

    described_class.for_job(job)

    expect(first.work_unit.reload).to have_attributes(state: "succeeded")
    expect(second.work_unit.reload).to have_attributes(state: "cancelled")
    expect(first.work_unit.work_unit_locks.active).to be_empty
    expect(second.work_unit.work_unit_locks.active).to be_empty
  end

  it "normalizes active workflows with terminal WorkUnits for a non-closed job" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.update_columns(state: "queued")
    workflow.work_unit.mark_terminal!("cancelled")
    job.update_columns(state: "running")

    described_class.for_job(job)

    expect(workflow.reload).to be_cancelled
    expect(workflow.artifact("cancelled_reason")).to eq("terminal_work_unit")
  end

  # Regression: AASM has no queued -> succeeded edge, so a queued Workflow
  # behind a succeeded WorkUnit is driven through `start!` first. That start is
  # bookkeeping, and both of its listeners used to take it literally.
  #
  # WorkUnits::WorkflowLifecycle marked the already-terminal unit running,
  # which reclaims its active dedup slot -- and with a sibling unit for the
  # same job and kind holding that slot, the UNIQUE index on
  # work_units.active_dedup_key raised RecordNotUnique. This sync runs inside
  # the reconciler's own `active_runtime_workflows_for_job` read, so the
  # exception escaped a query and aborted a whole reconciliation pass.
  #
  # Workflow#propagate_start_to_job! took it literally too, moving the Job out
  # of :implemented, and the `succeed!` immediately after was then willing to
  # mark_failed! a Job with no published PR.
  it "does not reactivate the WorkUnit or move the Job when driving a queued workflow to succeeded" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.update_columns(state: "queued")
    workflow.work_unit.mark_terminal!("succeeded")
    sibling = WorkUnits::Launcher.instantiate(kind: "initial", job: job.reload)
    job.update_columns(state: "implemented")

    expect { described_class.call(workflow) }.not_to raise_error

    expect(workflow.reload).to be_succeeded
    expect(workflow.work_unit.reload).to have_attributes(state: "succeeded")
    expect(sibling.work_unit.reload).to be_active
    expect(job.reload).to be_implemented
  end

  it "leaves active workflows with terminal WorkUnits reportable for closed jobs" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.update_columns(state: "queued")
    workflow.work_unit.mark_terminal!("cancelled")
    job.update_columns(state: "closed", finished_at: 1.minute.ago, closure_reason: "operator_cancelled")

    described_class.for_job(job)

    expect(workflow.reload).to be_queued
  end
end
