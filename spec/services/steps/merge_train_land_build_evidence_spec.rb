require "rails_helper"

# When git cannot say whether a member's recorded commit is in what landed
# (the object is missing on this worker), the land step falls back to the
# build-time LandedCommit row this workflow wrote. After a merge-train rebase
# that row names the pre-rebase commit, which the rebase can have dropped
# (formal/SyrusModel/RebasedMembers.lean, indeterminate_build_evidence_counterexample).
RSpec.describe Steps::MergeTrainLand, "build-time evidence" do
  let_it_be(:job) do
    Factories.job_with_run(kind: "direct", issue_number: nil, state: "landing", branch_name: nil,
      workflow_attrs: { trigger_kind: "merge_train" }, step_attrs: { kind: "merge_train_land" })
  end
  let(:handler) { described_class.new(job.runs.sole) }
  let(:workflow) { handler.workflow }
  let_it_be(:train) { MergeTrain.create!(repository: job.repository, priority: "medium", base_branch: "main", integration_branch: "syrus/train") }
  let!(:member) { train.members.create!(job: job, position: 0) }

  before do
    workflow.set_artifact!("merge_train_id", train.id)
    workflow.set_artifact!("merge_train_base_sha", "integration-sha")
    LandedCommit.create!(landable: job, sha: "recorded-sha", kind: "implementation", position: 0)

    client = GithubClient.new(user: job.user, access_token: "token")
    allow(GithubClient).to receive(:for).and_return(client)
    allow(client).to receive(:delete_branch)
    allow(GithubAuthenticatedGit).to receive(:run).and_yield("https://example.test/train.git")
    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow))
    git = GitRunner.new
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(git).to receive(:run).and_return("")
    allow(git).to receive(:run).with("rev-parse", "FETCH_HEAD", any_args).and_return("integration-sha")
    allow(git).to receive(:run).with("rev-list", "--count", any_args).and_return("0")
    allow(git).to receive(:run).with("merge-base", "--is-ancestor", "recorded-sha", "integration-sha", any_args)
      .and_raise(GitRunner::GitError.new([ "merge-base" ], 128, "missing object"))
  end

  it "trusts this workflow's own build record when the train was not rebased" do
    handler.call

    expect(member.reload.state).to eq("merged")
    expect(job.reload.landed_sha).to eq("integration-sha")
  end

  it "does not trust it once the train was rebased after its build" do
    workflow.set_artifact!("merge_train_rebase_new_base_sha", "new-base")

    handler.call

    expect(member.reload.state).to eq("failed")
    expect(job.reload.landed_sha).to be_nil
  end

  it "leaves a member of a rebased train unverified when ancestry cannot be answered and nothing else proves it landed" do
    workflow.set_artifact!("merge_train_rebase_new_base_sha", "new-base")

    handler.call

    expect(workflow.reload.artifact("merge_train_member_reconciliation")).to include(
      "status" => "partial", "unresolved_job_ids" => [ job.id ]
    )
    expect(job.reload).not_to be_closed
  end
end
