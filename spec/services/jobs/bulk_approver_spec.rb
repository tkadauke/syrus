require "rails_helper"

RSpec.describe Jobs::BulkApprover do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  def implemented_job(issue_number:)
    Factories.job_record(user: user, repository: repository, issue_number: issue_number, state: "implemented")
  end

  it "approves every eligible job and stamps approval metadata" do
    first = implemented_job(issue_number: 1)
    second = implemented_job(issue_number: 2)

    result = described_class.call([ first, second ], via: "bulk", by_user: user, evidence: { "batch_id" => "abc" })

    expect(result).to be_success
    expect(result.approved).to contain_exactly(first, second)
    expect(result.failed).to be_empty
    expect(first.reload).to be_approved
    expect(first.approved_via).to eq("bulk")
    expect(first.approved_by_user).to eq(user)
    expect(first.approval_evidence).to eq({ "batch_id" => "abc" })
    expect(second.reload).to be_approved
  end

  it "excludes a job that becomes ineligible for approval between the caller's filter and the row lock" do
    stale = implemented_job(issue_number: 1)
    fresh = implemented_job(issue_number: 2)

    # A second instance closes the row while the caller still holds an eligible snapshot.
    Job.find(stale.id).update!(state: "closed")
    expect(stale).to be_implemented

    result = described_class.call([ stale, fresh ], via: "bulk", by_user: user)

    expect(result).to be_success
    expect(result.approved).to contain_exactly(fresh)
    expect(result.failed).to contain_exactly(stale)
    expect(stale.reload).to be_closed
    expect(stale.approved_via).to be_nil
    expect(fresh.reload).to be_approved
  end

  it "reports no successes when every job in the batch loses the race" do
    stale = implemented_job(issue_number: 1)
    Job.find(stale.id).update!(state: "closed")
    expect(stale).to be_implemented

    result = described_class.call([ stale ], via: "bulk", by_user: user)

    expect(result).not_to be_success
    expect(result.approved).to be_empty
    expect(result.failed).to contain_exactly(stale)
  end
end
