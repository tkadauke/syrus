require "rails_helper"

RSpec.describe PendingActions::ApproveJob do
  let_it_be(:_bootstrap_admin) { Factories.user(admin: true) }
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:, auto_merge_enabled: true) }
  let_it_be(:job) { Factories.job_record(user:, repository:, state: "implemented") }
  let_it_be(:action) do
    ChatSession.create!(user:, repository:).pending_actions.create!(
      action: "approve_job", requested_by: "agent", payload: { "job_id" => job.id }
    )
  end

  it "returns the durable Job from a successful approval receipt" do
    Jobs::ApprovalCommand.call(job:, user:, perform_side_effects: false)

    expect(described_class.new(action).execute).to eq(job)
    expect(job.reload).to be_approved
    expect(job.job_approvals.pluck(:user_id)).to eq([ user.id ])
  end

  it "turns a retryable contention receipt into an actionable pending-action failure" do
    result = Jobs::ApprovalCommand::Result.new(
      status: :retryable, job:, approval_created: false, landing_workflow: nil, github_message: nil
    )
    allow(Jobs::ApprovalCommand).to receive(:call).and_return(result)

    expect { action.confirm!(user:) }
      .to raise_error(ArgumentError)
    expect(action.reload).to have_attributes(
      execution_status: "failed",
      execution_error: a_string_matching(/temporarily blocked by database contention; retry/)
    )
    expect(job.reload).to be_implemented
  end
end
