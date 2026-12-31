require "rails_helper"

RSpec.describe ChatPendingAction, "confirmation preconditions" do
  let_it_be(:user) { Factories.user(admin: true) }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  it "records a typed precondition lapse as cancelled rather than failed" do
    action = chat_session.pending_actions.create!(
      action: "pause_landing_queue",
      requested_by: "agent",
      payload: {}
    )
    action.start_confirmation!(status: "running", step: "Starting...")

    action.fail_confirmation!(
      PendingActions::PreconditionMoot.new("The repair is no longer available.", reason_code: "no_failed_step")
    )

    expect(action.reload).to have_attributes(
      state: "cancelled",
      execution_status: "moot",
      execution_error_code: "no_failed_step"
    )
    expect(action).not_to be_failed
  end
end
