require "rails_helper"

RSpec.describe "Pending repair availability protocol" do
  let(:admin) { Factories.user(admin: true) }
  let(:repository) { Factories.repository(user: admin) }
  let(:chat_session) { ChatSession.create!(user: admin, repository: repository) }
  let(:job) { Factories.job_record(user: admin, repository: repository) }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial", state: "failed") }

  CASES = {
    "admin_retry_step" => [ PendingActions::AdminRetryStep, "retry_step", ->(context) { { "workflow_id" => context.workflow.id } } ],
    "retry_job" => [ PendingActions::RetryJob, "retry_step", ->(context) { { "job_id" => context.job.id, "mode" => "auto" } } ],
    "reenqueue_work" => [ PendingActions::ReenqueueWork, "release_lock", ->(context) { { "job_id" => context.job.id } } ],
    "cancel_stale_work" => [ PendingActions::CancelStaleWork, "release_lock", ->(context) { { "job_id" => context.job.id } } ],
    "reconcile_job_state" => [ PendingActions::ReconcileJobState, "reconcile", ->(context) { { "job_id" => context.job.id, "mode" => "auto" } } ],
    "emergency_land" => [ PendingActions::EmergencyLand, "break_glass", ->(context) { { "job_id" => context.job.id, "head_sha" => "a" * 40 } } ],
    "rerun_ci_repair" => [ PendingActions::RerunCiRepair, "repair_ci", ->(context) { { "job_id" => context.job.id } } ],
    "reopen_job" => [ PendingActions::ReopenJob, "reopen", ->(context) { { "job_id" => context.job.id } } ],
    "admin_cleanup_workspace" => [ PendingActions::AdminCleanupWorkspace, "recheck_external", ->(context) { { "workflow_id" => context.workflow.id } } ],
    "force_rebase" => [ PendingActions::ForceRebase, "rebase", ->(context) { { "job_id" => context.job.id } } ],
    "rebase_job" => [ PendingActions::RebaseJob, "rebase", ->(context) { { "job_id" => context.job.id } } ]
  }.freeze

  def availability_entries(operation, available:)
    status = available ? "available" : "disabled"
    reason_code = available ? nil : "spec_precondition_lapsed"
    entry = Repairs::Availability::Entry.new(
      operation: operation,
      status: status,
      reason_code: reason_code,
      message: available ? "Available." : "The repair precondition no longer holds."
    )
    Repairs::Availability::OPERATIONS.index_with { entry }
  end

  CASES.each do |action_key, (command_class, operation, payload_builder)|
    it "refuses unavailable #{action_key} before persisting its card" do
      allow_any_instance_of(command_class).to receive(:validate_payload)
      allow(Repairs::Availability).to receive(:for)
        .and_return(availability_entries(operation, available: false))

      count_before = ChatPendingAction.count
      expect {
        chat_session.pending_actions.create!(
          action: action_key,
          requested_by: "agent",
          reason: "Repair the unavailable operation.",
          payload: instance_exec(self, &payload_builder)
        )
      }.to raise_error(ActiveRecord::RecordInvalid, /repair precondition no longer holds/)
      expect(ChatPendingAction.count).to eq(count_before)
    end

    it "cancels #{action_key} as typed moot when availability lapses before confirmation" do
      allow_any_instance_of(command_class).to receive(:validate_payload)
      entries = availability_entries(operation, available: true)
      allow(Repairs::Availability).to receive(:for) { entries }
      action = chat_session.pending_actions.create!(
        action: action_key,
        requested_by: "agent",
        reason: "Repair the operation.",
        payload: instance_exec(self, &payload_builder)
      )
      entries = availability_entries(operation, available: false)
      expect_any_instance_of(command_class).not_to receive(:execute)

      expect { action.confirm!(user: admin) }
        .to raise_error(PendingActions::PreconditionMoot, /repair precondition no longer holds/)
      expect(action.reload).to have_attributes(
        state: "cancelled",
        execution_status: "moot",
        execution_error_code: "spec_precondition_lapsed"
      )
    end
  end
end
