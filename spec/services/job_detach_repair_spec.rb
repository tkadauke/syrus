require "rails_helper"

RSpec.describe JobDetachRepair do
  let_it_be(:owner) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: owner, default_branch: "main") }
  let_it_be(:parent) { Factories.job_record(user: owner, repository: repository, issue_number: 10066, pr_number: 10066, branch_name: "syrus/parent", state: "implemented") }
  let_it_be(:job) { Factories.job_record(user: owner, repository: repository, issue_number: 10068, pr_number: 10068, branch_name: "syrus/child", parent_job: parent, state: "implemented") }
  let_it_be(:dependency) { JobDependency.create!(job: job, depends_on_job: parent, source: "manual", satisfaction_mode: "success") }
  let(:head) { "a" * 40 }
  let(:former_parent_head) { "b" * 40 }
  let(:owned_patch_base_sha) { "c" * 40 }
  let(:url) { "https://api.github.com/repos/#{repository.slug}" }
  let(:pr_url) { "#{url}/pulls/10068" }
  let(:branch_url) { "#{url}/git/refs/heads/#{job.branch_name}" }
  let(:headers) { { "Content-Type" => "application/json" } }

  def call_repair(auto_rebase)
    described_class.call(
      job: job, destination_base: "main", reason: "Repair accidental parent.", requested_by: "chat_agent",
      former_parent_id: parent.id, former_parent_head: former_parent_head,
      owned_patch_base_sha: owned_patch_base_sha, confirmed_head: head, auto_rebase: auto_rebase
    )
  end

  before do
    stub_request(:patch, pr_url).with(body: hash_including(base: "main")).to_return(status: 200)
    stub_request(:get, branch_url).to_return(headers: headers, body: { object: { sha: head } }.to_json)
    stub_request(:get, pr_url).to_return(headers: headers, body: { head: { sha: head }, base: { ref: "main" } }.to_json)
    allow(PrStackFooter).to receive(:refresh!)
  end

  it "cleanly detaches, retargets, removes the former-parent dependency, verifies, and wakes landing" do
    rebase = -> { AutoRebase::Result.new(true, "rebased", "ok", changed: true, pre_sha: former_parent_head, post_sha: head, base_sha: owned_patch_base_sha) }

    result = nil
    expect { result = call_repair(rebase) }.to have_enqueued_job(LandingQueueProcessorJob)

    expect(result.status).to eq("verified")
    expect(job.reload.parent_job).to be_nil
    expect(job.dependencies.where(depends_on_job: parent)).to be_empty
    expect(WebMock).to have_requested(:patch, pr_url).with(body: hash_including(base: "main"))
  end

  it "uses an agentic rebase workflow only for a deterministic conflict" do
    # Keep the stack resolver from repinning the old parent during dispatch.
    job.update!(dependencies_overridden_at: Time.current)
    conflict = AutoRebase::Result.new(false, "conflict", nil, pre_sha: head, base_sha: "c" * 40)
    result = call_repair(-> { conflict })

    expect(result.status).to eq("conflict_fallback")
    workflow = result.workflow.reload
    expect(workflow).to have_attributes(trigger_kind: "rebase", job: job)
    expect(workflow.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT)).to eq("main")
    expect(workflow.artifact("detach_job")).to include(
      "destination_base" => "main", "former_parent_id" => parent.id,
      "former_parent_head" => former_parent_head, "owned_patch_base_sha" => owned_patch_base_sha,
      "confirmed_head" => head
    )
    expect(workflow.runs).not_to be_empty
    expect(job.reload.parent_job).to eq(parent)
  end

  it "surfaces lease rejection without changing topology or retargeting the PR" do
    rejected = -> { AutoRebase::Result.new(false, "lease_rejected", "remote moved", pre_sha: head) }

    expect {
      call_repair(rejected)
    }.to raise_error(ArgumentError)

    expect(job.reload.parent_job).to eq(parent)
    expect(WebMock).not_to have_requested(:patch, pr_url)
    expect(dependency.reload).to be_present
  end

  it "does not mutate topology when the owned patch is already on the destination base" do
    landed = lambda do
      AutoRebase::Result.new(
        true, AutoRebase::ALREADY_LANDED_REASON, "no commits left ahead of main",
        changed: false, pre_sha: head, post_sha: "d" * 40, base_sha: "d" * 40
      )
    end

    expect { call_repair(landed) }.to raise_error(ArgumentError)

    expect(job.reload.parent_job).to eq(parent)
    expect(WebMock).not_to have_requested(:patch, pr_url)
    expect(dependency.reload).to be_present
  end

  it "refuses to act when the confirmed parent relationship changed" do
    job.update!(parent_job: nil)

    expect { call_repair(-> { raise "unexpected rebase after parent change" }) }
      .to raise_error(ArgumentError)
  end

  it "leaves topology intact when PR retargeting fails so retry can recover visibly" do
    stub_request(:patch, pr_url).to_return(status: 422)

    expect {
      described_class.finalize!(job: job, destination_base: "main", expected_head: head, reason: "Repair accidental parent.")
    }.to raise_error(Octokit::UnprocessableEntity)

    expect(job.reload.parent_job).to eq(parent)
    expect(dependency.reload).to be_present
  end

  it "can retry finalization after a prior publication already moved the branch" do
    evidence = described_class.finalize!(job: job, destination_base: "main", expected_head: head, reason: "Retry partial repair.")

    expect(evidence).to include("remote_head" => head, "pr_base" => "main", "parent_job_id" => nil)
    expect(job.reload.parent_job).to be_nil
  end

  # Regression: with no resolvable former parent, the cleanup matched
  # depends_on_job_id IS NULL and destroyed every Epic and pending dependency.
  it "keeps Epic and pending dependencies when no former parent can be resolved" do
    job.update!(parent_job: nil)
    dependency.destroy!
    epic = Factories.epic(user: owner, repository: repository)
    epic_dependency = JobDependency.create!(job: job, depends_on_epic: epic, source: "manual", satisfaction_mode: "success")

    described_class.finalize!(job: job, destination_base: "main", expected_head: head, reason: "Retry partial repair.")

    expect(epic_dependency.reload).to be_present
  end

  it "fails postcondition verification instead of reporting success on stale live state" do
    stub_request(:get, branch_url).to_return(headers: headers, body: { object: { sha: "d" * 40 } }.to_json)

    expect {
      described_class.finalize!(job: job, destination_base: "main", expected_head: head, reason: "Repair accidental parent.")
    }.to raise_error(JobDetachPostconditionVerifier::Mismatch)
  end
end
