require "rails_helper"

RSpec.describe BreakGlass::Workspace do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:job) { Factories.job_record(user:, repository:, state: "implemented", branch_name: "repair", pr_number: 123) }
  let(:failed) do
    Workflow.create!(job:, trigger_kind: "initial", state: "failed", last_workspace_hostname: "owner",
      last_workspace_storage_key: "disk")
  end
  let(:source) { WorkflowWorkspace.path_for(failed) }
  let(:workflow) do
    Workflow.create!(job:, trigger_kind: "break_glass_repair", artifacts: {
      "manual_agentic_run_base" => "failed_workflow_workspace", "failed_workflow_id" => failed.id
    })
  end
  let(:workspace) { WorkflowWorkspace.new(workflow) }
  let(:git) { GitRunner.new }

  before do
    @root = Dir.mktmpdir
    allow(WorkflowWorkspace).to receive(:data_root).and_return(Pathname(@root))
    allow(WorkerStorageIdentity).to receive(:queue_key).and_return("disk")
  end

  after { FileUtils.remove_entry(@root) }

  def seed(path)
    FileUtils.mkdir_p(path)
    git.run("init", "-b", repository.default_branch, chdir: path.to_s)
    path.join("tracked").write("original")
    git.run("add", "tracked", chdir: path.to_s)
    git.run("-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-m", "seed", chdir: path.to_s)
    git.run("switch", "-c", job.branch_name, chdir: path.to_s)
  end

  it "preserves the index, working tree and untracked files through prepare and agent setup without modifying the failed tree" do
    seed(source)
    source.join("tracked").write("staged")
    git.run("add", "tracked", chdir: source.to_s)
    source.join("tracked").write("unstaged")
    source.join("untracked").write("new")
    workspace.setup
    WorkflowWorkspace.new(workflow.reload).setup
    expect(workflow.artifact("break_glass_workspace")).to include("mode" => "snapshot")
    expect(git.run("show", ":tracked", chdir: workspace.path.to_s)).to eq("staged")
    expect(workspace.path.join("tracked").read).to eq("unstaged")
    expect(workspace.path.join("untracked").read).to eq("new")
    workspace.path.join("tracked").write("fixed")
    expect(source.join("tracked").read).to eq("unstaged")
  end

  it "does not commit inherited files or push a diagnostics-only snapshot" do
    seed(source)
    source.join("tracked").write("staged")
    git.run("add", "tracked", chdir: source.to_s)
    source.join("tracked").write("unstaged")
    source.join("untracked").write("private")
    original = git.run("rev-parse", "HEAD", chdir: source.to_s)
    workflow.set_artifact!("manual_agentic_run_push", true)
    workflow.set_artifact!("manual_agentic_run_github_access", true)
    step = workflow.steps.create!(kind: "break_glass_repair", position: 0)
    run = Run.create!(job:, step:, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
    workflow.start!
    handler = Steps::ManualAgenticRun.new(run)
    expect(handler).to receive(:run_agent).with(prompt: include("Commit only intended repairs explicitly"))
    handler.call

    expect(git.run("rev-parse", "HEAD", chdir: workspace.path.to_s)).to eq(original)
    expect(git.run("show", ":tracked", chdir: workspace.path.to_s)).to eq("staged")
    expect(workspace.path.join("tracked").read).to eq("unstaged")
    expect(git.run("status", "--porcelain", chdir: workspace.path.to_s)).to include("?? untracked")
    expect(workflow.reload.artifact("manual_agentic_run_no_changes")).to be(true)

    push_step = workflow.steps.create!(kind: "push", position: 1)
    push = Steps::Push.new(Run.create!(job:, step: push_step, trigger_kind: workflow.trigger_kind, agent_provider: "claude"))
    expect(push).not_to receive(:push_branch)
    expect(push).to receive(:verify_manual_break_glass_outcomes!)
    push.call
  end

  it "keeps inherited changes out of an explicit repair commit" do
    seed(source)
    source.join("tracked").write("unrelated")
    git.run("add", "tracked", chdir: source.to_s)
    git.run("update-ref", "refs/remotes/origin/#{repository.default_branch}", "HEAD", chdir: source.to_s)
    workflow.set_artifact!("manual_agentic_run_push", true)
    step = workflow.steps.create!(kind: "break_glass_repair", position: 0)
    run = Run.create!(job:, step:, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
    workflow.start!
    handler = Steps::ManualAgenticRun.new(run)
    allow(handler).to receive(:persist_diff_review_version!)
    expect(handler).to receive(:run_agent) do
      workspace.path.join("fix").write("intended")
      git.run("add", "fix", chdir: workspace.path.to_s)
      git.run("commit", "--only", "-m", "fix", "--", "fix", chdir: workspace.path.to_s)
    end
    handler.call

    run.update!(agent_pr_title: "Summarize the repair")
    run.start!
    run.succeed!
    summary_step = workflow.steps.create!(kind: "summarize_amend", position: 1)
    summary_run = Run.create!(job:, step: summary_step, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
    Steps::SummarizeAmend.new(summary_run).call

    expect(workflow.reload.artifact("amend_commit_subject")).to eq("Summarize the repair")
    expect(git.run("rev-parse", "HEAD", chdir: workspace.path.to_s).strip).to eq(run.head_sha)
    expect(git.run("show", "HEAD:tracked", chdir: workspace.path.to_s)).to eq("original")
    expect(git.run("show", ":tracked", chdir: workspace.path.to_s)).to eq("unrelated")
    expect(run.reload.step_agent_diff).to include("intended")
    expect(Workflows::BreakGlassRepair.skip_push?(workflow.reload)).to be_falsey
  end

  it "preserves the step diff and allows publication when a repair reverts the only PR change" do
    seed(source)
    git.run("update-ref", "refs/remotes/origin/#{repository.default_branch}", "HEAD", chdir: source.to_s)
    source.join("tracked").write("broken")
    git.run("-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-am", "break", chdir: source.to_s)
    pr_head = git.run("rev-parse", "HEAD", chdir: source.to_s).strip
    workflow.set_artifact!("manual_agentic_run_push", true)
    workflow.set_artifact!("manual_agentic_run_github_access", true)
    step = workflow.steps.create!(kind: "break_glass_repair", position: 0)
    run = Run.create!(job:, step:, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
    workflow.start!
    handler = Steps::ManualAgenticRun.new(run)
    expect(handler).to receive(:run_agent) do
      git.run("revert", "--no-edit", "HEAD", chdir: workspace.path.to_s)
    end

    handler.call

    expect(run.reload.base_sha).to eq(pr_head)
    expect(run.head_sha).not_to eq(pr_head)
    expect(run.agent_diff).to be_blank
    expect(Workflows::BreakGlassRepair.skip_push?(workflow.reload)).to be(false)
    expect(run.step_agent_diff).to include("-broken", "+original")
  end

  %w[info info/exclude].each do |component|
    [ :initial, :reuse ].each do |phase|
      it "refuses a linked .git/#{component} during #{phase} without changing the target" do
        seed(source)
        workspace.setup if phase == :reuse
        checkout = phase == :initial ? source : workspace.path
        external = Pathname(@root).join("external")
        external.mkdir
        sentinel = external.join("exclude")
        sentinel.write("private")
        link = checkout.join(".git", component)
        FileUtils.remove_entry(link)
        link.make_symlink(component == "info" ? external : sentinel)

        expect { workspace.setup }.to raise_error(described_class::Unavailable) do |error|
          expect(error.declared_problem.code.to_s).to eq("workspace_checkout_invalid")
        end
        expect(sentinel.read).to eq("private")
        expect(workspace.path).not_to exist if phase == :initial
      end
    end
  end

  it "uses trusted configuration and disables retained hooks for publication, including after reuse" do
    seed(source)
    hook = source.join(".git/hooks/pre-push")
    hook.write("#!/bin/sh\necho \"$2\" > hook-ran\nexit 1\n")
    hook.chmod(0o755)
    remote = Pathname(@root).join("dummy-credential.git")
    git.run("init", "--bare", remote.to_s)
    [ source, workspace.path ].each do |checkout|
      git.run("config", "core.hooksPath", ".git/hooks", chdir: checkout.to_s)
      git.run("config", "url.invalid.pushInsteadOf", remote.to_s, chdir: checkout.to_s)
      workspace.setup
      expect(git.run("remote", "get-url", "origin", chdir: workspace.path.to_s).strip).to eq(repository.remote_url)
      expect(git.run("config", "core.hooksPath", chdir: workspace.path.to_s).strip).to eq("/dev/null")
    end

    step = workflow.steps.create!(kind: "push", position: 1)
    push = Steps::Push.new(Run.create!(job:, step:, trigger_kind: workflow.trigger_kind, agent_provider: "claude"))
    push.send(:push_branch, git, remote.to_s)
    expect(workspace.path.join("hook-ran")).not_to exist
    expect(git.run("rev-parse", "refs/heads/repair", chdir: remote.to_s)).to eq(git.run("rev-parse", "HEAD", chdir: source.to_s))
    expect(git.run("config", "core.hooksPath", chdir: source.to_s).strip).to eq(".git/hooks")
  end

  it "refuses a busy source even when recovery could be attempted" do
    seed(source)
    lock = WorkflowWorkspace.lock_path_for(failed)
    FileUtils.mkdir_p(lock.dirname)
    expect(WorkflowWorkspaceRecovery).not_to receive(:new)
    File.open(lock, "w") do |file|
      file.flock(File::LOCK_SH)
      expect { workspace.setup }.to raise_error(described_class::Unavailable)
    end
    expect(workspace.path).not_to exist
  end

  it "refuses a source without Git metadata instead of switching to recovery" do
    FileUtils.mkdir_p(source)
    expect(WorkflowWorkspaceRecovery).not_to receive(:new)
    expect { workspace.setup }.to raise_error(described_class::Unavailable)
    expect(workspace.path).not_to exist
  end

  it "never exposes a partially copied tree or retries from source on a copy failure" do
    seed(source)
    allow(FileUtils).to receive(:cp_r).and_raise(Errno::ENOSPC)
    expect { workspace.setup }.to raise_error(described_class::Unavailable) do |error|
      expect(error.declared_problem.code.to_s).to eq("workspace_checkout_invalid")
    end
    expect(workspace.path).not_to exist
    expect(source.join("tracked").read).to eq("original")
  end

  context "on another worker" do
    let(:remote) { WorkflowWorkspace.data_root.join("remote") }

    before do
      seed(remote)
      job.update!(mergeability_head_sha: git.run("rev-parse", "HEAD", chdir: remote.to_s).strip)
      allow(WorkerStorageIdentity).to receive(:queue_key).and_return("replacement")
      allow(GithubAuthenticatedGit).to receive(:run).and_yield(remote.to_s)
      allow(workspace).to receive(:authenticated_url).and_return(remote.to_s)
      allow(workspace).to receive(:try_mirror_transport).and_return(false)
    end

    it "retries from a verified durable source and warns the agent about lost edits" do
      sha = git.run("rev-parse", "HEAD", chdir: remote.to_s).strip
      workspace.setup
      expect(workflow.artifact("break_glass_workspace")).to include("mode" => "retry_from_source",
        "source" => "durable_branch", "sha" => sha)
      expect(git.run("rev-parse", "HEAD", chdir: workspace.path.to_s).strip).to eq(sha)
      prompt = Steps::ManualAgenticRun.new(Run.new(step: workflow.steps.build(kind: "break_glass_repair"))).send(:compose_prompt)
      expect(prompt).to include("Uncommitted", sha)
    end

    it "rejects a ref that moved during checkout" do
      allow(workspace).to receive(:head_sha).and_return("b" * 40)
      expect { workspace.setup }.to raise_error(described_class::Unavailable)
      expect(workspace.path).not_to exist
    end

    it "never substitutes the default branch for lost work" do
      job.update!(branch_name: "missing")
      expect { workspace.setup }.to raise_error(described_class::Unavailable)
      expect(workspace.path).not_to exist
    end
  end
end
