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
