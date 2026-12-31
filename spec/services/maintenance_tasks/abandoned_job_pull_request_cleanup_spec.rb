require "rails_helper"

RSpec.describe MaintenanceTasks::Definitions::AbandonedJobPullRequestCleanup do
  let(:definition) { described_class.new }
  let_it_be(:user) { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) { Factories.repository(user:, owner: "acme", name: "widgets") }
  let(:task) { MaintenanceTask.new(checkpoint: {}) }

  def closed_job(reason, **attrs)
    Factories.job_record(user:, repository:, state: "closed", closure_reason: reason,
                         pr_number: 17, branch_name: "syrus/issue-42", **attrs)
  end

  it "is registered" do
    expect(MaintenanceTasks::Registry.fetch("abandoned_job_pull_request_cleanup")).to be_a(described_class)
  end

  it "cleans up abandoned closed Jobs (legacy names included) and converges once outcomes are recorded" do
    cancelled = closed_job("cancelled")
    legacy = closed_job("operator_cancelled", issue_number: 43, pr_number: 18, branch_name: "syrus/issue-43")
    gave_up = closed_job("too_many_failures", issue_number: 44, pr_number: 19, branch_name: "syrus/issue-44")
    branch_only = closed_job("too_many_failures", issue_number: 49, pr_number: nil, branch_name: "syrus/issue-49")
    closed_job("pr_merged", issue_number: 45)
    closed_job("pr_closed", issue_number: 46)
    closed_job("cancelled", issue_number: 47, pr_number: nil, branch_name: "syrus/issue-47", branch_deleted_at: 1.day.ago)
    closed_job("cancelled", issue_number: 48, pr_repository_id: Factories.repository(user:, owner: "up", name: "widgets").id)
    api = "https://api.github.com/repos/#{repository.slug}"
    # Diff snapshots normally require a prepared checkout.
    allow(DiffReviewVersions::FinalSnapshot).to receive(:materialize)
      .and_return(DiffReviewVersions::FinalSnapshot::Result.new(version: "existing", status: :existing, reason: nil))
    stub_request(:get, %r{\A#{Regexp.escape(api)}/pulls\?}).to_return_json(body: [])
    [ cancelled, legacy, gave_up ].each do |job|
      stub_request(:get, "#{api}/pulls/#{job.pr_number}").to_return_json(
        body: { state: "open", merged: false, head: { ref: job.branch_name, repo: { full_name: repository.slug } } }
      )
      stub_request(:patch, "#{api}/pulls/#{job.pr_number}").with(body: hash_including("state" => "closed"))
        .to_return_json(status: job == legacy ? 403 : 200, body: { state: "closed" })
      stub_request(:post, "#{api}/issues/#{job.pr_number}/comments").to_return_json(body: { id: 1 })
    end
    expected = { cancelled => "closed", legacy => "failed", gave_up => "closed", branch_only => "not_applicable" }
    expected.each_key do |job|
      Factories.run(job:, state: "succeeded", head_sha: "head-sha")
      stub_request(:get, "#{api}/git/refs/heads/#{job.branch_name}").to_return_json(body: { object: { sha: "head-sha" } })
      stub_request(:delete, "#{api}/git/refs/heads/#{job.branch_name}").to_return(status: 204)
    end

    expect(definition.estimate_total_units).to eq(4)

    result = definition.perform_batch(task)

    expected.each do |job, status|
      outcome = StateTransition.for_subject(job).where(to_state: "closed").recent.first.metadata.fetch(AbandonedJobCleanup::OUTCOME_KEY)
      expect(outcome.dig("pull_request", "status")).to eq(status)
      expect(outcome.dig("branch", "status")).to eq("deleted")
      expect(job.reload.branch_deleted_at).to be_present
    end
    expect(result).to have_attributes(done: true, processed: 4, failed: 1, non_blocking_failures: true)
    expect(result.message).to include("closed 2 PR(s)", "deleted 4 branch(es)")
    expect(definition.estimate_total_units).to eq(0)
  end
end
