require "rails_helper"

RSpec.describe App::CognitiveDebtPayload do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, issue_number: 91) }

  def diff_version(path:, created_at:)
    @version_index = @version_index.to_i + 1
    DiffReviewVersion.create!(
      job: job,
      version_index: @version_index,
      base_sha: "base#{@version_index}",
      head_sha: "head#{@version_index}",
      source_key: "spec-#{@version_index}",
      files_snapshot: [ { "path" => path, "status" => "modified" } ],
      created_at: created_at
    )
  end

  def review(path, at:)
    CognitiveEngagementEvent.create!(
      repository:, user:, path:, occurred_at: at, anchor_kind: "range", start_line: 1, end_line: 1,
      source_type: "diff_review_comment", engagement_kind: "reviewed", evidence_type: "Spec",
      evidence_key: SecureRandom.uuid, weight: 0.8
    )
  end

  describe ".for" do
    # Regression: this used `ORDER BY created_at DESC` while plucking
    # `files_snapshot`, so MySQL sorted every row in the repository carrying a
    # ~25KB JSON blob. At production scale that was ~91MB of sort payload and
    # the repository page 500'd with "Out of sort memory". The result must stay
    # identical without asking the database to sort.
    it "keeps the newest timestamp per path" do
      old = 10.days.ago.change(usec: 0)
      recent = 1.day.ago.change(usec: 0)
      diff_version(path: "app/a.rb", created_at: old)
      diff_version(path: "app/a.rb", created_at: recent)
      diff_version(path: "app/b.rb", created_at: old)

      %w[app/a.rb app/b.rb].each { |path| review(path, at: old) }
      files = described_class.for(repository:).fetch(:files).index_by { |row| row.fetch(:key) }
      expect(files.fetch("app/a.rb")).to include(stale_count: 1)
      expect(files.fetch("app/b.rb")).to include(covered_count: 1)

      review("app/a.rb", at: recent)
      expect(described_class.for(repository:).fetch(:files)).to all(include(covered_count: 1))
    end

    it "issues no sorted query over the snapshot column" do
      diff_version(path: "app/a.rb", created_at: 1.day.ago)
      review("app/a.rb", at: 2.days.ago)
      queries = []
      capture = ->(*, event) { queries << event[:sql] if event[:sql].include?("files_snapshot") }
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        expect(described_class.for(repository:).fetch(:files).sole).to include(stale_count: 1)
      end

      expect(queries).not_to include(match(/ORDER BY .*created_at/i))
    end

    it "spans more rows than a single batch" do
      stub_const("App::CognitiveDebtPayload::DIFF_VERSION_BATCH_SIZE", 2)
      paths = 5.times.map { |i| "app/f#{i}.rb" }
      paths.each_with_index do |path, i|
        diff_version(path:, created_at: (10 - i).days.ago)
        review(path, at: 2.days.ago)
      end

      files = described_class.for(repository:).fetch(:files)
      expect(files.pluck(:key)).to match_array(paths)
      expect(files).to all(include(covered_count: 1))
    end
  end
  describe ".cached / .refresh!" do
    # The test environment uses :null_store, so caching is a no-op there and
    # these would pass vacuously. Swap in a real store for this block.
    around do |example|
      previous = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      example.run
    ensure
      Rails.cache = previous
    end

    it "serves a second call from cache without recomputing" do
      diff_version(path: "app/a.rb", created_at: 1.day.ago)
      first = described_class.cached(repository: repository)
      travel(1.minute) { expect(described_class.cached(repository: repository)).to eq(first) }
    end

    # The key must NOT rotate per diff review version: an active repository
    # would then miss on every page load and recompute inline, which is the
    # cost this cache exists to remove. Staleness is bounded by the refresh
    # job and the TTL instead.
    it "keeps a stable key as new diff review versions land" do
      diff_version(path: "app/a.rb", created_at: 2.days.ago)
      first = described_class.cache_key(repository)
      diff_version(path: "app/b.rb", created_at: 1.day.ago)

      expect(described_class.cache_key(repository)).to eq(first)
    end

    it "refresh! writes the snapshot that cached reads back" do
      diff_version(path: "app/a.rb", created_at: 1.day.ago)
      refreshed = described_class.refresh!(repository: repository)

      travel(1.minute) { expect(described_class.cached(repository: repository)).to eq(refreshed) }
    end
  end
end
