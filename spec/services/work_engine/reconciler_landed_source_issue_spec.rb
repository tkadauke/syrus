require "rails_helper"

RSpec.describe WorkEngine::Reconciler, :ci_only do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:client) { instance_double(GithubClient) }

  def closed_job(**attrs)
    Factories.job_record(
      user: user, repository: repository, kind: "issue", issue_number: 42,
      state: "closed", closure_reason: "pr_merged", landed_sha: "abc123",
      finished_at: Time.current, **attrs
    )
  end

  it "repairs a landed Job whose source issue is still open" do
    job = closed_job
    allow(GithubClient).to receive(:for_authorship).and_return(client)
    allow(client).to receive(:fetch_issue).and_return(OpenStruct.new(state: "open"))
    allow(client).to receive(:add_issue_comment)
    allow(client).to receive(:close_issue)

    result = described_class.call(source: "spec", job_id: job.id, execute_repairs: true)

    expect(result.issue_kinds).to include("landed_job_open_source_issue")
    expect(client).to have_received(:close_issue).with(repository.slug, 42)
    expect(job.reload.source_issue_closed_at).to be_present
  end

  it "leaves investigation, cancelled, and closed-without-landing Jobs untouched" do
    allow(GithubClient).to receive(:for_authorship)
    investigation = closed_job(issue_number: 43, investigation: true)
    cancelled = closed_job(issue_number: 44, closure_reason: "cancelled", landed_sha: nil)
    unlanded = closed_job(issue_number: 45, closure_reason: "operator_closed", landed_sha: nil)

    [ investigation, cancelled, unlanded ].each do |job|
      result = described_class.call(source: "spec", job_id: job.id, execute_repairs: true)
      expect(result.issue_kinds).not_to include("landed_job_open_source_issue")
    end
    expect(GithubClient).not_to have_received(:for_authorship)
  end
end
