require "rails_helper"

RSpec.describe PendingActions::AdminCleanupWorkspace do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:repository) { Factories.repository(user: admin) }
  let_it_be(:job) { Factories.job_record(user: admin, repository: repository) }
  let_it_be(:workflow) { Workflow.create!(job: job, trigger_kind: "initial", state: "failed") }
  let_it_be(:chat) { ChatSession.create!(user: admin, repository: repository) }

  def create_action
    chat.pending_actions.create!(
      action: "admin_cleanup_workspace",
      requested_by: "agent",
      reason: "Remove the unused workspace.",
      payload: { "workflow_id" => workflow.id }
    )
  end

  def add_running_step
    Step.create!(workflow: workflow, kind: "implement", position: 0, state: "running")
  end

  it "refuses the card while the workspace has active descendants" do
    add_running_step

    expect { create_action }
      .to raise_error(ActiveRecord::RecordInvalid) { |error| expect(error.record.errors[:payload]).to be_present }
  end

  it "cancels as moot when the workspace becomes active before confirmation" do
    action = create_action
    add_running_step

    expect { action.confirm!(user: admin) }
      .to raise_error(PendingActions::PreconditionMoot)
    expect(action.reload).to have_attributes(
      state: "cancelled", execution_status: "moot", execution_error_code: "workspace_in_use"
    )
  end
end
