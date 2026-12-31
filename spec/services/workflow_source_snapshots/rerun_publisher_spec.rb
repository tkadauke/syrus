require "rails_helper"

RSpec.describe WorkflowSourceSnapshots::RerunPublisher do
  let(:remote_ref) { "refs/syrus/source-snapshots/runs/1" }
  let(:git) { GitRunner.new }
  let_it_be(:run) { Factories.job.initial_run }

  around do |example|
    Dir.mktmpdir do |path|
      @remote = path
      example.run
    end
  end

  def remote(*args)
    git.run(*args, chdir: @remote).strip
  end

  before do
    remote("init", "-b", "main")
    remote("-c", "user.name=Tester", "-c", "user.email=test@example.org", "commit", "--allow-empty", "-m", "source")
    @sha = remote("rev-parse", "HEAD")
    allow(GithubAuthenticatedGit).to receive(:run) { |**_, &block| block.call(@remote) }
  end

  def publish(sha = @sha)
    snapshot = WorkflowSourceSnapshot.new(source_sha: sha, source_ref: remote_ref)
    described_class.ensure!(snapshot:, run:)
  end

  it "restores the missing ref from the exact durable object even after the branch moves" do
    remote("-c", "user.name=Tester", "-c", "user.email=test@example.org", "commit", "--allow-empty", "-m", "later")
    expect(publish).to eq(remote_ref)
    expect(remote("rev-parse", remote_ref)).to eq(@sha)
  end

  it "can republish from a durable bundle when the remote lacks the object" do
    bundle = File.join(@remote, "source.bundle")
    remote("bundle", "create", bundle, "HEAD")
    snapshot = WorkflowSourceSnapshots.record!(workflow: run.workflow, creator_step: run.step,
      source_sha: @sha, source_ref: remote_ref, tree_sha: remote("rev-parse", "HEAD^{tree}"))
    blob = File.open(bundle, "rb") do |file|
      ActiveStorage::Blob.create_and_upload!(io: file, filename: "source.bundle", content_type: "application/x-git-bundle")
    end
    snapshot.source_bundle.attach(blob)
    Dir.mktmpdir do |empty|
      git.run("init", "--bare", chdir: empty)
      allow(GithubAuthenticatedGit).to receive(:run) { |**_, &block| block.call(empty) }
      expect(described_class.ensure!(snapshot:, run:)).to eq(remote_ref)
      expect(git.run("rev-parse", remote_ref, chdir: empty).strip).to eq(@sha)
    end
  end

  it "only probes an existing matching ref and rejects a conflicting ref" do
    remote("update-ref", remote_ref, @sha)
    expect(publish).to eq(remote_ref)
    expect(GithubAuthenticatedGit).to have_received(:run).once
    expect { publish("a" * 40) }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError)
    expect(remote("rev-parse", remote_ref)).to eq(@sha)
  end

  it "does not substitute the branch tip when the commit is unavailable" do
    expect { publish("b" * 40) }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError)
    expect(remote("ls-remote", @remote, remote_ref)).to be_empty
  end
end
