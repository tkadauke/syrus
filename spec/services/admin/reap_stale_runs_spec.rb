require "rails_helper"

RSpec.describe Admin::ReapStaleRuns do
  before(:all) { ensure_solid_queue_test_tables! }
  after(:all) { drop_solid_queue_test_tables! }

  before do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    Admin::StuckItemsCache.write(items: [ { "kind" => "stale_run" } ])
  end

  describe ".call" do
    it "always executes the unified reconciler inline with repairs, through the concurrency-guarded entry point" do
      result = WorkEngine::Reconciler::Result.new(
        "spec",
        Time.current,
        nil,
        [ :stale_run ],
        [],
        [ :reaped ]
      )
      allow(WorkEngine::Reconciler).to receive(:call_locked!).and_call_original
      allow(WorkEngine::Reconciler).to receive(:call_locked!)
        .with(hash_including(source: "test-source", execute_repairs: true))
        .and_return(result)

      outcome = described_class.call(source: "test-source")

      expect(outcome.message).to eq("WorkEngine reconciler ran inline.")
      expect(outcome.issues_count).to eq(1)
      expect(outcome.repairs_count).to eq(1)
    end

    it "clears the admin stuck snapshot after a reconciliation run" do
      result = WorkEngine::Reconciler::Result.new(
        "spec",
        Time.current,
        nil,
        [],
        [],
        []
      )
      allow(WorkEngine::Reconciler).to receive(:call_locked!).and_return(result)

      described_class.call(source: "test-source")

      expect(Admin::StuckItemsCache.read.captured_at).to be_nil
    end

    it "reports a skip instead of running when a concurrent reconciliation already holds the lock" do
      allow(SolidQueue::Semaphore).to receive(:wait).and_return(nil)

      outcome = described_class.call(source: "test-source")

      expect(outcome.message).to match(/concurrent reconciliation/i)
      expect(outcome.issues_count).to eq(0)
      expect(outcome.repairs_count).to eq(0)
      expect(Admin::StuckItemsCache.read.items).to eq([ { "kind" => "stale_run" } ])
    end

    it "does not consult any feature flag" do
      result = WorkEngine::Reconciler::Result.new(
        "spec", Time.current,
        nil,
        [], [], []
      )
      allow(WorkEngine::Reconciler).to receive(:call_locked!).and_return(result)

      expect(Feature).not_to receive(:enabled?)
      expect(Feature).not_to receive(:find_by)

      described_class.call(source: "test-source")
    end
  end
end
