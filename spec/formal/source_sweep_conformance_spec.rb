require "rails_helper"

# Interleaving conformance for SourceSweep. The sweep takes its worker-clock
# marker and reads the real live list before a starting session creates source;
# the final worker call is held until that source exists.
RSpec.describe "SourceSweep model conformance", :ci_only do
  self.use_transactional_tests = false

  it "does not delete a session that starts after the live-list read" do
    root = Dir.mktmpdir("source-sweep")
    marker_time = Time.utc(2030, 1, 1)
    store = RuntimeRelay::SourceStore.new(root: root, clock: -> { marker_time })
    restarted_store = RuntimeRelay::SourceStore.new(root: root, clock: -> { marker_time - 1.day })
    handler = RuntimeRelay::SourceHandler.new(store: store)
    restarted_handler = RuntimeRelay::SourceHandler.new(store: restarted_store)
    relay = RuntimeSourceHelpers::FakeWorkerRelay.new(->(*args) { handler.call(*args) })
    user = Factories.user
    repository = Factories.repository(user: user)
    started = Queue.new
    runtime_session = nil

    relay.before_call = lambda do |method, _params|
      next unless method == "sweep"

      @barrier.wait(:after_live_list_read)
      started.pop
      handler = restarted_handler
    end

    sweep = lambda do |barrier|
      @barrier = barrier
      RuntimeRelay::SourceDelivery.sweep!(worker_key: "mac-1", relay: relay)
    end
    start = lambda do |barrier|
      barrier.wait(:after_live_list_read)
      runtime_session = RuntimeSession.create!(
        repository: repository, workspace_ref: "runtime", provider_key: "ios_simulator",
        display_name: "iOS Simulator", state: "starting", metadata: { "relay_worker_key" => "mac-1" }
      )
      content = "source"
      restarted_store.put_part(runtime_session.id, sha256: Digest::SHA256.hexdigest(content), offset: 0,
        data: Base64.strict_encode64(content), final: true)
      # Force an mtime older than the marker to prove ordering does not depend
      # on a wall clock that may move backwards after the marker is captured.
      FileUtils.touch(Pathname.new(root).join(runtime_session.id.to_s), mtime: marker_time - 1.day)
      started << true
    end

    run_concurrent_writers([ sweep, start ], timeout: 90, barrier_timeout: 60, cleanup: lambda {
      RuntimeSession.where(id: runtime_session&.id).delete_all
      repository.destroy!
      complete_memory_offboarding!(user)
      FileUtils.rm_rf(root)
    }) do
      expect(runtime_session.reload.state).to eq("starting")
      expect(Pathname.new(root).join(runtime_session.id.to_s)).to exist
    end
  end
end
