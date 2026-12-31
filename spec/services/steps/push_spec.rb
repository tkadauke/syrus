require "rails_helper"

RSpec.describe Steps::Push do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", pr_cost_footer_enabled: true) }
  let(:job) { Factories.job(repository: repository, issue_number: 42, pr_number: 9) }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "pr_comment", agent_provider: "claude") }
  let(:step) { Step.create!(workflow: workflow, kind: "push", position: 0) }
  let(:run) { Run.create!(job: job, step: step, trigger_kind: "pr_comment", agent_provider: "claude") }

  before do
    allow(GithubClient).to receive(:active_installation_for).and_return(nil)
    # The rejected-push examples script GitRunner; BranchTruth's own git reads
    # are covered on real repositories in spec/services/branch_truth_spec.rb.
    allow_any_instance_of(described_class).to receive(:push_base_ref).and_return(nil)
    stub_branch_truth(:diverged, :ambiguous)
  end

  def stub_branch_truth(relation, outcome)
    allow(BranchTruth).to receive(:classify) do |remote:, **|
      BranchTruth::Result.new(relation: relation, outcome: outcome, local_sha: "local123", remote_sha: remote,
                              base_sha: nil, local_fresh: nil, remote_fresh: nil, evidence: {})
    end
  end

  it "replaces the managed PR cost footer after follow-up pushes" do
    job.initial_run.update!(cost_usd: 0.10)
    run.update!(cost_usd: 0.20)
    existing_body = PrCostFooter.apply("Original body", job)
    url = "https://api.github.com/repos/acme/widgets/pulls/9"
    stub_request(:get, url).to_return_json(body: { body: existing_body })
    update = stub_request(:patch, url).with do |request|
      body = JSON.parse(request.body).fetch("body")
      body.include?("Original body") && body.scan("This PR was implemented by Syrus").one? &&
        body.include?("across 2 Runs at a total cost of $0.30")
    end.to_return_json(body: { number: 9 })
    handler = described_class.new(run)
    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow))
    git = GitRunner.new
    allow(git).to receive(:run).and_return("")
    allow(handler).to receive(:streaming_git).and_return(git)

    handler.call

    expect(update).to have_been_requested
  end

  it "does not re-fetch and rewrite PR footers after applying refreshed metadata" do
    handler = described_class.new(run)

    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow, branch_name: "syrus/issue-42", path: Pathname.new("/tmp/workspace")))
    git = GitRunner.new
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GitRunner).to receive(:new).and_return(git)
    allow(git).to receive(:run).and_return("")
    allow(git).to receive(:run).with("rev-parse", "HEAD", any_args).and_return("pushed")
    allow(git).to receive(:run).with("merge-base", any_args).and_return("base")
    allow(git).to receive(:run).with("-c", "core.quotePath=false", "diff", any_args).and_return(<<~DIFF)
      diff --git a/file b/file
      --- a/file
      +++ b/file
      @@ -1 +1 @@
      -old
      +new
    DIFF
    workflow.set_artifact!("job_metadata", { "changed" => true, "title" => "Revised", "pr_body" => "New description" })
    url = "https://api.github.com/repos/acme/widgets/pulls/9"
    stub_request(:patch, url).to_return_json(body: { number: 9 })
    stub_request(:get, url).to_return_json(body: { body: "Old description" })

    handler.call

    expect(workflow.reload.artifact("job_metadata_applied")).to include("changed" => true)
    # One read supplies the before snapshot. A footer refresh would read the PR again.
    expect(workflow.artifact("job_metadata_applied").dig("before", "pr_body")).to eq("Old description")
    expect(WebMock).to have_requested(:get, url).once
    expect(WebMock).to have_requested(:patch, url).once
    expect(DiffReviewVersion.find_by!(run: run, source_key: "all_changes")).to have_attributes(base_sha: "base", head_sha: "pushed")
  end

  %w[push push_after_rebase].each do |kind|
    it "escalates a changed publication target without automatically retrying #{kind}" do
      recovery = Step::Kind.handler_for(kind).recovery_for(described_class::PublicationTargetChanged::FAILURE_CODE)
      expect(recovery).to have_attributes(with: :escalate, automatic: false)
    end
  end

  [ :branch_name, :pr_number, :repository_id, :pr_repository_id, :missing ].each do |field|
    it "refuses publication before external writes on #{field} drift" do
      workflow.update!(trigger_kind: "break_glass_repair")
      job.update!(branch_name: "repair")
      target = ManualAgenticRun.publication_target(job)
      workflow.set_artifact!("break_glass_publication_target", target) unless field == :missing
      handler = described_class.new(run)
      # Simulate a committed change after the handler loaded its Job.
      unless field == :missing
        replacement = { branch_name: "redirected", pr_number: 98 }.fetch(field) { Factories.repository(user:).id }
        Job.find(job.id).update_columns(field => replacement)
      end
      allow(handler).to receive(:workspace).and_return(instance_double(WorkflowWorkspace, setup: nil, branch_name: job.branch_name))
      expect(handler).not_to receive(:authenticated_git)
      expect(GithubClient).not_to receive(:for)
      expect { handler.call }.to raise_error(described_class::PublicationTargetChanged) do |error|
        expect(error.problem).to have_attributes(code: "publication_target_changed", provenance: "structured")
        expect(error.problem).not_to be_retryable
      end
      expect(step.reload.details.fetch("failure_code")).to eq("publication_target_changed")
    end
  end

  it "journals the pre-push tip and original PR fields for break-glass publication" do
    workflow.update!(trigger_kind: "break_glass_repair")
    job.update!(branch_name: "repair")
    workflow.set_artifact!("break_glass_publication_target", ManualAgenticRun.publication_target(job))
    operator = Factories.user
    RecoveryIntervention.create!(job:, resulting_workflow: workflow, actor_id: operator.id, actor_type: "user",
      action: "break_glass", origin: "chat", recovery_mode: "current_pr_branch", recovery_kind: workflow.trigger_kind,
      performed_at: Time.current)
    handler = described_class.new(run)
    allow(handler).to receive(:workspace).and_return(instance_double(WorkflowWorkspace, setup: nil, branch_name: "repair",
      path: Pathname.new("/tmp/workspace")))
    allow(handler).to receive(:head_sha).and_return("tip")
    git = instance_double(GitRunner)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(handler).to receive(:authenticated_git).and_yield("https://push.example/repo.git")
    expect(git).to receive(:run).with("--no-replace-objects", "merge-base", "--is-ancestor", "previous", "tip", chdir: "/tmp/workspace")
    expect(git).to receive(:run).with("push", "--porcelain", "--force-with-lease=refs/heads/repair:previous",
      "https://push.example/repo.git", "tip:refs/heads/repair", chdir: "/tmp/workspace").and_return(" \ttip:refs/heads/repair\tprevious..tip\n")
    allow(handler).to receive(:persist_pushed_all_changes_version!)
    client = instance_double(GithubClient, branch_head_sha: "previous", pull_request: Struct.new(:body).new("original"))
    allow(GithubClient).to receive(:for).and_return(client)
    expect(client).to receive(:update_pull_request_body).and_return({ body: "accepted" })

    handler.call

    push, edit = BreakGlassEffect.where(run:, operator:).order(:id)
    expect(push.inverse.dig("restore_refs", "refs/heads/repair")).to eq("sha" => "previous", "expected" => "tip")
    expect(edit.inverse).to eq("method" => "PATCH", "path" => "/repos/acme/widgets/pulls/9", "body" => { "body" => "original" },
      "expected" => { "body" => "accepted" })
  end

  [ "a" * 40, "0" * 40 ].each do |previous|
    it "does not undo another writer publishing the same tip over #{previous.first(6)}" do
      handler = described_class.new(run)
      git = instance_double(GitRunner)
      tip = "b" * 40
      allow(handler).to receive(:workspace).and_return(double(branch_name: "repair", path: "/tmp/workspace"))
      allow(handler).to receive(:break_glass_remote_head).and_return(previous)
      allow(handler).to receive(:head_sha).and_return(tip)
      allow(git).to receive(:run).with("--no-replace-objects", "merge-base", "--is-ancestor", previous, tip, chdir: "/tmp/workspace")
      expect(git).to receive(:run).with("push", "--porcelain", "--force-with-lease=refs/heads/repair:#{previous}",
        "origin", "#{tip}:refs/heads/repair", chdir: "/tmp/workspace").and_return("=\t#{tip}:refs/heads/repair\t[up to date]\n")
      expect { handler.send(:publish_branch, git, "origin") }.not_to change(BreakGlassEffect, :count)
    end
  end

  it "skips publication for manual agentic runs with push disabled" do
    workflow.update!(trigger_kind: "manual_agentic_run")
    workflow.set_artifact!("manual_agentic_run_push", false)
    handler = described_class.new(run)

    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow, branch_name: "syrus/issue-42", path: Pathname.new("/tmp/workspace")))

    expect(handler).not_to receive(:streaming_git)
    handler.call
  end

  it "verifies break-glass remote outcomes even with publication disabled" do
    workflow.update!(trigger_kind: "break_glass_repair")
    workflow.set_artifact!("manual_agentic_run_push", false)
    workflow.set_artifact!("manual_agentic_run_github_access", true)
    handler = described_class.new(run)
    allow(handler).to receive(:workspace).and_return(instance_double(WorkflowWorkspace, setup: nil))
    verifier = instance_double(ManualAgenticRun::OutcomeVerifier)
    expect(ManualAgenticRun::OutcomeVerifier).to receive(:new).with(workflow).and_return(verifier)
    expect(verifier).to receive(:verify!)
    expect(handler).not_to receive(:streaming_git)

    handler.call
  end

  it "rebases onto the remote branch and retries when a follow-up push is not a fast-forward" do
    job.update!(branch_name: "syrus/issue-42")
    handler = described_class.new(run)
    workspace = prepared_step_workspace(workflow, branch_name: "syrus/issue-42", path: Pathname.new("/tmp/workspace"))
    git = instance_double(GitRunner)
    client = GithubClient.new(user: user, access_token: "token")
    push_url = "https://push.example/repo.git"
    push_error = GitRunner::GitError.new(
      [ "push", push_url, "HEAD:refs/heads/syrus/issue-42" ],
      1,
      "! [rejected] HEAD -> syrus/issue-42 (fetch first)", kind: :push_rejected
    )

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: kind_of(Repository), user: user).and_return(client)
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).with("token").and_return(push_url)
    allow(handler).to receive(:update_managed_pr_footers)

    expect(git).to receive(:run).with(
      "push", push_url, "HEAD:refs/heads/syrus/issue-42",
      chdir: "/tmp/workspace"
    ).ordered.and_raise(push_error)
    expect(git).to receive(:run).with(
      "fetch", push_url, "+refs/heads/syrus/issue-42:refs/remotes/origin/syrus/issue-42",
      chdir: "/tmp/workspace"
    ).ordered
    expect(git).to receive(:run).with(
      "rev-parse", "refs/remotes/origin/syrus/issue-42",
      chdir: "/tmp/workspace"
    ).ordered.and_return("remote123\n")
    expect(git).to receive(:run).with(
      "rebase", "refs/remotes/origin/syrus/issue-42",
      chdir: "/tmp/workspace"
    ).ordered
    expect(git).to receive(:run).with(
      "push", push_url, "HEAD:refs/heads/syrus/issue-42",
      chdir: "/tmp/workspace"
    ).ordered

    handler.call

    expect(workflow.reload.artifact("push_rebase_remote_ref")).to eq("refs/remotes/origin/syrus/issue-42")
    expect(workflow.artifact("push_rebase_remote_sha")).to eq("remote123")
    expect(workflow.artifact("push_rebase_branch")).to eq("syrus/issue-42")
    expect(run.job_logs.pluck(:chunk).join("\n")).to include("remote branch advanced")
  end

  it "fails with a clear message when automatic rebase after a rejected push conflicts" do
    job.update!(branch_name: "syrus/issue-42")
    handler = described_class.new(run)
    workspace = prepared_step_workspace(workflow, branch_name: "syrus/issue-42", path: Pathname.new("/tmp/workspace"))
    git = instance_double(GitRunner)
    client = GithubClient.new(user: user, access_token: "token")
    push_url = "https://push.example/repo.git"
    push_error = GitRunner::GitError.new(
      [ "push", push_url, "HEAD:refs/heads/syrus/issue-42" ],
      1,
      "! [rejected] HEAD -> syrus/issue-42 (fetch first)", kind: :push_rejected
    )
    rebase_error = GitRunner::GitError.new(
      [ "rebase", "refs/remotes/origin/syrus/issue-42" ],
      1,
      "CONFLICT (content): Merge conflict", kind: :conflict
    )

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: kind_of(Repository), user: user).and_return(client)
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).with("token").and_return(push_url)

    allow(git).to receive(:run).with(
      "push", push_url, "HEAD:refs/heads/syrus/issue-42",
      chdir: "/tmp/workspace"
    ).and_raise(push_error)
    allow(git).to receive(:run).with(
      "fetch", push_url, "+refs/heads/syrus/issue-42:refs/remotes/origin/syrus/issue-42",
      chdir: "/tmp/workspace"
    )
    allow(git).to receive(:run).with(
      "rev-parse", "refs/remotes/origin/syrus/issue-42",
      chdir: "/tmp/workspace"
    ).and_return("remote123\n")
    allow(git).to receive(:run).with(
      "rebase", "refs/remotes/origin/syrus/issue-42",
      chdir: "/tmp/workspace"
    ).and_raise(rebase_error)
    allow(git).to receive(:run).with("rebase", "--abort", chdir: "/tmp/workspace")

    expect { handler.call }.to raise_error(Steps::Push::RemoteBranchAdvancedRebaseConflict)
    # The Try branch still matches on failure_code; problem_code records the
    # same event in the shared vocabulary beside it.
    expect(step.reload.details).to include(
      "failure_code" => "remote_branch_advanced_rebase_conflict",
      "problem_code" => "branch_diverged"
    )
    expect(workflow.reload.artifact("push_rebase_remote_ref")).to eq("refs/remotes/origin/syrus/issue-42")
  end

  it "pushes successfully to a non-syrus/-prefixed branch name (e.g. a same-repo external_pr Job's dependabot branch)" do
    external_job = Job.create!(
      user: user, repository: repository, kind: "external_pr",
      external_pr_number: 9, external_pr_fork: false,
      branch_name: "dependabot/bundler/rack-3.1.1", state: "implemented"
    )
    ext_workflow = Workflow.create!(job: external_job, trigger_kind: "external_pr_feedback", agent_provider: "claude")
    ext_step = Step.create!(workflow: ext_workflow, kind: "push", position: 0)
    ext_run = Run.create!(job: external_job, step: ext_step, trigger_kind: "external_pr_feedback", agent_provider: "claude")

    handler = described_class.new(ext_run)
    workspace = prepared_step_workspace(workflow, branch_name: "dependabot/bundler/rack-3.1.1", path: Pathname.new("/tmp/workspace"))
    git = instance_double(GitRunner)
    client = GithubClient.new(user: user, access_token: "token")
    push_url = "https://push.example/repo.git"

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: kind_of(Repository), user: user).and_return(client)
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).with("token").and_return(push_url)

    expect(git).to receive(:run).with(
      "push", push_url, "HEAD:refs/heads/dependabot/bundler/rack-3.1.1",
      chdir: "/tmp/workspace"
    )

    handler.call
  end

  it "force-pushes with a lease when a rebased external PR preserves every remote patch" do
    external_job = Job.create!(
      user: user, repository: repository, kind: "external_pr",
      external_pr_number: 9, external_pr_fork: false,
      branch_name: "dependabot/bundler/rack-3.1.1", state: "implemented"
    )
    ext_workflow = Workflow.create!(job: external_job, trigger_kind: "external_pr_ingest", agent_provider: "claude")
    ext_step = Step.create!(workflow: ext_workflow, kind: "push", position: 0)
    ext_run = Run.create!(job: external_job, step: ext_step, trigger_kind: "external_pr_ingest", agent_provider: "claude")
    handler = described_class.new(ext_run)
    workspace = prepared_step_workspace(workflow, branch_name: "dependabot/bundler/rack-3.1.1", path: Pathname.new("/tmp/workspace"))
    git = instance_double(GitRunner)
    client = GithubClient.new(user: user, access_token: "token")
    push_url = "https://push.example/repo.git"
    push_error = GitRunner::GitError.new(
      [ "push", push_url, "HEAD:refs/heads/dependabot/bundler/rack-3.1.1" ],
      1,
      "! [rejected] HEAD -> dependabot/bundler/rack-3.1.1 (non-fast-forward)", kind: :push_rejected
    )

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).with(repository: kind_of(Repository), user: user).and_return(client)
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).with("token").and_return(push_url)

    expect(git).to receive(:run).with(
      "push", push_url, "HEAD:refs/heads/dependabot/bundler/rack-3.1.1", chdir: "/tmp/workspace"
    ).ordered.and_raise(push_error)
    expect(git).to receive(:run).with(
      "fetch", push_url,
      "+refs/heads/dependabot/bundler/rack-3.1.1:refs/remotes/origin/dependabot/bundler/rack-3.1.1",
      chdir: "/tmp/workspace"
    ).ordered
    expect(git).to receive(:run).with(
      "rev-parse", "refs/remotes/origin/dependabot/bundler/rack-3.1.1", chdir: "/tmp/workspace"
    ).ordered.and_return("remote123\n")
    stub_branch_truth(:local_contains_remote, :publish)
    expect(git).to receive(:run).with(
      "push", "--force-with-lease=refs/heads/dependabot/bundler/rack-3.1.1:remote123",
      push_url, "HEAD:refs/heads/dependabot/bundler/rack-3.1.1", chdir: "/tmp/workspace"
    ).ordered

    handler.call

    expect(ext_run.job_logs.pluck(:chunk).join("\n")).to include("preserves the remote patches")
  end

  # Regression: a stack rebase rewrote the PR branch onto the moved parent and
  # already carried this workflow's commits. Replaying them onto it only
  # re-applied patches that were there; the remote is the published result.
  it "adopts the remote instead of pushing when it already holds the workflow's work" do
    job.update!(branch_name: "syrus/issue-42")
    handler = described_class.new(run)
    workspace = prepared_step_workspace(workflow, branch_name: "syrus/issue-42", path: Pathname.new("/tmp/workspace"))
    git = instance_double(GitRunner)
    client = GithubClient.new(user: user, access_token: "token")
    push_url = "https://push.example/repo.git"
    push_error = GitRunner::GitError.new([ "push" ], 1, "! [rejected] HEAD -> syrus/issue-42 (non-fast-forward)", kind: :push_rejected)

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:for).and_return(client)
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).with("token").and_return(push_url)
    allow(handler).to receive(:update_managed_pr_footers)
    stub_branch_truth(:equivalent, :adopt_remote)

    expect(git).to receive(:run).with("push", push_url, "HEAD:refs/heads/syrus/issue-42", chdir: "/tmp/workspace").ordered.and_raise(push_error)
    expect(git).to receive(:run).with("fetch", push_url, "+refs/heads/syrus/issue-42:refs/remotes/origin/syrus/issue-42", chdir: "/tmp/workspace").ordered
    expect(git).to receive(:run).with("rev-parse", "refs/remotes/origin/syrus/issue-42", chdir: "/tmp/workspace").ordered.and_return("remote123\n")
    expect(git).to receive(:run).with("reset", "--hard", "remote123", chdir: "/tmp/workspace").ordered
    expect(git).not_to receive(:run).with("rebase", any_args)

    handler.call

    expect(workflow.reload.artifact(BranchTruth::ADOPTED_ARTIFACT)).to include("relation" => "equivalent", "context" => "push")
    expect(workflow.artifact("push_branch_truth")).to include("outcome" => "adopt_remote")
  end
end
