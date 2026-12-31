require "rails_helper"

RSpec.describe WorkEngine::Reconciler, :ci_only do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:issue_url) { "https://api.github.com/repos/#{repository.slug}/issues/42" }

  def closed_job(**attrs)
    Factories.job_record(
      user: user, repository: repository, kind: "issue", issue_number: 42,
      state: "closed", closure_reason: "pr_merged", landed_sha: "abc123",
      finished_at: Time.current, **attrs
    )
  end

  it "repairs a landed Job whose source issue is still open" do
    job = closed_job
    stub_request(:get, issue_url).to_return_json(body: { number: 42, state: "open" })
    stub_request(:post, "#{issue_url}/comments").to_return_json(body: { id: 1 })
    stub_request(:patch, issue_url).to_return_json(body: { state: "closed" })

    result = described_class.call(source: "spec", job_id: job.id, execute_repairs: true)

    expect(result.issue_kinds).to include("landed_job_open_source_issue")
    expect(a_request(:patch, issue_url).with(body: hash_including("state" => "closed"))).to have_been_made.at_least_once
    expect(job.reload.source_issue_closed_at).to be_present
  end

  it "leaves investigation, cancelled, and closed-without-landing Jobs untouched" do
    investigation = closed_job(issue_number: 43, investigation: true)
    cancelled = closed_job(issue_number: 44, closure_reason: "cancelled", landed_sha: nil)
    unlanded = closed_job(issue_number: 45, closure_reason: "operator_closed", landed_sha: nil)

    [ investigation, cancelled, unlanded ].each do |job|
      result = described_class.call(source: "spec", job_id: job.id, execute_repairs: true)
      expect(result.issue_kinds).not_to include("landed_job_open_source_issue")
    end
    expect(a_request(:any, %r{/repos/#{repository.slug}/issues/(43|44|45)\b})).not_to have_been_made
  end
end
