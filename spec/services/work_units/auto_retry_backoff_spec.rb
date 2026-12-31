require "rails_helper"

RSpec.describe WorkUnits::AutoRetryBackoff do
  let_it_be(:job) { Factories.job(agent_provider: "claude") }
  let(:workflow) { job.latest_workflow }
  let(:run) { workflow.first_step.runs.first }
  let(:intent) do
    WorkIntent.create!(
      kind: workflow.trigger_kind,
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
  end
  let(:unit) do
    (workflow.work_unit || WorkUnit.create!(
      work_intent: intent,
      kind: workflow.trigger_kind,
      state: "queued",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      workflow: workflow
    )).tap do |work_unit|
      work_unit.update!(state: "failed", blocked_reason: nil, blocked_until: nil, blocked_details: {})
      work_unit.work_unit_members.find_or_create_by!(job: job) { |member| member.role = "primary" }
      work_unit.work_unit_locks.active.find_each(&:release!)
    end
  end

  def attempt!(retry_kind:, scheduled_at: 5.minutes.from_now)
    AutoRetryAttempt.create!(
      job: job,
      workflow: workflow,
      run: run,
      agent_provider: "claude",
      failure_classification: "timeout",
      retry_kind: retry_kind,
      attempt_number: 1,
      scheduled_at: scheduled_at
    )
  end

  %w[failed_step fresh_session].each do |kind|
    it "blocks the same work unit while a #{kind} retry is sleeping" do
      workflow.update!(work_unit: unit)
      unit.work_intent.update!(state: "failed")
      attempt = attempt!(retry_kind: kind)

      described_class.record!(attempt)

      expect(unit.reload).to have_attributes(
        state: "blocked",
        blocked_reason: "auto_retry_backoff"
      )
      expect(unit.blocked_until.to_i).to eq(attempt.scheduled_at.to_i)
      expect(unit.blocked_details).to include(
        "auto_retry_attempt_id" => attempt.id,
        "retry_kind" => kind,
        "failure_classification" => "timeout"
      )
      expect(unit.work_intent.reload).to be_requested
      expect(unit.work_unit_locks.active.pluck(:lock_key)).to include("job:#{job.id}")
    end
  end

  it "does not block the old unit for retry workflows that create a new attempt" do
    workflow.update!(work_unit: unit)
    attempt = attempt!(retry_kind: "retry_workflow")

    described_class.record!(attempt)

    expect(unit.reload).to have_attributes(state: "failed", blocked_reason: nil)
    expect(unit.work_unit_locks.active).to be_empty
  end

  it "terminalizes the unit again when the sleeping same-attempt retry is skipped" do
    workflow.update!(work_unit: unit, state: "failed", finished_at: 1.minute.ago)
    attempt = attempt!(retry_kind: "resume_failed_step")
    described_class.record!(attempt)

    described_class.clear!(attempt)

    expect(unit.reload).to have_attributes(state: "failed", blocked_reason: nil)
    expect(unit.work_unit_locks.active).to be_empty
  end

  it "restores the unit to running when a same-attempt retry starts" do
    workflow.update!(work_unit: unit, state: "running", started_at: 2.minutes.ago)
    attempt = attempt!(retry_kind: "resume_failed_step")
    described_class.record!(attempt)

    described_class.clear!(attempt, terminal_state: nil)

    expect(unit.reload).to have_attributes(state: "running", blocked_reason: nil)
    expect(unit.work_unit_locks.active.pluck(:lock_key)).to include("job:#{job.id}")
  end
  # An in-place step retry blocks the unit of a Workflow that is still
  # running. Skipping that attempt marked the unit failed and released its
  # locks under the live Workflow (UnitReentry.clear_before_breaks), and the
  # next TerminalWorkflowSync then failed the Workflow, even when the skip
  # meant the Workflow had moved on.
  it "hands the unit back to a still-running Workflow when an in-place retry is skipped" do
    workflow.update!(work_unit: unit, state: "running", started_at: 2.minutes.ago)
    attempt = attempt!(retry_kind: "failed_step")
    described_class.record!(attempt)

    described_class.clear!(attempt)
    WorkUnits::TerminalWorkflowSync.for_job(job)

    expect(unit.reload).to have_attributes(state: "running", blocked_reason: nil)
    expect(unit.work_unit_locks.active.pluck(:lock_key)).to include("job:#{job.id}")
    expect(workflow.reload).to be_running
  end
end
