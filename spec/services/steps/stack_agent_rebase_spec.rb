require "rails_helper"

RSpec.describe Steps::StackAgentRebase do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let_it_be(:job) do
    Factories.job(
      user: user,
      repository: repository,
      issue_number: 42,
      pr_number: 7,
      branch_name: "syrus/issue-42-1"
    )
  end
  let_it_be(:child) do
    Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 43,
      pr_number: 8,
      branch_name: "syrus/issue-43-2",
      parent_job: job
    )
  end
  let(:workflow) { Workflows::StackRebase.instantiate(job: job) }
  let(:step) { workflow.steps.find_by!(kind: "stack_agent_rebase") }
  let(:run) { Run.create!(job: job, step: step, trigger_kind: "stack_rebase") }

  describe "rebase verification" do
    let(:handler) { described_class.new(run) }
    let(:workspace) { prepared_step_workspace(workflow, path: Pathname.new("/tmp/workspace")) }
    let(:git) { instance_double(GitRunner) }

    before do
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(GitRunner).to receive(:new).and_return(git)
      allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-merge", chdir: "/tmp/workspace").and_return("")
      allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-apply", chdir: "/tmp/workspace").and_return("")
      allow(git).to receive(:run).with("status", "--porcelain", chdir: "/tmp/workspace").and_return("")
    end

    def run_rebase(*entries)
      allow(handler).to receive(:fetch_pending_branches)
      allow(handler).to receive(:run_agent)
      allow(RunCheckpointPublisher).to receive(:publish!)
      entries.each do |entry|
        allow(git).to receive(:run).with("rev-parse", "--verify", "refs/heads/#{entry.fetch('branch_name')}", any_args)
          .and_return(entry.fetch("pre_sha"), entry.fetch("post_sha"))
      end
      handler.call
      workflow.reload.artifact(StackRebasePlan::AGENT_PUSHES_ARTIFACT)
    end

    it "verifies a root entry against the fetched remote base" do
      entry = { "branch_name" => job.branch_name, "base_branch" => "main", "pre_sha" => "old", "post_sha" => "new" }
      workflow.set_artifact!(StackRebasePlan::AGENT_PENDING_ARTIFACT, [ entry ])

      expect(git).to receive(:run)
        .with("merge-base", "--is-ancestor", "refs/remotes/origin/main", job.branch_name, chdir: "/tmp/workspace")

      expect(run_rebase(entry)).to eq([ entry ])
    end

    it "verifies a child entry against its locally rebased pending parent" do
      root = { "branch_name" => job.branch_name, "base_branch" => "main", "pre_sha" => "root-old", "post_sha" => "root-new" }
      entry = { "branch_name" => child.branch_name, "base_branch" => job.branch_name, "pre_sha" => "child-old", "post_sha" => "child-new" }
      workflow.set_artifact!(StackRebasePlan::AGENT_PENDING_ARTIFACT, [ root, entry ])
      allow(git).to receive(:run)
        .with("merge-base", "--is-ancestor", "refs/remotes/origin/main", job.branch_name, chdir: "/tmp/workspace")
      expect(git).to receive(:run)
        .with("merge-base", "--is-ancestor", job.branch_name, child.branch_name, chdir: "/tmp/workspace")

      expect(run_rebase(root, entry)).to eq([ root, entry ])
    end

    it "fails when a branch is genuinely not on top of its fetched base" do
      entry = { "branch_name" => job.branch_name, "base_branch" => "main", "pre_sha" => "old", "post_sha" => "new" }
      workflow.set_artifact!(StackRebasePlan::AGENT_PENDING_ARTIFACT, [ entry ])
      allow(git).to receive(:run)
        .with("merge-base", "--is-ancestor", "refs/remotes/origin/main", job.branch_name, chdir: "/tmp/workspace")
        .and_raise(GitRunner::GitError.new([ "merge-base" ], 1, "not ancestor"))

      expect { run_rebase(entry) }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.cause).to have_attributes(command: [ "merge-base" ], exit_status: 1)
      end
      expect(workflow.reload.artifact(StackRebasePlan::AGENT_PUSHES_ARTIFACT)).to be_nil
    end
  end

  it "verifies against a remote base when the corresponding local base ref does not exist" do
    path = Pathname.new(Dir.mktmpdir)
    git = GitRunner.new
    git.run("init", "--initial-branch=main", chdir: path.to_s)
    git.run("config", "user.email", "test@example.com", chdir: path.to_s)
    git.run("config", "user.name", "Test User", chdir: path.to_s)
    File.write(path.join("base.txt"), "base\n")
    git.run("add", "base.txt", chdir: path.to_s)
    git.run("commit", "-m", "base", chdir: path.to_s)
    git.run("update-ref", "refs/remotes/origin/main", "HEAD", chdir: path.to_s)
    git.run("switch", "-c", job.branch_name, chdir: path.to_s)
    File.write(path.join("feature.txt"), "feature\n")
    git.run("add", "feature.txt", chdir: path.to_s)
    git.run("commit", "-m", "feature", chdir: path.to_s)
    post_sha = git.run("rev-parse", "HEAD", chdir: path.to_s).strip
    git.run("branch", "-D", "main", chdir: path.to_s)

    entry = { "branch_name" => job.branch_name, "base_branch" => "main", "pre_sha" => "old", "post_sha" => post_sha }
    workflow.set_artifact!(StackRebasePlan::AGENT_PENDING_ARTIFACT, [ entry ])
    handler = described_class.new(run)
    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow, path: path))

    allow(handler).to receive(:fetch_pending_branches)
    allow(RunCheckpointPublisher).to receive(:publish!)
    git.run("reset", "--hard", "HEAD^", chdir: path.to_s)
    allow(handler).to receive(:run_agent) { git.run("reset", "--hard", post_sha, chdir: path.to_s) }

    handler.call

    expect(workflow.reload.artifact(StackRebasePlan::AGENT_PUSHES_ARTIFACT)).to contain_exactly(
      include("branch_name" => job.branch_name, "post_sha" => post_sha)
    )
  ensure
    FileUtils.rm_rf(path) if path
  end

  it "fails when the agent leaves a pending stack branch unchanged" do
    workflow.set_artifact!(
      StackRebasePlan::AGENT_PENDING_ARTIFACT,
      [ { "branch_name" => job.branch_name, "base_branch" => "main" } ]
    )
    handler = described_class.new(run)
    workspace = prepared_step_workspace(workflow, path: Pathname.new("/tmp/workspace"))
    git = instance_double(GitRunner)

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(workspace).to receive(:setup)
    allow(handler).to receive(:fetch_pending_branches)
    allow(handler).to receive(:run_agent)
    allow(handler).to receive(:rev_parse).with(job.branch_name).and_return("same-sha")
    allow(GitRunner).to receive(:new).and_return(git)
    allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-merge", chdir: "/tmp/workspace").and_return("")
    allow(git).to receive(:run).with("rev-parse", "--git-path", "rebase-apply", chdir: "/tmp/workspace").and_return("")
    allow(git).to receive(:run).with("status", "--porcelain", chdir: "/tmp/workspace").and_return("")

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.problem.code).to eq("rebase_no_progress")
      expect(error.problem.provenance).to eq("structured")
      expect(error.problem.evidence).to include(branch: job.branch_name, head_sha: "same-sha")
    }
    expect(workflow.artifact(StackRebasePlan::AGENT_PUSHES_ARTIFACT)).to be_nil
  end

  it "detaches before resetting pending stack branches for an agent stack rebase retry" do
    workflow.set_artifact!(
      StackRebasePlan::AGENT_PENDING_ARTIFACT,
      workflow.artifact(StackRebasePlan::STACK_ARTIFACT)
    )
    handler = described_class.new(run)
    workspace = prepared_step_workspace(workflow, path: Pathname.new("/tmp/workspace"))
    git = instance_double(GitRunner)
    push_url = "https://push.example/repo.git"

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:active_installation_for).and_return(nil)
    allow(GithubClient).to receive(:for)
      .with(repository: kind_of(Repository), user: user)
      .and_return(GithubClient.new(user: user, access_token: "token"))
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).with("token").and_return(push_url)
    allow(git).to receive(:run).and_return("")
    allow(GitRunner).to receive(:new).and_return(git)
    allow(handler).to receive(:run_agent) { throw :agent_started }
    expect { handler.call }.to throw_symbol(:agent_started)

    expect(git).not_to have_received(:run).with(
      "fetch",
      push_url,
      "refs/heads/#{job.branch_name}:refs/heads/#{job.branch_name}",
      chdir: "/tmp/workspace"
    )
    expect(git).to have_received(:run).with(
      "fetch",
      push_url,
      "refs/heads/#{job.branch_name}:refs/remotes/origin/#{job.branch_name}",
      chdir: "/tmp/workspace"
    )
    expect(git).to have_received(:run).with("checkout", "--detach", "HEAD", chdir: "/tmp/workspace")
    expect(git).to have_received(:run).with(
      "branch",
      "-f",
      "--",
      job.branch_name,
      "refs/remotes/origin/#{job.branch_name}",
      chdir: "/tmp/workspace"
    )
    expect(git).to have_received(:run).with(
      "branch",
      "-f",
      "--",
      child.branch_name,
      "refs/remotes/origin/#{child.branch_name}",
      chdir: "/tmp/workspace"
    )
    expect(git).to have_received(:run).with("switch", "--", job.branch_name, chdir: "/tmp/workspace")
  end

  it "resolves a legacy leading-dash branch through its fully qualified ref" do
    entry = {
      "job_id" => job.id,
      "pr_number" => job.pr_number,
      "branch_name" => "-detach",
      "base_branch" => "main",
      "parent_job_id" => nil
    }
    workflow.set_artifact!(StackRebasePlan::AGENT_PENDING_ARTIFACT, [ entry ])
    handler = described_class.new(run)
    workspace = prepared_step_workspace(workflow, path: Pathname.new("/tmp/workspace"))
    git = instance_double(GitRunner)

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(GitRunner).to receive(:new).and_return(git)
    expect(git).to receive(:run)
      .with("rev-parse", "--verify", "refs/heads/-detach", chdir: "/tmp/workspace")
      .and_return("abc123\n")

    allow(handler).to receive(:fetch_pending_branches)
    allow(handler).to receive(:run_agent) { throw :agent_started }

    expect { handler.call }.to throw_symbol(:agent_started)
    expect(workflow.reload.artifact(StackRebasePlan::AGENT_PRE_SHAS_ARTIFACT)).to include("-detach" => "abc123")
  end

  it "gives the root entry's default-branch base a local ref before the agent runs" do
    workflow.set_artifact!(
      StackRebasePlan::AGENT_PENDING_ARTIFACT,
      workflow.artifact(StackRebasePlan::STACK_ARTIFACT)
    )
    handler = described_class.new(run)
    workspace = prepared_step_workspace(workflow, path: Pathname.new("/tmp/workspace"))
    git = instance_double(GitRunner)
    push_url = "https://push.example/repo.git"

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:active_installation_for).and_return(nil)
    allow(GithubClient).to receive(:for)
      .with(repository: kind_of(Repository), user: user)
      .and_return(GithubClient.new(user: user, access_token: "token"))
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).with("token").and_return(push_url)
    allow(git).to receive(:run).and_return("")

    allow(GitRunner).to receive(:new).and_return(git)
    allow(handler).to receive(:run_agent) { throw :agent_started }
    expect { handler.call }.to throw_symbol(:agent_started)

    # Without this the bare `main` in the ancestry check resolves to nothing,
    # because the workspace clone only ever creates one local branch.
    expect(git).to have_received(:run).with(
      "branch", "-f", "--", "main", "refs/remotes/origin/main", chdir: "/tmp/workspace"
    )
  end

  it "does not reset a stack-internal base back to origin after resetting it as a branch" do
    workflow.set_artifact!(
      StackRebasePlan::AGENT_PENDING_ARTIFACT,
      workflow.artifact(StackRebasePlan::STACK_ARTIFACT)
    )
    handler = described_class.new(run)
    workspace = prepared_step_workspace(workflow, path: Pathname.new("/tmp/workspace"))
    git = instance_double(GitRunner)
    push_url = "https://push.example/repo.git"

    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubClient).to receive(:active_installation_for).and_return(nil)
    allow(GithubClient).to receive(:for)
      .with(repository: kind_of(Repository), user: user)
      .and_return(GithubClient.new(user: user, access_token: "token"))
    allow_any_instance_of(Repository).to receive(:authenticated_push_url).with("token").and_return(push_url)
    allow(git).to receive(:run).and_return("")

    allow(GitRunner).to receive(:new).and_return(git)
    allow(handler).to receive(:run_agent) { throw :agent_started }
    expect { handler.call }.to throw_symbol(:agent_started)

    expect(git).to have_received(:run).with(
      "branch", "-f", "--", job.branch_name, "refs/remotes/origin/#{job.branch_name}", chdir: "/tmp/workspace"
    ).once
  end

  it "publishes a durable checkpoint for the head it records" do
    entry = { "branch_name" => job.branch_name, "base_branch" => "main" }
    workflow.set_artifact!(StackRebasePlan::AGENT_PENDING_ARTIFACT, [ entry ])
    handler = described_class.new(run)
    allow(handler).to receive(:workspace).and_return(prepared_step_workspace(workflow))
    allow(handler).to receive(:fetch_pending_branches)
    allow(handler).to receive(:run_agent)
    allow(handler).to receive(:verify_rebases_complete!)
    allow(handler).to receive(:rev_parse).and_return("pre111", "post222")
    expect(RunCheckpointPublisher).to receive(:publish!) do |run:, **|
      expect(run.head_sha).to eq("post222")
    end

    handler.call
  end
end
