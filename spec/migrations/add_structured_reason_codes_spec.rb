require "rails_helper"
require Rails.root.join("db/migrate/20261226141545_add_structured_reason_codes")

RSpec.describe AddStructuredReasonCodes do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  it "backfills legacy stalled confirmations so late completion remains structured" do
    job = Factories.job(repository: repository)
    action = chat_session.pending_actions.create!(action: "cancel_job", payload: { "job_id" => job.id })
    action.update_columns(
      state: "failed",
      execution_status: "failed",
      execution_error: "ChatPendingAction::ConfirmationStalled: confirmation stopped without recording an outcome",
      execution_error_code: nil
    )

    described_class.new.up

    expect(action.reload.execution_error_code).to eq("ChatPendingAction::ConfirmationStalled")
    expect(action.complete_confirmation!(job)).to be(true)
    expect(action.reload.execution_status).to eq("completed_after_timeout")
  end

  it "does not classify unrelated legacy error copy as a stalled confirmation" do
    job = Factories.job(repository: repository)
    action = chat_session.pending_actions.create!(action: "cancel_job", payload: { "job_id" => job.id })
    action.update_columns(
      state: "failed",
      execution_error: "RuntimeError: mentions ChatPendingAction::ConfirmationStalled later",
      execution_error_code: nil
    )

    described_class.new.up

    expect(action.reload.execution_error_code).to be_nil
  end
end
