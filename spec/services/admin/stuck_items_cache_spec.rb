require "rails_helper"

RSpec.describe Admin::StuckItemsCache do
  before { allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new) }

  describe ".write" do
    it "skips writing unchanged snapshots while the cached value is fresh" do
      cached = described_class.write(items: [ { "kind" => "stuck" } ])

      snapshot = described_class.write(items: [ { "kind" => "stuck" } ], captured_at: 1.minute.from_now)

      expect(described_class.read).to eq(cached)
      expect(snapshot.captured_at).to eq(cached.captured_at)
    end

    it "forces writes for explicit refreshes" do
      described_class.write(items: [ { "kind" => "stuck" } ])
      refreshed_at = 1.minute.from_now.change(usec: 0)

      snapshot = described_class.write(
        items: [ { "kind" => "stuck" } ],
        captured_at: refreshed_at,
        force: true
      )

      expect(described_class.read).to eq(snapshot)
      expect(snapshot.captured_at).to eq(refreshed_at)
    end
  end

  describe ".clear!" do
    it "removes the cached stuck snapshot so the next read starts empty" do
      described_class.write(items: [ { "kind" => "stuck" } ], captured_at: Time.current, force: true)

      described_class.clear!

      expect(described_class.read.items).to eq([])
      expect(described_class.read.captured_at).to be_nil
    end
  end
end
