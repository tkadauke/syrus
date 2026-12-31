require "rails_helper"

RSpec.describe WorkEngine::ReconcilerActivity do
  def reconciler_result(job:, workflow:, run:, execution_status: "applied")
    issue = WorkEngine::Reconciler::Issue.new(
      kind: "queued_run_without_queue_claim",
      severity: "error",
      evidence: { solid_queue_state: "missing" },
      affected_ids: { job_ids: [ job.id ], workflow_ids: [ workflow.id ], run_ids: [ run.id ] },
      safe_to_auto_repair: true,
      recommended_repair_action: "reenqueue_run",
      explanation: "Run is queued but no active SolidQueue RunJob references it."
    )
    snapshot = WorkEngine::Reconciler.call(source: "spec", job_id: job.id).snapshot
    WorkEngine::Reconciler::Result.new(
      "spec",
      Time.current,
      snapshot,
      [ issue ],
      [
        WorkEngine::RepairPlanner::Plan.new(
          issue_kind: issue.kind,
          action: "reenqueue_run",
          auto_executable: true,
          target_type: "Run",
          target_id: run.id,
          affected_ids: issue.affected_ids,
          execution_steps: [ "Run#reenqueue!" ],
          preconditions: {},
          reason: "The queued Run has no queue claim."
        )
      ],
      [
        WorkEngine::RepairExecutor::Execution.new(
          action: "reenqueue_run",
          target_type: "Run",
          target_id: run.id,
          status: execution_status,
          message: execution_status == "skipped" ? "retry already pending" : "re-enqueued #{run.slug}"
        )
      ]
    )
  end

  it "records actionable issues, plans, executions, and a summary for a repairing reconciler result" do
    job = Factories.job
    workflow = job.workflows.first
    run = job.initial_run
    result = reconciler_result(job: job, workflow: workflow, run: run)

    described_class.record_result!(
      source: "spec",
      job_id: job.id,
      execute_repairs: true,
      result: result
    )

    # record! buffers; a reader flushes before querying, so the spec does too.
    Observability::EventSink.flush!(kinds: [ :work_engine_reconciler_activity ])

    phases = %w[issues_detected repair_planned repair_executed run_finished]
    expect(WorkEngineReconcilerActivityEvent.where(event_type: phases).order(:id).pluck(:event_type)).to eq(phases)
    expect(WorkEngineReconcilerActivityEvent.find_by!(event_type: "issues_detected")).to have_attributes(
      job_id: job.id,
      workflow_id: workflow.id,
      run_id: run.id,
      issue_kind: "queued_run_without_queue_claim",
      repair_action: "reenqueue_run"
    )
    expect(WorkEngineReconcilerActivityEvent.find_by!(event_type: "run_finished").details).to include(
      "issues_count" => 1,
      "repair_executions_count" => 1
    )
  end

  it "writes once per changed decision across buffered and persisted passes" do
    job = Factories.job
    result = reconciler_result(job:, workflow: job.latest_workflow, run: job.initial_run)
    record = -> { described_class.record_result!(source: "spec", execute_repairs: true, result:) }
    2.times { record.call }
    Observability::EventSink.flush!(kinds: [ :work_engine_reconciler_activity ])
    record.call
    result = result.with(repair_executions: [ result.repair_executions.first.with(status: "failed") ])
    record.call
    Observability::EventSink.flush!(kinds: [ :work_engine_reconciler_activity ])
    expect(WorkEngineReconcilerActivityEvent.where(event_type: "repair_executed").order(:id).pluck(:repair_status)).to eq(%w[applied failed])
    expect(WorkEngineReconcilerActivityEvent.count).to eq(8)
  end

  it "records a skipped ladder plan for attention only at the first operator decision" do
    job = Factories.job
    result = reconciler_result(job:, workflow: job.latest_workflow, run: job.initial_run, execution_status: "skipped")
    plan = result.repair_plans.first.with(preconditions: { operation: "retry_step" })
    record = -> { described_class.record_result!(source: "spec", execute_repairs: true, result: result.with(repair_plans: [ plan ])) }
    record.call
    plan = plan.with(auto_executable: false, action: "operator_review_retry_budget_exhausted",
      preconditions: { operation: "new_attempt", operator_rung: "new_attempt" })
    2.times { record.call }
    Observability::EventSink.flush!(kinds: [ :work_engine_reconciler_activity ])
    expect(WorkEngineReconcilerActivityEvent.where(event_type: "repair_planned").pluck(:repair_action)).to eq([ plan.action ])
  end

  it "records skipped auto-safe repairs as operator-visible attention events" do
    job = Factories.job
    result = reconciler_result(
      job: job,
      workflow: job.workflows.first,
      run: job.initial_run,
      execution_status: "skipped"
    )

    described_class.record_result!(
      source: "spec",
      execute_repairs: true,
      result: result
    )

    # record! buffers; a reader flushes before querying, so the spec does too.
    Observability::EventSink.flush!(kinds: [ :work_engine_reconciler_activity ])

    phases = %w[issues_detected repair_planned repair_executed run_finished]
    expect(WorkEngineReconcilerActivityEvent.where(event_type: phases).order(:id).pluck(:event_type)).to eq(phases)
    expect(WorkEngineReconcilerActivityEvent.find_by!(event_type: "repair_executed")).to have_attributes(
      severity: "warn",
      repair_status: "skipped",
      message: "retry already pending"
    )
  end

  it "does not record skipped operator-only repair passes as activity" do
    job = Factories.job
    result = reconciler_result(
      job: job,
      workflow: job.workflows.first,
      run: job.initial_run,
      execution_status: "skipped"
    )
    issue = result.issues.first.with(safe_to_auto_repair: false)
    repair_plan = result.repair_plans.first.with(auto_executable: false)
    result = result.with(issues: [ issue ], repair_plans: [ repair_plan ])

    described_class.record_result!(
      source: "spec",
      execute_repairs: true,
      result: result
    )

    Observability::EventSink.flush!(kinds: [ :work_engine_reconciler_activity ])
    expect(WorkEngineReconcilerActivityEvent.all).to be_empty
  end

  it "does not record read-only reconciler inspections as activity" do
    job = Factories.job
    result = reconciler_result(job: job, workflow: job.workflows.first, run: job.initial_run)

    described_class.record_run_started!(source: "spec", execute_repairs: false)
    described_class.record_result!(source: "spec", execute_repairs: false, result: result)

    Observability::EventSink.flush!(kinds: [ :work_engine_reconciler_activity ])
    expect(WorkEngineReconcilerActivityEvent.all).to be_empty
  end
end
