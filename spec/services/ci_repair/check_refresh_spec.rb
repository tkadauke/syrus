require "rails_helper"

RSpec.describe CiRepair::CheckRefresh do
  let_it_be(:user) { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "implemented", pr_number: 7, pr_checks_state: "pending") }
  let(:sha) { "abc1234567890000000000000000000000000000" }
  let(:base_sha) { "base123456789000000000000000000000000000" }
  def stub_checks(*checks)
    stub_request(:get, %r{api\.github\.com/repos/acme/widgets/commits/#{sha}/check-runs(?:\?|\z)})
      .to_return_json(body: { check_runs: checks.map { |check| check.merge(status: "completed") } })
  end

  before do
    stub_request(:get, "https://api.github.com/repos/acme/widgets/pulls/7")
      .to_return_json(body: { head: { sha: }, base: { sha: base_sha } })
  end

  it "updates cached check state and returns failing check details" do
    stub_checks(
      { name: "build", conclusion: "failure", output: { summary: "failed" }, html_url: "https://github.com/checks/1", app: { slug: "github-actions" } },
      { name: "lint", conclusion: "success", output: { summary: "passed" }, html_url: "https://github.com/checks/2", app: { slug: "github-actions" } }
    )

    result = described_class.call(job)

    expect(job.reload).to have_attributes(pr_checks_sha: sha, pr_checks_state: "failing")
    expect(result.payload).to include(job_id: job.id, head_sha: sha, base_sha: base_sha, previous_pr_checks_state: "pending", pr_checks_state: "failing")
    expect(result.payload.fetch(:refreshed_providers)).to eq([ "github-actions" ])
    expect(result.payload.fetch(:refreshed_checks)).to include(
      include(name: "build", provider: "github-actions", details_url: "https://github.com/checks/1"),
      include(name: "lint", provider: "github-actions", details_url: "https://github.com/checks/2")
    )
    expect(result.payload.fetch(:failing_checks)).to include(
      include(name: "build", provider: "github-actions", details_url: "https://github.com/checks/1")
    )
  end
end
