require "rails_helper"

RSpec.describe PendingActions::CancelStaleWork do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:admin_repository) { Factories.repository(user: admin) }

  def build_job(user:, repository:)
    Factories.job_record(state: "running", repository: repository, user: user)
  end

  def active_workflow_for(job)
    workflow = Workflow.create!(job: job, trigger_kind: "initial", agent_provider: "claude", state: "running")
    attach_work_unit(workflow, state: "running")
    workflow
  end

  def active_run_for(job, state: "queued")
    Run.create!(job: job, user: job.user, trigger_kind: "initial", agent_provider: "claude", state: state)
  end

  def pending_action_for(user, repository, reason: "operator cleanup", **payload)
    chat_session = ChatSession.create!(user: user, repository: repository)
    chat_session.pending_actions.create!(
      action: "cancel_stale_work",
      requested_by: "agent",
      reason: reason,
      payload: payload
    )
  end

  it "requires the acting user to be an admin" do
    Factories.user(admin: true) # the DB's first-ever user is auto-promoted to admin; seed one so `member` below isn't it
    member = Factories.user
    member_repository = Factories.repository(user: member)
    job = build_job(user: member, repository: member_repository)
    active_workflow_for(job)
    action = pending_action_for(member, member_repository, "job_id" => job.id)

    expect { action.confirm!(user: member) }.to raise_error(ArgumentError)
  end

  it "requires job_id and a reason" do
    expect { pending_action_for(admin, admin_repository, reason: "", "job_id" => nil) }
      .to raise_error(ActiveRecord::RecordInvalid) { |error|
        expect(error.record.errors.attribute_names).to include(:payload, :reason)
      }
  end

  it "rejects creation when no target can transition" do
    job = build_job(user: admin, repository: admin_repository)

    expect { pending_action_for(admin, admin_repository, "job_id" => job.id) }
      .to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors[:payload]).to be_present }
  end

  it "cancels active workflows and queued runs, then reconciles the Job through the concurrency-guarded entry point" do
    job = build_job(user: admin, repository: admin_repository)
    workflow = active_workflow_for(job)
    run = active_run_for(job)
    action = pending_action_for(admin, admin_repository, "job_id" => job.id)

    expect(WorkEngine::Reconciler).to receive(:call_locked!)
      .with(hash_including(source: "operator:cancel_stale_work", job_id: job.id, execute_repairs: true))
      .and_return(nil)

    action.confirm!(user: admin)

    expect(action.reload).to be_confirmed
    expect(workflow.reload).to be_cancelled
    expect(run.reload).to be_cancelled
  end

  it "retires a zero-run handoff intent before reconciliation and delayed admission can revive it" do
    job = build_job(user: admin, repository: admin_repository)
    workflow = WorkUnits::Launcher.instantiate(
      kind: "coding_handoff",
      job: job,
      idempotency_key: "stale-zero-run-handoff"
    )
    unit = workflow.work_unit
    intent = unit.work_intent
    step = workflow.steps.order(:position).first
    workflow_count = job.workflows.count
    action = pending_action_for(admin, admin_repository, "job_id" => job.id)

    action.confirm!(user: admin)
    WorkflowPhaseAdmissionJob.perform_now(workflow.id, step.id)

    expect(action.reload).to be_confirmed
    expect(workflow.reload).to be_cancelled
    expect(workflow.runs).to be_empty
    expect(unit.reload).to have_attributes(
      state: "cancelled",
      preemption_reason: WorkUnits::WorkflowCancellation::OPERATOR_STALE_WORK_REASON
    )
    expect(intent.reload).to be_cancelled
    expect(unit.work_unit_locks.active).to be_empty
    expect(job.reload.workflows.count).to eq(workflow_count)
    expect(job).not_to be_active_runtime_work
  end

  it "does not reconcile when the payload opts out" do
    job = build_job(user: admin, repository: admin_repository)
    active_workflow_for(job)
    action = pending_action_for(admin, admin_repository, "job_id" => job.id, "reconcile" => false)

    expect(WorkEngine::Reconciler).not_to receive(:call_locked!)

    action.confirm!(user: admin)

    expect(action.reload).to be_confirmed
  end

  it "audits the cancellation on the Job's most recent Run, not merely the first one found" do
    job = build_job(user: admin, repository: admin_repository)
    active_workflow_for(job)
    older_run = active_run_for(job, state: "failed")
    older_run.update_columns(created_at: 10.minutes.ago)
    audit_run = active_run_for(job, state: "failed")
    action = pending_action_for(admin, admin_repository, "job_id" => job.id, "reconcile" => false)

    action.confirm!(user: admin)

    expect(JobLog.where(run: audit_run).pluck(:chunk)).to include(match(/cancelled stale work/))
    expect(JobLog.where(run: older_run)).to be_empty
  end

  it "only cancels the explicitly requested workflow ids" do
    job = build_job(user: admin, repository: admin_repository)
    keep = active_workflow_for(job)
    other_workflow = Workflow.create!(job: job, trigger_kind: "retry", agent_provider: "claude", state: "running")
    attach_work_unit(other_workflow, state: "running", kind: "retry")
    action = pending_action_for(admin, admin_repository, "job_id" => job.id, "workflow_ids" => [ other_workflow.id ], "reconcile" => false)

    action.confirm!(user: admin)

    expect(other_workflow.reload).to be_cancelled
    expect(keep.reload).to be_running
  end

  it "only cancels the explicitly requested run ids" do
    job = build_job(user: admin, repository: admin_repository)
    keep = active_run_for(job)
    other_run = active_run_for(job)
    action = pending_action_for(admin, admin_repository, "job_id" => job.id, "run_ids" => [ other_run.id ], "reconcile" => false)

    action.confirm!(user: admin)

    expect(other_run.reload).to be_cancelled
    expect(keep.reload).to be_queued
  end

  it "raises when a requested workflow id is not active work for the Job" do
    job = build_job(user: admin, repository: admin_repository)
    active_workflow_for(job)
    expect { pending_action_for(admin, admin_repository, "job_id" => job.id, "workflow_ids" => [ 999_999 ]) }
      .to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors[:payload]).to be_present }
  end

  it "raises when a requested run id is not active work for the Job" do
    job = build_job(user: admin, repository: admin_repository)
    active_workflow_for(job)
    expect { pending_action_for(admin, admin_repository, "job_id" => job.id, "run_ids" => [ 999_999 ]) }
      .to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors[:payload]).to be_present }
  end

  it "cancels the card as moot when all selected targets become inactive before confirmation" do
    job = build_job(user: admin, repository: admin_repository)
    workflow = active_workflow_for(job)
    action = pending_action_for(
      admin,
      admin_repository,
      "job_id" => job.id,
      "workflow_ids" => [ workflow.id ],
      "reconcile" => false
    )
    workflow.update!(state: "cancelled", finished_at: Time.current)

    expect { action.confirm!(user: admin) }
      .to raise_error(PendingActions::PreconditionMoot)

    expect(action.reload).to have_attributes(
      state: "cancelled",
      execution_status: "moot",
      execution_error_code: "stale_work_targets_changed"
    )
  end
end
