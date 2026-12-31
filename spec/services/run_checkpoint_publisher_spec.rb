require "rails_helper"

RSpec.describe RunCheckpointPublisher do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "running") }
  let(:workflow) { Workflows::Initial.instantiate(job: job) }
  let(:step) { workflow.steps.find_by!(kind: "implement") }
  let(:run) do
    step.runs.create!(
      job: job,
      user: user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "succeeded",
      head_sha: "abc123",
      base_sha: "base123"
    )
  end
  let(:workspace) { WorkflowWorkspace.new(workflow) }
  let(:git) { GitRunner.new }

  around do |example|
    Dir.mktmpdir("checkpoint") do |dir|
      @remote = File.join(dir, "remote.git")
      @checkout = Pathname.new(dir).join("checkout")
      example.run
    end
  end

  before do
    allow(workspace).to receive(:path).and_return(@checkout)
    allow(GithubAuthenticatedGit).to receive(:run).and_yield(@remote)
    allow(git).to receive(:run).and_call_original
  end

  it "publishes a successful mutation run to an immutable hidden ref" do
    system("git", "init", "--bare", "-q", @remote, exception: true)
    # Reject an interactive push at the remote boundary.
    hook = Pathname.new(@remote).join("hooks/pre-receive")
    hook.write(%Q(#!/bin/sh\ntest "$GIT_TERMINAL_PROMPT" = 0\n))
    hook.chmod(0o755)
    system("git", "init", "-q", @checkout.to_s, exception: true)
    git.run("-c", "user.name=Spec", "-c", "user.email=spec@example.test", "commit", "--allow-empty", "-m", "checkpoint", chdir: @checkout.to_s)
    sha = git.run("rev-parse", "HEAD", chdir: @checkout.to_s).strip
    run.update!(head_sha: sha)

    checkpoint = described_class.publish!(run: run, workspace: workspace, git: git)

    expect(checkpoint).to be_published
    expect(git.run("rev-parse", "refs/syrus/checkpoints/runs/#{run.id}", chdir: @remote).strip).to eq(sha)
    expect(checkpoint).to have_attributes(
      run: run,
      workflow: workflow,
      step: step,
      job: job,
      repository: repository,
      user: user,
      step_kind: "implement",
      commit_sha: sha,
      base_sha: "base123",
      remote_ref: "refs/syrus/checkpoints/runs/#{run.id}"
    )
  end

  it "retries a transient provider failure with bounded backoff" do
    transient = GitRunner::GitError.new(
      [ "push" ], 128, "fatal: unable to access", kind: :transport_transient
    )
    sleeper = class_double(Kernel, sleep: nil)
    allow(git).to receive(:run).with("ls-remote", anything, anything, any_args).and_return("")
    push_attempts = 0
    allow(git).to receive(:run).with("push", anything, anything, any_args) do
      push_attempts += 1
      raise transient if push_attempts == 1

      ""
    end

    checkpoint = described_class.publish!(run: run, workspace: workspace, git: git, sleeper: sleeper)

    expect(checkpoint).to be_published
    expect(sleeper).to have_received(:sleep).with(be_between(0, 1).exclusive)
    expect(push_attempts).to be <= described_class::MAX_PUBLISH_ATTEMPTS
  end

  it "does not retry when only the output reads like a transient failure" do
    lookalike = GitRunner::GitError.new(
      [ "push" ], 1,
      "remote: Internal Server Error\nremote: connection timed out in hook\n! [remote rejected] HEAD (hook declined)"
    )
    sleeper = class_double(Kernel, sleep: nil)
    allow(git).to receive(:run).with("ls-remote", anything, anything, any_args).and_return("")
    allow(git).to receive(:run).with("push", anything, anything, any_args).and_raise(lookalike)

    expect(described_class.publish!(run: run, workspace: workspace, git: git, sleeper: sleeper)).to be_nil

    expect(git).to have_received(:run).with("push", anything, anything, any_args).once
  end

  it "does not push again when the immutable ref already points at the same SHA" do
    allow(git).to receive(:run).with("ls-remote", anything, anything, any_args).and_return("abc123\trefs/syrus/checkpoints/runs/#{run.id}\n")
    expect(git).not_to receive(:run).with("push", anything, anything, any_args)

    checkpoint = described_class.publish!(run: run, workspace: workspace, git: git)

    expect(checkpoint).to be_published
  end

  it "records failure when the immutable ref points at a different SHA" do
    allow(git).to receive(:run).with("ls-remote", anything, anything, any_args).and_return("def456\trefs/syrus/checkpoints/runs/#{run.id}\n")

    expect(described_class.publish!(run: run, workspace: workspace, git: git)).to be_nil
    checkpoint = run.reload.run_checkpoint
    expect(checkpoint.status).to eq("failed")
    expect(checkpoint.error_message).to include("def456", run.head_sha, checkpoint.remote_ref)
    expect(git).not_to have_received(:run).with("push", any_args)
  end

  it "records a sanitized failure when GitHub push protection rejects the checkpoint" do
    finding = GithubPushProtection::Finding.new(secret_type: "Token", commit_sha: "a" * 40, path: "x.rb", line: 2)
    rejected = GithubPushProtection::Rejected.new([ "push", "u", "abc123:refs/syrus/checkpoints/runs/#{run.id}" ], 1, findings: [ finding ], ref: "refs/x")
    allow(git).to receive(:run).with("ls-remote", anything, anything, any_args).and_return("")
    allow(git).to receive(:run).with("push", anything, anything, any_args).and_raise(rejected)

    expect(described_class.publish!(run: run, workspace: workspace, git: git)).to be_nil

    checkpoint = run.reload.run_checkpoint
    expect(checkpoint.status).to eq("failed")
    expect(checkpoint.error_message).to include("push protection").and include("x.rb:2")
    expect(PushProtection::Ledger.for(workflow).clean_anchor).to be_nil
  end

  it "advances the clean anchor only after the checkpoint push succeeds" do
    allow(git).to receive(:run).with("ls-remote", anything, anything, any_args).and_return("")
    allow(git).to receive(:run).with("push", anything, anything, any_args).and_return("")

    described_class.publish!(run: run, workspace: workspace, git: git)

    expect(PushProtection::Ledger.for(workflow).clean_anchor).to eq("abc123")
  end
end
