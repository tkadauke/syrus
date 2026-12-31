require "rails_helper"

RSpec.describe App::DashboardChromeCache do
  let(:cache_store) { ActiveSupport::Cache::MemoryStore.new }

  before { allow(Rails).to receive(:cache).and_return(cache_store) }

  it "does not break model commits when the cache store is unavailable" do
    allow(Rails.cache).to receive(:write).and_raise(ActiveRecord::StatementInvalid, "cache schema is unavailable")
    warnings = []
    allow(Rails.logger).to receive(:warn).and_wrap_original do |original, *args, &block|
      warnings << args.first.to_s
      original.call(*args, &block)
    end

    [ -> { described_class.invalidate_all! }, -> { described_class.invalidate_user!(123) } ].each do |invalidate|
      warnings.clear
      expect { invalidate.call }.not_to raise_error
      expect(warnings).to include(match(/ActiveRecord::StatementInvalid/))
    end
  end

  it "isolates count revisions by repository and subject while sharing visibility revisions with chrome" do
    travel_to(Time.zone.at(1_800_000_000)) do
      user = Factories.user
      other_user = Factories.user

      initial = described_class.count_revision_for(user: user, repository_ids: [ 11 ], subject: "job")
      described_class.invalidate_counts!(11, subjects: %w[job workflow])

      expect(described_class.count_revision_for(user: user, repository_ids: [ 11 ], subject: "job")).not_to eq(initial)
      expect(described_class.count_revision_for(user: user, repository_ids: [ 11 ], subject: "workflow")).not_to eq(initial)
      expect(described_class.count_revision_for(user: user, repository_ids: [ 12 ], subject: "job")).to eq(initial)
      expect(described_class.count_revision_for(user: other_user, repository_ids: [ 11 ], subject: "job")[1]).to eq(
        described_class.count_revision_for(user: user, repository_ids: [ 11 ], subject: "job")[1]
      )

      other_before = described_class.count_revision_for(user: other_user, repository_ids: [ 11 ], subject: "job")
      described_class.invalidate_user!(user)

      expect(described_class.count_revision_for(user: user, repository_ids: [ 11 ], subject: "job")).not_to eq(other_before)
      expect(described_class.count_revision_for(user: other_user, repository_ids: [ 11 ], subject: "job")).to eq(other_before)
    end
  end

  it "coalesces count-revision writes to one per key per bucket" do
    writes = []
    allow(cache_store).to receive(:write).and_wrap_original do |method, key, *args, **options|
      writes << key
      method.call(key, *args, **options)
    end
    now = Time.zone.at(1_800_000_000)

    5.times { described_class.invalidate_counts!(11, subjects: %w[job], now: now) }
    described_class.invalidate_counts!(11, subjects: %w[job], now: now + described_class::COUNT_REVISION_GRANULARITY)

    expect(writes).to eq([ "dashboard_chrome:count_revision:repository:11:job" ] * 2)
  end

  describe "count revisions stamped by another process" do
    let(:now) { Time.zone.at(1_800_000_000) }
    let(:job_key) { "dashboard_chrome:count_revision:repository:11:job" }

    def record_writes(store = cache_store)
      [].tap do |writes|
        allow(store).to receive(:write).and_wrap_original do |method, key, *args, **options|
          writes << key
          method.call(key, *args, **options)
        end
      end
    end

    # Another process stamps the bucket; this process has stamped nothing.
    def stamp_from_another_process(at:)
      described_class.invalidate_counts!(11, subjects: %w[job], now: at)
      described_class.reset_coalescing!
    end

    it "does not rewrite the bucket another process already stamped" do
      stamp_from_another_process(at: now)
      writes = record_writes

      described_class.invalidate_counts!(11, subjects: %w[job workflow], now: now)

      expect(writes).to eq([ "dashboard_chrome:count_revision:repository:11:workflow" ])
    end

    it "stamps a new bucket over one another process stamped earlier" do
      stamp_from_another_process(at: now)
      later = now + described_class::COUNT_REVISION_GRANULARITY
      user = Factories.user

      expect { described_class.invalidate_counts!(11, subjects: %w[job], now: later) }
        .to change { described_class.count_revision_for(user: user, repository_ids: [ 11 ], subject: "job", now: later) }
    end

    it "asks the shared store, not the answer a request's local cache kept" do
      # A NullStore keeps nothing, as if the stamp had since been evicted; only
      # the request's local cache still remembers it.
      store = ActiveSupport::Cache::NullStore.new
      allow(Rails).to receive(:cache).and_return(store)
      writes = record_writes(store)

      store.with_local_cache do
        stamp_from_another_process(at: now)
        described_class.invalidate_counts!(11, subjects: %w[job], now: now)
      end

      expect(writes).to eq([ job_key ] * 2)
    end

    it "stamps the bucket when the stored revisions cannot be read" do
      allow(cache_store).to receive(:read_multi).and_raise(ActiveRecord::StatementInvalid, "cache schema is unavailable")
      warnings = []
      allow(Rails.logger).to receive(:warn).and_wrap_original do |original, *args, &block|
        warnings << args.first.to_s
        original.call(*args, &block)
      end

      expect { described_class.invalidate_counts!(11, subjects: %w[job], now: now) }
        .to change { cache_store.exist?(job_key) }.from(false).to(true)
      expect(warnings).to include(match(/ActiveRecord::StatementInvalid/))
    end
  end

  it "treats touches, entity revisions, and poll bookkeeping as count-irrelevant" do
    expect(described_class.count_relevant_change?(nil)).to be(false)
    expect(described_class.count_relevant_change?(Set["updated_at", "entity_revision", "pr_mergeable_checked_at", "pr_feedback_poll_selected_at"])).to be(false)
    expect(described_class.count_relevant_change?(Set["updated_at", "state"])).to be(true)
    expect(described_class.count_relevant_change?(:destroyed)).to be(true)
  end

  it "does not rotate the global revision for a no-op plugin record save" do
    record = PluginRecord.create!(name: "chrome-cache-noop")
    before = described_class.revision_for(Factories.user).first

    record.save!
    expect(described_class.revision_for(Factories.user).first).to eq(before)

    record.update!(enabled: !record.enabled?)
    expect(described_class.revision_for(Factories.user).first).not_to eq(before)
  end

  it "does not rewrite an unchanged plugin record on re-registration" do
    registry = Syrus::PluginRegistry.snapshot
    user = Factories.user
    provider = Class.new { include Syrus::Plugin::UiSlot }
    register = lambda do
      Syrus::PluginRegistry.register(name: "chrome-cache-reregister", version: "1.0.0",
        default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        display_name: "Chrome Cache", category: :tooling, nested: { key: :value }, provides: { ui_slot: provider })
    end
    register.call
    record = PluginRecord.find_by!(name: "chrome-cache-reregister")

    expect { travel(1.minute) { register.call } }
      .not_to change { [ record.reload.updated_at, described_class.revision_for(user).first ] }
  ensure
    Syrus::PluginRegistry.restore(registry)
  end
end
