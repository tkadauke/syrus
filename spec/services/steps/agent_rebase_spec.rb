require "rails_helper"

RSpec.describe Steps::AgentRebase do
  let(:repository) { Factories.repository(owner: "acme", name: "widgets", default_branch: "main") }
  let(:job) do
    Factories.job(
      repository: repository,
      pr_number: 17,
      branch_name: "syrus/issue-42-1"
    )
  end
  let(:workflow) { Workflows::Rebase.instantiate(job: job, base_branch: "syrus/parent-branch") }
  let(:step) { workflow.steps.find_by!(kind: "agent_rebase") }
  let(:run) do
    step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider
    )
  end
  let(:handler) { described_class.new(run) }
  let(:workspace) { instance_double(WorkflowWorkspace, setup: nil, path: Pathname.new("/tmp/workspace")) }
  let(:git) { instance_double(GitRunner, run: "") }

  before do
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(GithubAuthenticatedGit).to receive(:run).and_yield("https://x-access-token:token@github.com/acme/widgets.git")
    allow(handler).to receive(:run_agent)
    allow(handler).to receive(:head_sha).and_return("abc1234567890", "def4567890123")
  end

  it "builds the rebase prompt from the observed PR base branch and records the new HEAD" do
    handler.call

    expect(workspace).to have_received(:setup)
    expect(handler).to have_received(:run_agent).with(prompt: run.reload.prompt)
    expect(run.prompt).to include("acme/widgets#17")
    expect(run.prompt).to include("syrus/issue-42-1")
    expect(run.prompt).to include("syrus/parent-branch")
    expect(run.head_sha).to eq("def4567890123")
    expect(run.job_logs.pluck(:chunk).join("\n")).to include("agent_rebase: rebased abc1234")
  end

  # Regression: the agent was told to fetch the base itself, which fails on a
  # private repository (agents have no GitHub credentials). The step now
  # refreshes origin/<base> with Syrus's credentials before the agent starts.
  it "fetches the base with Syrus's credentials before the agent runs" do
    calls = []
    allow(git).to receive(:run) { |*args, **| calls << args.first(3) && "" }
    allow(handler).to receive(:run_agent) { calls << :agent }

    handler.call

    expect(GithubAuthenticatedGit).to have_received(:run)
      .with(hash_including(repository: repository, user: job.user, git: git, operation_type: "git_agent_rebase_fetch"))
    expect(calls).to eq([
      [ "fetch", "https://x-access-token:token@github.com/acme/widgets.git", "+refs/heads/syrus/parent-branch:refs/remotes/origin/syrus/parent-branch" ],
      :agent
    ])
  end

  it "publishes a durable checkpoint for the head it records" do
    expect(RunCheckpointPublisher).to receive(:publish!) do |run:, **|
      expect(run.head_sha).to eq("def4567890123")
    end

    handler.call
  end

  it "does not rebuild an existing prompt" do
    run.update!(prompt: "Use this exact rebase prompt.")

    expect(Prompts::Rebase).not_to receive(:new)

    handler.call

    expect(run.reload.prompt).to eq("Use this exact rebase prompt.")
    expect(handler).to have_received(:run_agent).with(prompt: "Use this exact rebase prompt.")
  end

  it "fails when the agent does not advance HEAD" do
    allow(handler).to receive(:head_sha).and_return("abc1234567890", "abc1234567890")

    expect { handler.call }.to raise_error(
      Steps::Base::StepFailed,
      "agent_rebase: agent didn't move HEAD (rebase aborted or no-op)"
    ) { |error|
      expect(error.problem.code).to eq("rebase_no_progress")
      expect(error.problem.provenance).to eq("structured")
      expect(error.problem.evidence).to eq(head_sha: "abc1234567890")
    }

    expect(run.reload.head_sha).to be_nil
  end
end
