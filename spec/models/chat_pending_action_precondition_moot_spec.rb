require "rails_helper"

RSpec.describe ChatPendingAction, "confirmation preconditions" do
  let(:user) { Factories.user(admin: true) }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  it "checks a workflow retry independently of failed-step availability and rechecks it on confirmation" do
    job = Factories.job_with_completed_initial(repository:)
    payload = { "job_id" => job.id }
    step_retry = chat_session.pending_actions.build(action: "retry_job", payload: payload.merge("mode" => "failed_step"))
    expect(step_retry).not_to be_valid

    action = chat_session.pending_actions.create!(action: "retry_job", payload:)
    job.update!(state: "closed")
    expect { action.confirm! }.to raise_error(PendingActions::PreconditionMoot)
    expect(action.reload).to have_attributes(state: "cancelled", execution_error_code: "retry_unavailable")
    expect(job.workflows.where(trigger_kind: "retry")).to be_empty
  end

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
