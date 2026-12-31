require "rails_helper"

RSpec.describe PollHotfixSyncJob do
  include HotfixSyncConfig

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, default_branch: "main") }
  let(:syncs) { Workflow.joins(:job).where(jobs: { repository_id: repository.id }, trigger_kind: "hotfix_sync") }
  let(:target) { "develop" }
  let(:enabled) { true }

  before { stub_hotfix_config(repository, target: target, enabled: enabled) }

  def stub_relation(relation)
    base = stub_repository_content(repository, ref: "develop", files: {})
    head = stub_repository_content(repository, ref: "main", files: {})
    # The fake snapshot provider has no commit graph.
    allow_any_instance_of(FakeRepositoryContentProvider).to receive(:relation).and_call_original
    allow_any_instance_of(FakeRepositoryContentProvider).to receive(:relation).with(base.id, head.id).and_return(relation)
  end

  def expect_no_comparison
    previous_calls = FakeRepositoryContentProvider.calls.size
    expect { described_class.perform_now(repository.id) }.not_to change { syncs.count }
    expect(FakeRepositoryContentProvider.calls.drop(previous_calls).map(&:first)).not_to include(:resolve)
  end

  def expect_sync
    described_class.perform_now(repository.id)

    sync = syncs.sole
    expect(sync.artifact("hotfix_sync_source_branch")).to eq("main")
    expect(sync.artifact("hotfix_sync_target_branch")).to eq("develop")
  end

  it "does nothing for an unknown repository id" do
    expect { described_class.perform_now(-1) }.not_to raise_error
  end

  it "does nothing for an archived repository" do
    repository.archive!

    expect_no_comparison
  end

  context "when hotfix sync is disabled" do
    let(:enabled) { false }

    it "does nothing when hotfix sync is not enabled" do
      expect_no_comparison
    end
  end

  context "with the default branch as the target" do
    let(:target) { "main" }

    it "does nothing when the source and target branches resolve to the same branch" do
      expect_no_comparison
    end
  end

  it "does nothing when a hotfix sync is already pending for this repository" do
    HotfixSyncDispatcher.call!(repository: repository)

    expect_no_comparison
  end

  it "does nothing when the development branch already contains the release branch's tip" do
    stub_relation(:identical)

    expect { described_class.perform_now(repository.id) }.not_to change { syncs.count }
  end

  it "does nothing when the release branch is behind the development branch" do
    stub_relation(:behind)

    expect { described_class.perform_now(repository.id) }.not_to change { syncs.count }
  end

  it "dispatches a hotfix sync when the release branch has commits missing from the development branch" do
    stub_relation(:ahead)

    expect_sync
  end

  it "dispatches a hotfix sync when the branches have diverged" do
    stub_relation(:diverged)

    expect_sync
  end

  it "does not raise when the repository content provider is unavailable" do
    allow_any_instance_of(FakeRepositoryContentProvider).to receive(:relation).and_raise(RepositoryContent::Unavailable.new("rate limited"))

    expect { described_class.perform_now(repository.id) }.not_to change { syncs.count }
  end

  it "does nothing when a branch has not reached the mirror or host yet" do
    stub_repository_content(repository, ref: "develop", files: {})

    expect { described_class.perform_now(repository.id) }.not_to change { syncs.count }
  end
end
