require "rails_helper"
require "ostruct"

RSpec.describe AbandonedJobCleanup do
  let_it_be(:user) { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:api) { "https://api.github.com/repos/acme/widgets" }
  let(:json) { { "Content-Type" => "application/json" } }
  let(:branch) { "syrus/issue-42-fix-widgets" }

  before do
    allow(DiffReviewVersions::FinalSnapshot).to receive(:materialize)
      .and_return(OpenStruct.new(materialized?: true, reason: "existing_final_snapshot"))
  end

  def abandoned_job(reason: "cancelled", pr_number: 17, branch_name: branch, **attrs)
    job = Factories.job_record(user:, repository:, state: "implemented", pr_number:, branch_name:, **attrs)
    job.runs.create!(trigger_kind: "initial", agent_provider: job.agent_provider, head_sha: "head-sha") if branch_name
    StateTransition.with_source("operator", user:, metadata: { "actor_type" => "human", "via" => "UI" }) do
      job.close_with_reason!(reason, references: reason == "superseded" ? [ { "type" => "job", "id" => 1 } ] : [])
    end
    job
  end

  def stub_pull_request(state: "open", merged: false, head_ref: branch, head_repo: "acme/widgets", number: 17)
    stub_request(:get, "#{api}/pulls/#{number}").to_return(
      status: 200, headers: json,
      body: { number:, state:, merged:, head: { ref: head_ref, repo: { full_name: head_repo } } }.to_json
    )
  end

  def stub_close(number: 17, status: 200)
    stub_request(:patch, "#{api}/pulls/#{number}").with(body: hash_including("state" => "closed"))
      .to_return(status:, headers: json, body: { number:, state: "closed" }.to_json)
  end

  def stub_comment(number: 17)
    stub_request(:post, "#{api}/issues/#{number}/comments").to_return(status: 201, headers: json, body: { id: 1 }.to_json)
  end

  def stub_branch(sha: "head-sha", open_prs: [])
    stub_request(:get, "#{api}/git/refs/heads/#{branch}")
      .to_return(status: 200, headers: json, body: { ref: "refs/heads/#{branch}", object: { sha: } }.to_json)
    stub_request(:get, %r{\A#{Regexp.escape(api)}/pulls\?.*state=open})
      .to_return(status: 200, headers: json, body: open_prs.to_json)
    stub_request(:delete, "#{api}/git/refs/heads/#{branch}").to_return(status: 204)
  end

  def outcome_for(job)
    StateTransition.for_subject(job).where(to_state: "closed").recent.first.metadata[described_class::OUTCOME_KEY]
  end

  it "closes the open Syrus PR with a comment, deletes the branch, and records the outcome" do
    job = abandoned_job
    stub_pull_request
    close = stub_close
    comment = stub_comment
    stub_branch

    outcome = described_class.call(job:)

    expect(close).to have_been_requested
    expect(comment.with(body: /closed as `cancelled`/)).to have_been_requested
    expect(a_request(:delete, "#{api}/git/refs/heads/#{branch}")).to have_been_made
    expect(job.reload.branch_deleted_at).to be_present
    expect(outcome).to include("closure_reason" => "cancelled")
    expect(outcome_for(job)).to include(
      "pull_request" => include("status" => "closed", "number" => 17, "comment" => "posted"),
      "branch" => include("status" => "deleted", "name" => branch)
    )
    # The closure provenance is kept beside the cleanup outcome.
    expect(StateTransition.for_subject(job).where(to_state: "closed").recent.first.metadata).to include("actor_type" => "human")
  end

  # NY52 (decided A): reopening a Job whose PR this cleanup closed and whose
  # branch it deleted kept the closed PR number, so the PR poller flagged it
  # upstream_pr_closed and closed the Job again after the grace period.
  # The reopened Job forgets that PR and branch; its next run publishes anew.
  it "lets a reopened Job forget the PR and branch the cleanup closed" do
    job = abandoned_job
    stub_pull_request
    stub_close
    stub_comment
    stub_branch
    described_class.call(job:)

    job.reload.reopen!
    job.save!

    expect(job.reload).to have_attributes(pr_number: nil, branch_name: nil, branch_deleted_at: nil, pr_repository_id: nil)
  end

  it "keeps the PR of a reopened Job when the cleanup did not close it" do
    job = abandoned_job
    stub_pull_request(head_repo: "someone/fork")

    described_class.call(job:)
    job.reload.reopen!
    job.save!

    expect(job.reload).to have_attributes(pr_number: 17, branch_name: branch)
  end

  it "applies to replaced, declined, gave-up, and cancelled closures but not delivered or external ones" do
    applicable = %w[superseded duplicate merged_into split obsolete wont_do out_of_scope infeasible
                    too_many_failures too_many_workflows repair_exhausted cancelled]
    not_applicable = %w[pr_merged not_needed implemented_elsewhere pr_closed external_pr_closed issue_closed
                        syrus_stop main_grader local_mode_cancelled]

    (applicable + not_applicable).each do |reason|
      job = Job.new(state: "closed", closure_reason: reason, kind: "issue", repository:, pr_number: 17, branch_name: branch)
      expect(described_class.applicable?(job)).to eq(applicable.include?(reason)), reason
    end
  end

  it "is idempotent: an already closed PR and deleted branch are only recorded" do
    job = abandoned_job
    stub_pull_request(state: "closed")
    stub_request(:get, "#{api}/git/refs/heads/#{branch}").to_return(status: 404, headers: json, body: "{}")
    stub_request(:get, %r{\A#{Regexp.escape(api)}/pulls\?}).to_return(status: 200, headers: json, body: "[]")

    outcome = described_class.call(job:)

    expect(a_request(:patch, "#{api}/pulls/17")).not_to have_been_made
    expect(a_request(:delete, %r{git/refs})).not_to have_been_made
    expect(outcome.dig("pull_request", "status")).to eq("already_closed")
    expect(outcome.dig("branch", "status")).to eq("deleted")
    expect(job.reload.branch_deleted_at).to be_present
  end

  it "leaves a PR whose head is on a fork or is not the Job's Syrus branch" do
    job = abandoned_job
    stub_pull_request(head_repo: "someone/widgets")
    stub_branch

    expect(described_class.call(job:).dig("pull_request", "status")).to eq("skipped")

    other = abandoned_job(pr_number: 18, issue_number: 43, branch_name: nil)
    stub_pull_request(number: 18, head_ref: "feature/by-hand")

    expect(described_class.call(job: other)["pull_request"]).to include("status" => "skipped",
                                                                         "reason" => "pull request head is not this Job's Syrus branch")
    expect(a_request(:patch, %r{/pulls/1[78]\z})).not_to have_been_made
  end

  it "keeps a branch an open stacked child still builds on" do
    job = abandoned_job
    Factories.job_record(user:, repository:, state: "implemented", issue_number: 44, parent_job_id: job.id)
    stub_pull_request
    stub_close
    stub_comment
    stub_branch

    outcome = described_class.call(job:)

    expect(outcome.dig("pull_request", "status")).to eq("closed")
    expect(outcome["branch"]).to include("status" => "protected", "reason" => "branch is still required by open stacked or dependent work")
    expect(a_request(:delete, %r{git/refs})).not_to have_been_made
    expect(job.reload.branch_deleted_at).to be_nil
  end

  it "does not close a PR another open Job still tracks" do
    job = abandoned_job
    Factories.job_record(user:, repository:, state: "implemented", issue_number: 45, pr_number: 17)
    stub_branch

    expect(described_class.call(job:)["pull_request"]).to include("status" => "skipped", "reason" => "tracked by another open Job")
    expect(a_request(:get, "#{api}/pulls/17")).not_to have_been_made
  end

  it "records a GitHub failure without raising or reopening the Job" do
    job = abandoned_job
    stub_pull_request
    stub_close(status: 500)
    stub_branch(open_prs: [ { number: 17, head: { ref: branch }, base: { ref: "main" } } ])

    outcome = nil
    expect { outcome = described_class.call(job:) }.not_to raise_error

    expect(outcome.dig("pull_request", "status")).to eq("failed")
    expect(outcome.dig("branch", "status")).to eq("protected")
    expect(job.reload).to be_closed
    expect(outcome_for(job).dig("pull_request", "status")).to eq("failed")
  end

  it "ignores delivered, external, and external_pr closures" do
    merged = abandoned_job(reason: "pr_merged")
    pr_closed = abandoned_job(reason: "pr_closed", issue_number: 46)
    [ merged, pr_closed ].each { |job| expect(described_class.call(job:)).to be_nil }
    expect(a_request(:any, /api.github.com/)).not_to have_been_made

    # CloseExternalPrJob owns an ingested outside PR.
    external = Job.new(state: "closed", closure_reason: "cancelled", kind: "external_pr", repository:,
                       external_pr_number: 99, pr_number: 99, branch_name: branch)
    expect(described_class.applicable?(external)).to be(false)
  end

  it "skips fork-review Jobs whose branch may back an upstream PR" do
    upstream = Factories.repository(user:, owner: "upstream", name: "widgets")
    job = abandoned_job(pr_repository_id: upstream.id)

    expect(described_class.call(job:)).to be_nil
    expect(a_request(:any, /api.github.com/)).not_to have_been_made
  end
end
