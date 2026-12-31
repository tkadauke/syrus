require "rails_helper"

RSpec.describe StackPublicationVerifier do
  let_it_be(:job) do
    Factories.job_record(
      user: owner, repository: repository, issue_number: 91, pr_number: 91,
      branch_name: "syrus/child", state: "approved"
    )
  end
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let(:workflow) { Workflows::StackRebase.instantiate(job: job) }
  let(:client) { GithubClient.new(user: owner, access_token: "ghp_test") }
  let(:head_sha) { "c" * 40 }
  let(:base_sha) { "b" * 40 }
  let(:entry) do
    {
      "job_id" => job.id,
      "pr_number" => job.pr_number,
      "branch_name" => job.branch_name,
      "base_branch" => repository.default_branch,
      "parent_job_id" => nil
    }
  end
  def stub_live_state(remote: head_sha, head: head_sha, base: repository.default_branch, sha: base_sha)
    url = "https://api.github.com/repos/#{repository.slug}"
    headers = { "Content-Type" => "application/json" }
    stub_request(:get, "#{url}/git/refs/heads/#{job.branch_name}")
      .to_return(body: { object: { sha: remote } }.to_json, headers: headers)
    pr = { head: { sha: head }, base: { ref: base, sha: sha }, mergeable: true, mergeable_state: "clean" }
    stub_request(:get, "#{url}/pulls/#{job.pr_number}").to_return(body: pr.to_json, headers: headers)
  end

  let(:verifier) do
    described_class.new(workflow: workflow, repository: repository, user: owner, client: client)
  end

  it "rejects a publication plan without an intended head SHA before reading provider state" do
    expect {
      verifier.verify!(entries: [ entry ], expected_heads: {}, publication_mode: "already_correct")
    }.to raise_error(described_class::Mismatch) { |error|
      expect(error.evidence).to include("job_id" => job.id, "pr_number" => job.pr_number, "expected_head_sha" => nil)
    }
  end

  it "rejects a publication plan without a pull request number before reading provider state" do
    expect {
      verifier.verify!(entries: [ entry.merge("pr_number" => nil) ], expected_heads: { job.id => head_sha }, publication_mode: "already_correct")
    }.to raise_error(described_class::Mismatch) { |error|
      expect(error.evidence).to include("job_id" => job.id, "expected_head_sha" => head_sha, "pr_number" => nil)
    }
  end

  it "reports all live branch, pull request, and topology postcondition mismatches" do
    parent = Factories.job_record(
      user: owner, repository: repository, issue_number: 92, pr_number: 92,
      branch_name: "syrus/parent", state: "approved"
    )
    job.update_columns(parent_job_id: parent.id)
    stub_live_state(remote: "r" * 40, head: "p" * 40, base: "wrong-base")

    expect {
      verifier.verify!(entries: [ entry ], expected_heads: { job.id => head_sha }, publication_mode: "rewritten")
    }.to raise_error(described_class::Mismatch) { |error|
      expect(error.evidence).to include(
        "remote_head_sha" => "r" * 40, "pr_head_sha" => "p" * 40, "expected_head_sha" => head_sha,
        "live_base" => "wrong-base", "expected_base" => parent.branch_name,
        "live_parent_job_id" => parent.id, "expected_parent_job_id" => nil
      )
      expect(error.evidence.fetch("mismatches")).to include(
        a_string_including("r" * 40, head_sha), a_string_including("p" * 40, head_sha),
        a_string_including("wrong-base", parent.branch_name), a_string_including(parent.id.to_s)
      )
    }
  end

  it "fails when live SHAs cannot support commits-behind recomputation" do
    stub_live_state(sha: nil)

    expect {
      verifier.verify!(entries: [ entry ], expected_heads: { job.id => head_sha }, publication_mode: "already_correct")
    }.to raise_error(described_class::Mismatch) { |error|
      expect(error.evidence).to include("remote_head_sha" => head_sha, "pr_head_sha" => head_sha)
      expect(error.evidence).not_to have_key("base_sha")
      expect(error.evidence).not_to have_key("mismatches")
    }
  end

  it "fails when commits-behind cannot be derived from matching live state" do
    stub_live_state
    allow(CommitsBehindCalculator).to receive(:call).and_return(nil)

    expect {
      verifier.verify!(entries: [ entry ], expected_heads: { job.id => head_sha }, publication_mode: "already_correct")
    }.to raise_error(described_class::Mismatch) { |error|
      expect(error.evidence).to include("pr_head_sha" => head_sha, "base_sha" => base_sha)
    }
  end
end
