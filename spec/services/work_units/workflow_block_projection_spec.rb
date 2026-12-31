require "rails_helper"

RSpec.describe WorkUnits::WorkflowBlockProjection do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository) }
  let(:workflow) { WorkUnits::Launcher.instantiate(kind: "manual_visual_review", job: job) }

  it "projects legacy start-blocked reasons onto typed work unit reasons" do
    described_class.record!(
      workflow,
      start_blocked_reason: StepDispatcher::ADMISSION_BLOCK_REASON,
      blocked_until: 5.minutes.from_now,
      details: { "queue" => "busy" }
    )

    unit = workflow.work_unit.reload
    expect(unit).to have_attributes(state: "blocked", blocked_reason: "admission_control")
    expect(unit.blocked_details).to include(
      "queue" => "busy",
      "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON
    )
  end

  it "maps scheduler start-blocked reasons to typed work unit reasons" do
    mappings = {
      StepDispatcher::DEPENDENCY_FAILED_BLOCK_REASON => "dependency_failed",
      StepDispatcher::WITHDRAWN_APPROVAL_BLOCK_REASON => "dependency_approval_withdrawn",
      StepDispatcher::STACK_BLOCK_REASON => "stack_dependencies_not_ready",
      StepDispatcher::FAN_IN_BLOCK_REASON => "stack_fan_in_base_unavailable",
      StepDispatcher::JOB_BLOCK_REASON => "job_not_ready_for_execution",
      StepDispatcher::URGENT_BLOCK_REASON => "urgent_job_active",
      StepDispatcher::EPIC_WIDE_BLOCK_REASON => "epic_wide_workflow_active",
      StepDispatcher::EPIC_SIBLING_BLOCK_REASON => "epic_sibling_implementation_active",
      StepDispatcher::MAIN_HEALTH_BLOCK_REASON => "main_branch_health",
      RunQueueResolver::BLOCKED_OUTCOME => "no_capable_worker"
    }

    mappings.each do |start_blocked_reason, blocked_reason|
      workflow.work_unit.update!(state: "queued", blocked_reason: nil, blocked_details: {})

      described_class.record!(
        workflow,
        start_blocked_reason: start_blocked_reason,
        blocked_until: nil,
        details: nil
      )

      expect(workflow.work_unit.reload).to have_attributes(state: "blocked", blocked_reason: blocked_reason)
    end
  end

  it "maps unknown start-blocked reasons to preemption until they get first-class gates" do
    described_class.record!(
      workflow,
      start_blocked_reason: "unknown_scheduler_gate",
      blocked_until: nil,
      details: nil
    )

    expect(workflow.work_unit.reload).to have_attributes(state: "blocked", blocked_reason: "preempted")
  end

  it "clears only matching projected block reasons" do
    described_class.record!(
      workflow,
      start_blocked_reason: StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON,
      blocked_until: 5.minutes.from_now
    )

    described_class.clear!(workflow, start_blocked_reason: StepDispatcher::ADMISSION_BLOCK_REASON)
    expect(workflow.work_unit.reload).to have_attributes(state: "blocked", blocked_reason: "provider_availability")

    described_class.clear!(workflow, start_blocked_reason: StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON)
    expect(workflow.work_unit.reload).to have_attributes(state: "queued", blocked_reason: nil)
  end

  it "raw-matches a stale main-health projection so mutation paths can clear it" do
    described_class.record!(
      workflow,
      start_blocked_reason: StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
      blocked_until: 5.minutes.from_now
    )
    allow(StepDispatcher).to receive(:main_health_blocking?).and_call_original
    allow(StepDispatcher).to receive(:main_health_blocking?).with(workflow).and_return(false)

    expect(WorkUnits::StartBlock.for(workflow).reason).to be_nil
    expect(described_class.blocked_for?(
      workflow,
      start_blocked_reason: StepDispatcher::MAIN_HEALTH_BLOCK_REASON
    )).to be(true)

    StepDispatcher.clear_start_blocked!(workflow, StepDispatcher::MAIN_HEALTH_BLOCK_REASON)

    expect(workflow.work_unit.reload).to have_attributes(state: "queued", blocked_reason: nil)
  end

  it "restores a running unit when a mid-workflow projection clears" do
    workflow.update!(state: "running", started_at: 2.minutes.ago)
    workflow.work_unit.mark_running!
    described_class.record!(
      workflow,
      start_blocked_reason: StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON,
      blocked_until: 5.minutes.from_now
    )

    described_class.clear!(workflow, start_blocked_reason: StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON)

    expect(workflow.work_unit.reload).to have_attributes(state: "running", blocked_reason: nil)
  end
end
