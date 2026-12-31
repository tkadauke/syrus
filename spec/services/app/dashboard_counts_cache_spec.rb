require "rails_helper"

# Sidebar/total counts are cached per (user, scope, repositories) under
# count revisions that only move on count-relevant commits, coalesced to one
# write per COUNT_REVISION_GRANULARITY, plus a coarse COUNTS_TTL wall-clock
# bucket. These examples pin the contract: touches and poll bookkeeping don't
# invalidate, a state change does (immediately for the first change in a
# bucket, within two buckets for coalesced follow-ups), time-driven folders
# roll over with the TTL bucket, and a warm chrome read issues a bounded
# number of queries independent of how many rows exist.
RSpec.describe "dashboard counts cache" do
  let_it_be(:user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user) }
  let(:cache_store) { ActiveSupport::Cache::MemoryStore.new }
  let(:granularity) { App::DashboardChromeCache::COUNT_REVISION_GRANULARITY }
  let(:ttl) { App::DashboardChromeCache::COUNTS_TTL }
  # Aligned to both the TTL and the revision bucket so offsets below land in
  # predictable buckets, and far enough after the setup records' real-time
  # commits that their revisions have settled by t0.
  let(:t0) { Time.zone.at(((Time.current.to_i / ttl) + 2) * ttl) }

  before do
    SmartFolder.ensure_builtins_for_subject!("job")
    allow(Rails).to receive(:cache).and_return(cache_store)
  end

  def chrome
    App::DashboardPayload.call(user: user, params: ActionController::Parameters.new(subject: "job", section: "chrome"))
  end

  def cached_chrome
    hits = []
    capture = ->(*, event) { hits << event[:key] if event[:key].to_s.include?("dashboard_smart_folder_counts") }
    result = ActiveSupport::Notifications.subscribed(capture, "cache_fetch_hit.active_support") { chrome }
    expect(hits).not_to be_empty
    result
  end

  def folder_count(payload, folder)
    payload.fetch(:smart_folders).find { |item| item[:id] == folder.id }.fetch(:count)
  end

  def user_folder(name, filter)
    SmartFolder.create!(user: user, subject_type: "job", kind: "user_defined", name: name, filter: filter)
  end

  let(:implemented_folder) do
    user_folder("Implemented", { "and" => [ { "field" => "state", "op" => "is", "value" => "implemented" } ] })
  end

  it "does not invalidate counts for touches, poll bookkeeping, or no-op saves" do
    job = Factories.job_record(user: user, repository: repo, state: "implemented")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
    implemented_folder

    expect(travel_to(t0) { folder_count(chrome, implemented_folder) }).to eq(1)

    travel_to(t0 + 5.seconds) do
      job.touch
      workflow.touch
      job.update!(pr_mergeable_checked_at: Time.current, mergeability_checked_at: Time.current)
      workflow.update!(worker_hostname: "worker-7")
      job.save!
      expect(folder_count(cached_chrome, implemented_folder)).to eq(1)
    end
  end

  it "invalidates on a state change, at worst two revision buckets late for coalesced follow-ups" do
    first = Factories.job_record(user: user, repository: repo, state: "queued")
    second = Factories.job_record(user: user, repository: repo, state: "queued")
    implemented_folder

    expect(travel_to(t0) { folder_count(chrome, implemented_folder) }).to eq(0)

    # First relevant change in a bucket rotates the revision immediately.
    travel_to(t0 + 0.5.seconds) { first.update!(state: "implemented") }
    expect(travel_to(t0 + 0.6.seconds) { folder_count(chrome, implemented_folder) }).to eq(1)

    # A second change in the same bucket is coalesced: its write is skipped,
    # so readers in this bucket may still see the previous snapshot ...
    travel_to(t0 + 0.8.seconds) { second.update!(state: "implemented") }
    # ... but the next bucket varies the key, so it is picked up.
    expect(travel_to(t0 + granularity.seconds) { folder_count(chrome, implemented_folder) }).to eq(2)

    # Once the revision is two buckets old the key settles and stays cached.
    travel_to(t0 + (granularity * 2).seconds) { chrome }
    expect(travel_to(t0 + (granularity * 2 + 1).seconds) { folder_count(cached_chrome, implemented_folder) }).to eq(2)
  end

  it "invalidates when a state change and a touch land in the same transaction" do
    job = Factories.job_record(user: user, repository: repo, state: "queued")
    implemented_folder

    expect(travel_to(t0) { folder_count(chrome, implemented_folder) }).to eq(0)
    travel_to(t0 + 5.seconds) do
      Job.transaction do
        job.update!(state: "implemented")
        job.touch
      end
    end

    expect(travel_to(t0 + 5.5.seconds) { folder_count(chrome, implemented_folder) }).to eq(1)
  end

  it "rolls the time-driven stale bucket over without any commit" do
    stale_folder = user_folder("Stale", SmartFolder.attention_preset_filter("stale"))
    job = Factories.job_record(user: user, repository: repo, state: "implemented")
    job.update_columns(updated_at: t0 - 7.days + 10.seconds)

    expect(travel_to(t0) { folder_count(chrome, stale_folder) }).to eq(0)
    # Within the same TTL bucket the snapshot is reused (at most COUNTS_TTL late).
    expect(travel_to(t0 + 20.seconds) { folder_count(chrome, stale_folder) }).to eq(0)
    expect(travel_to(t0 + ttl.seconds) { folder_count(chrome, stale_folder) }).to eq(1)
  end

  it "caches the subject totals under the same revisions" do
    Factories.job_record(user: user, repository: repo, state: "queued")

    expect(travel_to(t0) { chrome.fetch(:counts) }).to include(jobs: 1)
    travel_to(t0 + 5.seconds) { Factories.job_record(user: user, repository: repo, state: "queued") }

    expect(travel_to(t0 + 5.5.seconds) { chrome.fetch(:counts) }).to include(jobs: 2)
  end

  def count_queries(&block)
    queries = 0
    callback = lambda do |*, payload|
      queries += 1 unless payload[:name].in?(%w[SCHEMA TRANSACTION]) || payload[:cached]
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
    queries
  end

  it "keeps a warm chrome read to a bounded number of queries that does not grow with rows" do
    implemented_folder
    3.times { Factories.job_record(user: user, repository: repo, state: "implemented") }

    cold = count_queries { travel_to(t0) { chrome } }
    small = count_queries { travel_to(t0 + 10.seconds) { chrome } }

    # Same shape, more rows: a per-row query (N+1) would show up as growth.
    12.times { Factories.job_record(user: user, repository: repo, state: "implemented") }
    travel_to(t0 + 1.minute) { chrome } # first read after the inserts recomputes
    large = count_queries { travel_to(t0 + 1.minute + 10.seconds) { chrome } }

    # Cached folder counts and totals are skipped entirely; what remains is
    # the live chrome (volatile folders, setup status, panels).
    expect(small).to be < cold
    # Reserve 20 additional reads beyond 100 for fixed-cost dashboard metadata.
    expect(small).to be <= 120
    expect(large).to eq(small)
  end
end
