require "rails_helper"
require "tmpdir"

RSpec.describe Coworkers::ReviewMemoryLifecycle do
  let(:owner) { Factories.user }
  let(:repository) { Factories.repository(user: owner) }
  let(:workspace_repository) { Factories.repository(user: owner) }
  let(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya", state: "active",
      workspace_repo: workspace_repository.remote_url)
  end
  let(:job) { Factories.job_with_run(user: owner, repository: repository) }
  let(:step) { Step.create!(workflow: job.latest_workflow, kind: "coworker_review", position: 99) }
  let(:run) { step.runs.create!(job: job, trigger_kind: "initial", agent_provider: "codex", model: "test") }
  let(:evidence) do
    ReviewEvidence.create!(run:, workflow: run.workflow, step:, reviewer: coworker, review_kind: "coworker",
      provider: "codex", model: "test", reviewed_base_sha: "a" * 40, reviewed_head_sha: "b" * 40,
      canonical_diff_sha256: "c" * 64, prompt_version: "1", checklist_version: "d" * 64, tool_policy_version: "1")
  end

  around do |example|
    Dir.mktmpdir("coworker-review-spec") do |directory|
      previous_root = ENV["SYRUS_DATA_ROOT"]
      ENV["SYRUS_DATA_ROOT"] = directory
      @remote = Pathname(directory).join("home.git")
      example.run
    ensure
      ENV["SYRUS_DATA_ROOT"] = previous_root
    end
  end

  before do
    @directory = Coworkers::ReviewWorkspace.path_for(run)
    @directory.mkpath
  end

  def prepare_checkout
    git = GitRunner.new
    git.run("init", "--bare", @remote.to_s)
    remote = Coworkers::RemoteWorkspace.for_coworker(coworker, authenticated_url: @remote.to_s)
    remote.seed!(branch: "coworkers/maya", files: { "SOUL.md" => "identity" },
      identity: Coworkers::GitIdentity.new(name: coworker.name, handle: coworker.handle))
    allow(GithubAuthenticatedGit).to receive(:run).and_yield(@remote.to_s)
    described_class.prepare!(coworker:, run:, evidence:, criteria: [])
  end

  def context
    Coworkers::ReviewContext.create!(run:, review_evidence: evidence, coworker:,
      manifest: { "protected_prompt" => { "sha256" => "safe" } }, exact_context: { "protected_prompt" => "secret" },
      workspace_path: @directory.to_s)
  end

  it "bounds curated updates to approved non-symlink memory paths" do
    record = context
    expect(described_class.update!(coworker:, run:, path: "memory/preferences.md", content: "Keep it terse."))
      .to eq("memory/preferences.md")
    expect(@directory.join("memory/preferences.md").read).to eq("Keep it terse.")
    expect { described_class.update!(coworker:, run:, path: "../credentials", content: "bad") }
      .to raise_error(ArgumentError)
    expect(record.reload.exact_context).to eq("protected_prompt" => "secret")
  end

  it "requests only explicitly selected memories through the memory provider boundary" do
    step.update!(details: { "review_memory_ids" => [ "12", 12, "invalid" ] })
    selected = [ { id: 12, revision: "2026-11-06T10:00:00Z", content: "Use the repository policy." } ]
    allow(Syrus::Host::Memory).to receive(:selected_review_memories).and_return(selected)

    record = prepare_checkout

    expect(record.manifest.fetch("memories")).to contain_exactly(include("id" => 12, "revision" => selected.first.fetch(:revision)))
    expect(described_class.prompt_section(record)).to include(selected.first.fetch(:content))
    expect(Syrus::Host::Memory).to have_received(:selected_review_memories)
      .with(hash_including(user: owner, repository_id: repository.id, ids: [ 12 ]))
  end

  it "writes one deterministic journal and makes persistence retry-idempotent" do
    record = prepare_checkout
    described_class.persist!(coworker:, run:, key_learning: "Check authorization boundaries.", verdict: "approved")
    sha = record.reload.persisted_commit_sha
    expect(sha).to be_present
    expect {
      described_class.persist!(coworker:, run:, key_learning: "A retry must not replace the journal.", verdict: "approved")
    }.not_to change { record.reload.persisted_at }

    git = GitRunner.new
    expect(git.run("rev-parse", "coworkers/maya", chdir: @remote.to_s).strip).to eq(sha)
    journal = git.run("show", "#{sha}:reviews/journal/evidence-#{evidence.id}.md", chdir: @remote.to_s)
    expect(journal).to include("Reviewed SHA: #{evidence.reviewed_head_sha}", "Key learning: Check authorization boundaries.")
    expect(@directory.join("reviews/journal/evidence-#{evidence.id}.md").read).to eq(journal)
  end

  it "registers repository merge drivers before reconciling the reviewer checkout" do
    record = prepare_checkout
    @directory.join(".gitattributes").write("memory/** merge=notes\n")
    @directory.join("bin").mkdir
    driver = @directory.join("bin/merge-notes")
    driver.write("#!/bin/sh\nexit 0\n")
    driver.chmod(0o755)
    git = GitRunner.new
    allow(GitRunner).to receive(:new).and_return(git)
    allow(git).to receive(:run).and_wrap_original do |original, *args, **options|
      if args.first == "rebase"
        expect(original.call("config", "--get", "merge.notes.driver", chdir: @directory.to_s)).to include(driver.to_s)
      end
      original.call(*args, **options)
    end

    described_class.persist!(coworker:, run:, key_learning: "Check merge drivers.", verdict: "approved")

    expect(record.reload.persistence_state).to eq("persisted")
    expect(git).to have_received(:run).with("rebase", "origin/coworkers/maya", any_args)
  end

  it "tombstones raw context while preserving the safe manifest and lineage" do
    record = context
    record.tombstone!
    expect(record.reload).to have_attributes(exact_context: "[tombstoned]", persistence_state: "tombstoned",
      manifest: { "protected_prompt" => { "sha256" => "safe" } }, run_id: run.id)
  end

  it "never moves a tombstoned context back into the live lifecycle" do
    record = context
    record.tombstone!

    expect do
      described_class.update!(coworker:, run:, path: "memory/preferences.md", content: "revive")
    end.to raise_error(described_class::PersistenceError)
    expect do
      described_class.persist!(coworker:, run:, key_learning: "revive", verdict: "approved")
    end.to raise_error(described_class::PersistenceError)

    expect(record.reload).to have_attributes(persistence_state: "tombstoned", exact_context: "[tombstoned]")
  end

  it "purges plugin-owned context and its isolated workspace without deleting generic evidence" do
    record = context
    @directory.join("restricted.md").write("private")

    coworker.destroy!

    expect(@directory).not_to exist
    expect(Coworkers::ReviewContext.where(id: record.id)).to be_empty
    expect(ReviewEvidence.where(id: evidence.id)).to exist
  end

  it "purges an already-tombstoned context without revalidating its removed workspace" do
    record = context
    record.tombstone!
    @directory.rmdir

    coworker.destroy!

    expect(Coworkers::ReviewContext.where(id: record.id)).to be_empty
    expect(ReviewEvidence.where(id: evidence.id)).to exist
  end

  it "serializes persistence for the coworker home branch" do
    prepare_checkout
    allow(Coworkers::OperationLock).to receive(:with).and_call_original

    described_class.persist!(coworker:, run:, key_learning: "Keep boundaries narrow.", verdict: "approved")

    expect(Coworkers::OperationLock).to have_received(:with).with(coworker, wait: 30)
  end

  it "records only redacted persistence failure details" do
    record = context
    error = GitRunner::GitError.new([ "push" ], 1, "https://x-access-token:secret@github.com failed")
    allow(GithubAuthenticatedGit).to receive(:run).and_raise(error)
    GitRunner.new.run("init", @directory.to_s)

    expect { described_class.persist!(coworker:, run:, key_learning: "No secrets.", verdict: "needs_work") }
      .to raise_error(described_class::PersistenceError) { |failure| expect(failure.message).not_to include("secret", "github.com") }
    expect(record.reload.persistence_error_code).to eq("coworker_memory_persistence_failed")
    expect(record.reload.persistence_error_details.to_json).not_to include("secret", "github.com")
  end

  it "keeps Git credentials out of command arguments and removes the askpass helper" do
    allow(GithubAuthenticatedGit).to receive(:run).and_yield("https://x-access-token:top-secret@github.com/acme/home.git")
    git = GitRunner.new
    allow(GitRunner).to receive(:new).and_return(git)
    helpers = []
    allow(git).to receive(:run).and_wrap_original do |original, *args, **options|
      next original.call(*args, **options) unless args.first == "clone"

      expect(args).to include("https://github.com/acme/home.git")
      expect(args.join(" ")).not_to include("top-secret", "x-access-token")
      helpers << options.fetch(:env).fetch("GIT_ASKPASS")
      expect(File.read(helpers.last)).to include("top-secret")
    end

    described_class.prepare!(coworker:, run:, evidence:, criteria: [])

    expect(helpers).not_to be_empty
    helpers.each { |path| expect(File).not_to exist(path) }
  end
end
