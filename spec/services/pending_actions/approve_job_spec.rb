require "rails_helper"

RSpec.describe PendingActions::ApproveJob do
  let!(:_bootstrap_admin) { Factories.user(admin: true) }
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:, auto_merge_enabled: true) }
  let(:job) { Factories.job_record(user:, repository:, state: "implemented") }
  let(:action) do
    ChatSession.create!(user:, repository:).pending_actions.create!(
      action: "approve_job", requested_by: "agent", payload: { "job_id" => job.id }
    )
  end

  it "returns the durable Job from a successful approval receipt" do
    result = Jobs::ApprovalCommand::Result.new(
      status: :already_applied, job:, approval_created: false, landing_workflow: nil, github_message: nil
    )
    allow(Jobs::ApprovalCommand).to receive(:call).and_return(result)

    expect(described_class.new(action).execute).to eq(job)
    expect(Jobs::ApprovalCommand).to have_received(:call).with(job:, user:)
  end

  it "turns a retryable contention receipt into an actionable pending-action failure" do
    result = Jobs::ApprovalCommand::Result.new(
      status: :retryable, job:, approval_created: false, landing_workflow: nil, github_message: nil
    )
    allow(Jobs::ApprovalCommand).to receive(:call).and_return(result)

    expect { action.confirm!(user:) }
      .to raise_error(ArgumentError, /temporarily blocked by database contention; retry/)
    expect(action.reload).to have_attributes(
      execution_status: "failed",
      execution_error: a_string_matching(/temporarily blocked by database contention; retry/)
    )
    expect(job.reload).to be_implemented
  end
end
