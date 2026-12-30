require "rails_helper"

RSpec.describe Job::ApprovalUnapprover do
  let(:user) { Factories.user(github_token: "operator-pat", email_address: "operator@example.com") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:job) { Factories.job(repository: repository, issue_number: 42) }
  let(:reviews_url) { "https://api.github.com/repos/acme/widgets/pulls/123/reviews" }
  let(:reviews) { %r{api[.]github[.]com/repos/acme/widgets/pulls/123/reviews(?:[?]|$)} }

  def stub_dismissal(id)
    stub_request(:put, "#{reviews_url}/#{id}/dismissals")
      .with(body: hash_including(message: "Dismissed via Syrus."))
      .to_return_json(body: { id:, state: "DISMISSED" })
  end

  before do
    job.update!(pr_number: 123, state: "implemented")
    job.approve!(via: "operator") if job.may_approve?
  end

  it "dismisses the review Syrus itself filed and recorded a review id for" do
    job.update!(approval_evidence: { "github_review_id" => 555 })
    dismissal = stub_dismissal(555)
    no_lookup = stub_request(:get, reviews).to_return_json(body: [])

    result = described_class.call(job: job, user: user)
    expect(no_lookup).not_to have_been_requested
    expect(dismissal).to have_been_requested

    expect(job.reload).to be_implemented
    expect(result.review_id).to eq(555)
    expect(result.message).to eq("GitHub review dismissed.")
  end

  it "looks up and dismisses the GitHub review when no github_review_id was ever captured (raw GitHub approval)" do
    job.update!(approval_evidence: {})
    stub_request(:get, reviews).to_return_json(body: [
      { id: 777, state: "APPROVED" }
    ])
    dismissal = stub_dismissal(777)

    result = described_class.call(job: job, user: user)
    expect(dismissal).to have_been_requested

    expect(job.reload).to be_implemented
    expect(result.review_id).to be_nil
    expect(result.message).to eq("GitHub review dismissed.")
  end

  it "is a no-op when the job may not be unapproved, instead of dismissing a stale review" do
    job.update!(approval_evidence: { "github_review_id" => 555 })
    job.unapprove! if job.may_unapprove?
    expect(job.reload).not_to be_approved
    no_dismissal = stub_request(:put, %r{/reviews/\d+/dismissals}).to_return(status: 200)
    no_lookup = stub_request(:get, reviews).to_return_json(body: [])

    result = described_class.call(job: job, user: user)
    expect(no_lookup).not_to have_been_requested
    expect(no_dismissal).not_to have_been_requested

    expect(result.review_id).to be_nil
    expect(result.github_result).to be_nil
  end
end
