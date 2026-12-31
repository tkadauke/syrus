require "rails_helper"

RSpec.describe JobDetachPostconditionVerifier do
  let_it_be(:owner) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: owner, default_branch: "main") }
  let_it_be(:parent) { Factories.job_record(user: owner, repository: repository, branch_name: "syrus/parent") }
  let_it_be(:job) do
    Factories.job_record(
      user: owner, repository: repository, branch_name: "syrus/child", pr_number: 42, parent_job: parent
    )
  end
  let(:head) { "a" * 40 }

  def verify!(live_head: head, live_base: "main")
    headers = { "Content-Type" => "application/json" }
    url = "https://api.github.com/repos/#{repository.slug}"
    stub_request(:get, "#{url}/git/refs/heads/#{job.branch_name}").to_return(headers: headers, body: { object: { sha: head } }.to_json)
    stub_request(:get, "#{url}/pulls/42").to_return(headers: headers, body: { head: { sha: live_head }, base: { ref: live_base } }.to_json)
    described_class.verify!(
      job: job, destination_base: "main", expected_head: head, former_parent_id: parent.id
    )
  end

  it "accepts a detached Job when the remote branch and PR agree" do
    job.update!(parent_job: nil)

    expect(verify!).to include("remote_head" => head, "pr_head" => head, "pr_base" => "main", "parent_job_id" => nil)
  end

  it "reports a stale pull-request head" do
    job.update!(parent_job: nil)

    expect { verify!(live_head: "b" * 40) }.to raise_error(described_class::Mismatch)
  end

  it "reports a stale pull-request base" do
    job.update!(parent_job: nil)

    expect { verify!(live_base: "syrus/parent") }.to raise_error(described_class::Mismatch)
  end

  it "reports a residual derived stack parent" do
    expect { verify! }.to raise_error(described_class::Mismatch)
  end

  it "reports a residual explicit dependency" do
    job.update!(parent_job: nil)
    JobDependency.create!(job: job, depends_on_job: parent, source: "manual", satisfaction_mode: "success")

    expect { verify! }.to raise_error(described_class::Mismatch)
  end
end
