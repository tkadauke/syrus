require "rails_helper"

RSpec.describe ApprovalFollowUpJob, type: :job do
  let(:user) { Factories.user(email_address: "operator@example.com", github_token: "operator-pat") }
  let(:repository) do
    Factories.repository(user:, owner: "acme", name: "widgets", auto_merge_enabled: true,
      approval_propagates_to_github: true)
  end
  let(:job) { Factories.job(repository:, issue_number: 42) }
  let(:reviews_url) { "https://api.github.com/repos/acme/widgets/pulls/123/reviews" }

  before do
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    job.update!(state: "implemented", pr_number: 123, branch_name: "syrus/issue-42",
      github_mergeable_state: "clean", mergeability_checked_at: Time.current)
    job.latest_workflow.update!(state: "succeeded")
    job.runs.where(state: Run::ACTIVE_STATES).update_all(state: "succeeded", finished_at: Time.current)
    WorkUnit.joins(:work_unit_members).where(work_unit_members: { job_id: job.id })
      .find_each { |unit| unit.mark_terminal!("succeeded") }
    stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/123").to_return_json(body: { user: { login: "pr-author" } })
    stub_request(:get, "https://api.github.com/user").to_return_json(body: { login: "operator-login" })
  end

  def approve!
    Jobs::ApprovalCommand.call(job:, user:)
  end

  it "leaves the GitHub review while the Job is still approved, then starts its landing" do
    states_at_review = []
    stub_request(:post, reviews_url).to_return_json(body: { id: 987 }).with do
      states_at_review << job.reload.state
      true
    end
    approve!

    perform_enqueued_jobs(only: described_class)

    expect(a_request(:post, reviews_url)).to have_been_made.once
    expect(states_at_review).to all(eq("approved"))
    expect(job.reload.approval_evidence).to include("github_review_id" => 987)
    expect(job).to be_landing
    expect(job.workflows.where(trigger_kind: "auto_merge")).to exist
  end

  it "starts the landing when the GitHub review fails" do
    stub_request(:post, reviews_url).to_return_json(status: 422, body: { message: "Review rejected" })
    approve!

    perform_enqueued_jobs(only: described_class)

    expect(job.reload).to be_landing
  end

  it "leaves no second review when it runs again" do
    review = stub_request(:post, reviews_url).to_return_json(body: { id: 987 })
    approve!
    follow_up = ActiveJob::Base.queue_adapter.enqueued_jobs.find { |queued| queued["job_class"] == described_class.name }

    2.times { ActiveJob::Base.execute(follow_up) }

    expect(review).to have_been_requested.once
    expect(job.reload).to be_landing
  end

  it "neither reviews nor lands an approval withdrawn before it ran" do
    review = stub_request(:post, reviews_url).to_return_json(body: { id: 987 })
    approve!
    job.reload.unapprove!

    perform_enqueued_jobs(only: described_class)

    expect(review).not_to have_been_requested
    expect(job.reload).to be_implemented
    expect(job.workflows.where(trigger_kind: "auto_merge")).not_to exist
  end

  it "is enqueued only once the caller's transaction commits" do
    stub_request(:post, reviews_url).to_return_json(body: { id: 987 })

    Job.transaction do
      approve!
      expect(described_class).not_to have_been_enqueued
    end

    expect(described_class).to have_been_enqueued.with(job, user)
  end
end
