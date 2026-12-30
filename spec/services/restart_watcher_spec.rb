require "rails_helper"

RSpec.describe RestartWatcher do
  after { described_class.reset_for_tests! }

  describe ".tick" do
    before do
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
      allow(Process).to receive(:kill)
      allow(described_class).to receive(:sleep)
    end

    it "kills the process when the cache holds a timestamp newer than started_at" do
      Rails.cache.write("syrus:restart_local", described_class.started_at + 1)

      expect(described_class.tick).to be(true)

      expect(Process).to have_received(:kill).with("TERM", Process.pid)
    end

    it "does not kill the process when the cache is nil" do
      expect(described_class.tick).to be(false)
      expect(Process).not_to have_received(:kill)
    end

    it "does not kill the process when the cached timestamp predates started_at" do
      Rails.cache.write("syrus:restart_local", described_class.started_at - 10)
      expect(described_class.tick).to be(false)
      expect(Process).not_to have_received(:kill)
    end

    it "logs a warning and does not raise when Rails.cache.read fails" do
      allow(Rails.cache).to receive(:read).and_raise(StandardError, "cache unavailable")
      allow(Rails.logger).to receive(:warn).and_call_original

      expect(described_class.tick).to be(false)
      expect(Process).not_to have_received(:kill)
      expect(Rails.logger).to have_received(:warn).with(a_string_including("cache unavailable"))
    end

    it "scopes the cache key to the current role" do
      allow(SyrusVersion).to receive(:role).and_return("worker")
      Rails.cache.write("syrus:restart_local", described_class.started_at + 1)
      expect(described_class.tick).to be(false)
      Rails.cache.write("syrus:restart_worker", described_class.started_at + 1)
      expect(described_class.tick).to be(true)
      expect(Process).to have_received(:kill).with("TERM", Process.pid).once
    end
  end

  describe ".ensure_running" do
    it "is a no-op in the test environment" do
      expect { described_class.ensure_running }.not_to raise_error
    end
  end
end
