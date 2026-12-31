require "rails_helper"

RSpec.describe WorkflowSourceSnapshots::RefPublisher, :ci_only do
  let_it_be(:job) { Factories.job }
  let(:workflow) { job.workflows.last }
  let(:step) { workflow.steps.first }
  let(:run) { step.runs.create!(job: job, user: job.user, trigger_kind: workflow.trigger_kind) }
  let(:workspace) { WorkflowWorkspace.new(workflow) }
  let(:git) { GitRunner.new }
  let(:sleeper) { class_double(Kernel, sleep: nil) }
  let(:random) { class_double(Random, rand: 0.4) }
  let(:source_sha) { "a" * 40 }
  let(:remote_ref) { "refs/syrus/source-snapshots/runs/#{run.id}" }

  before do
    allow(GithubAuthenticatedGit).to receive(:run) { |**_, &block| block.call("https://example.test/repo.git") }
  end

  def publish!
    described_class.publish!(run: run, workspace: workspace, source_sha: source_sha, remote_ref: remote_ref,
      git: git, sleeper: sleeper, random: random)
  end

  def git_error(output, kind: :transport_transient)
    GitRunner::GitError.new([ "push" ], 128, output, kind: kind)
  end

  it "retries commit_refs_rules failures and publishes the exact immutable SHA" do
    allow(git).to receive(:run).with("ls-remote", anything, remote_ref, any_args).and_return("")
    published = []
    attempts = 0
    allow(git).to receive(:run).with("push", anything, "#{source_sha}:#{remote_ref}", any_args) do
      attempts += 1
      raise git_error("remote: fatal error in commit_refs_rules") if attempts == 1

      published << source_sha
      ""
    end

    expect(publish!).to eq(remote_ref)
    expect(published).to include(source_sha)
    # With the fixed random sample, the first retry adds 10% jitter.
    delay = described_class::RETRY_DELAYS.first * 1.1
    expect(sleeper).to have_received(:sleep).with(be_within(0.0005).of(delay)).once
  end

  it "retries on the error's declared kind, not on its output" do
    allow(git).to receive(:run).with("ls-remote", anything, remote_ref, any_args).and_return("")
    published = []
    attempts = 0
    allow(git).to receive(:run).with("push", anything, "#{source_sha}:#{remote_ref}", any_args) do
      attempts += 1
      raise GitRunner::GitError.new([ "push" ], 128, "opaque", kind: :transport_transient) if attempts == 1

      published << source_sha
      ""
    end

    expect(publish!).to eq(remote_ref)
    expect(published).to include(source_sha)
  end

  it "does not retry a failure declared with another kind even if its text looks transient" do
    allow(git).to receive(:run).with("ls-remote", anything, remote_ref, any_args).and_return("")
    expect(git).to receive(:run).with("push", anything, "#{source_sha}:#{remote_ref}", any_args).once
      .and_raise(GitRunner::GitError.new([ "push" ], 128, "fatal: early EOF", kind: :auth_denied))

    expect { publish! }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError)
  end

  it "records the original error and complete retry history when transient retries are exhausted" do
    allow(git).to receive(:run).with("ls-remote", anything, remote_ref, any_args).and_return("")
    allow(git).to receive(:run).with("push", anything, "#{source_sha}:#{remote_ref}", any_args)
      .and_raise(git_error("remote: fatal error in commit_refs_rules"))

    expect { publish! }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError)

    evidence = workflow.reload.artifact(described_class::ARTIFACT_KEY)
    expect(evidence).to include("source_sha" => source_sha, "source_ref" => remote_ref)
    expect(evidence.fetch("attempts").map { |entry| entry["attempt"] }).to eq((1..described_class::MAX_ATTEMPTS).to_a)
    expect(evidence.fetch("original_error")).to eq(evidence.fetch("attempts").first)
    expect(evidence.fetch("attempts").pluck("classification")).to all(eq("transient_remote_failure"))
    expect(evidence.fetch("attempts").first.fetch("message")).to include("commit_refs_rules")
  end

  it "accepts an already-published ref that matches the immutable SHA" do
    allow(git).to receive(:run).with("ls-remote", anything, remote_ref, any_args)
      .and_return("#{source_sha}\t#{remote_ref}\n")
    expect(git).not_to receive(:run).with("push", anything, anything, any_args)

    expect(publish!).to eq(remote_ref)
  end

  # GitRunner merges stderr into the output it returns. A credential helper
  # or proxy complaining on stderr while ls-remote still succeeded put
  # "fatal: ..." first, and the publisher read "fatal:" as the ref's SHA and
  # failed the step for a ref that was simply not published yet.
  it "ignores diagnostic lines when reading the published ref" do
    allow(git).to receive(:run).with("ls-remote", anything, remote_ref, any_args)
      .and_return("fatal: unable to read credential helper output\n")
    expect(git).to receive(:run).with("push", anything, "#{source_sha}:#{remote_ref}", any_args).and_return("")

    expect(publish!).to eq(remote_ref)
  end

  it "finds the matching ref line after diagnostic noise" do
    allow(git).to receive(:run).with("ls-remote", anything, remote_ref, any_args)
      .and_return("warning: redirecting to https://example.test/repo.git/\n#{source_sha}\t#{remote_ref}\n")
    expect(git).not_to receive(:run).with("push", anything, anything, any_args)

    expect(publish!).to eq(remote_ref)
  end

  it "rejects an already-published ref that targets another SHA" do
    allow(git).to receive(:run).with("ls-remote", anything, remote_ref, any_args)
      .and_return("#{'b' * 40}\t#{remote_ref}\n")

    expect { publish! }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError)
    expect(git).not_to have_received(:run).with("push", anything, anything, any_args)
  end

  it "does not retry permanent authentication failures" do
    allow(git).to receive(:run).with("ls-remote", anything, remote_ref, any_args).and_return("")
    expect(git).to receive(:run).with("push", anything, anything, any_args)
      .once.and_raise(git_error("remote: Authentication failed", kind: :auth_denied))

    expect { publish! }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError) do |error|
      expect(error.cause).to have_attributes(kind: :auth_denied)
    end
    expect(sleeper).not_to have_received(:sleep)
  end

  it "does not retry GitHub push-protection failures" do
    finding = GithubPushProtection::Finding.new(secret_type: "Token", commit_sha: source_sha, path: "x.rb", line: 2)
    rejected = GithubPushProtection::Rejected.new([ "push" ], 1, findings: [ finding ], ref: remote_ref)
    allow(git).to receive(:run).with("ls-remote", anything, remote_ref, any_args).and_return("")
    expect(git).to receive(:run).with("push", anything, anything, any_args).once.and_raise(rejected)

    expect { publish! }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError) do |error|
      expect(error.cause).to equal(rejected)
    end
    expect(sleeper).not_to have_received(:sleep)
  end
end
