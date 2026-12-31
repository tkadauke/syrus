require "rails_helper"

RSpec.describe RepoDefaultBranchSyrusYmlCache do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, default_branch: "main") }
  subject(:cache) { described_class.new(repository: repository, user: user) }

  around do |example|
    previous_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = previous_cache
  end

  it "returns a determined snapshot by immutable revision" do
    result = RepoDefaultBranchSyrusYml::Result.new(
      config: SyrusYml.new("visual_review:\n  enabled: false\n").parse,
      source: ".syrus.yml", note: nil, outcome: :loaded
    )

    cache.write(result: result, revision: "abc123")

    lookup = cache.lookup
    expect(lookup.source).to eq(:cache_hit)
    expect(lookup.revision).to eq("abc123")
    expect(lookup.result.config.visual_review.enabled).to be(false)
  end

  describe "RepoDefaultBranchSyrusYml.cached_for_job" do
    include ActiveJob::TestHelper

    let(:job) { Factories.job_record(user: user, repository: repository) }

    # Regression: the Coworkers review gate read .syrus.yml inline for every
    # Job detail render, 2-4s per review-view load.
    it "answers from the snapshot without reading the repository" do
      result = RepoDefaultBranchSyrusYml::Result.new(config: SyrusYml.new("{}").parse, source: ".syrus.yml", note: nil, outcome: :loaded)
      cache.write(result: result, revision: "abc123")
      calls = FakeRepositoryContentProvider.calls.dup

      expect(RepoDefaultBranchSyrusYml.cached_for_job(job)).to be_loaded
      expect(FakeRepositoryContentProvider.calls).to eq(calls)
    end

    it "schedules a refresh and answers unavailable on a miss" do
      calls = FakeRepositoryContentProvider.calls.dup

      result = nil
      expect { result = RepoDefaultBranchSyrusYml.cached_for_job(job) }
        .to have_enqueued_job(RefreshRepoDefaultBranchSyrusYmlJob).with(repository.id, user.id)
      expect(FakeRepositoryContentProvider.calls).to eq(calls)
      expect(result.outcome).to eq(:unavailable)
      expect(result).not_to be_determined
    end
  end

  it "does not turn an unavailable refresh into an authoritative snapshot" do
    unavailable = RepoDefaultBranchSyrusYml::Result.new(
      config: nil, source: "none", note: "timed out", outcome: :unavailable
    )

    cache.write(result: unavailable, revision: "abc123")

    expect(cache.lookup.source).to eq(:cache_miss)
    expect(cache.lookup.result).to be_nil
  end

  it "snapshots an invalid config without treating it as determined" do
    invalid = RepoDefaultBranchSyrusYml::Result.new(
      config: nil, source: ".syrus.yml", note: "bad config", outcome: :invalid
    )

    cache.write(result: invalid, revision: "abc123")

    lookup = cache.lookup
    expect(lookup.source).to eq(:cache_hit)
    expect(lookup.revision).to eq("abc123")
    expect(lookup.result.outcome).to eq(:invalid)
    expect(lookup.result).not_to be_determined
  end

  it "scopes snapshots to the reading user's authorization" do
    other_user = Factories.user(github_token: "ghp_other")
    result = RepoDefaultBranchSyrusYml::Result.new(config: SyrusYml.new("").parse, source: ".syrus.yml", note: nil)
    cache.write(result: result, revision: "abc123")

    lookup = described_class.new(repository: repository, user: other_user).lookup

    expect(lookup.source).to eq(:cache_miss)
  end

  it "invalidates the pointer after the bounded freshness interval" do
    result = RepoDefaultBranchSyrusYml::Result.new(config: SyrusYml.new("").parse, source: ".syrus.yml", note: nil)
    cache.write(result: result, revision: "abc123")

    travel described_class::FRESHNESS_INTERVAL + 1.second

    expect(cache.lookup.source).to eq(:cache_miss)
  end

  it "moves the freshness pointer when a changed config resolves at a new revision" do
    enabled = RepoDefaultBranchSyrusYml::Result.new(
      config: SyrusYml.new("visual_review:\n  enabled: true\n").parse, source: ".syrus.yml", note: nil
    )
    disabled = RepoDefaultBranchSyrusYml::Result.new(
      config: SyrusYml.new("visual_review:\n  enabled: false\n").parse, source: ".syrus.yml", note: nil
    )
    cache.write(result: enabled, revision: "old")

    cache.write(result: disabled, revision: "new")

    expect(cache.lookup.revision).to eq("new")
    expect(cache.lookup.result.config.visual_review.enabled).to be(false)
  end

  it "coalesces background refreshes" do
    expect {
      expect(cache.enqueue_refresh).to be(true)
      expect(cache.enqueue_refresh).to be(false)
    }.to have_enqueued_job(RefreshRepoDefaultBranchSyrusYmlJob).with(repository.id, user.id).once
  end
end
