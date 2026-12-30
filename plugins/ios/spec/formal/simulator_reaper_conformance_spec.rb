require "rails_helper"
require_relative "../support/runtime_records"
require_relative "../simulator/fakes"

# Interleaving conformance for SimulatorReaper.lean. Metadata recording lands
# after the reaper's initial session read but before its per-device re-check;
# the re-check must observe the claim and preserve that simulator.
RSpec.describe "iOS simulator reaper model conformance", :ci_only do
  include IosRuntimeRecords

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  around do |example|
    Dir.mktmpdir do |dir|
      @workspace = File.join(dir, "source")
      @worker_root = File.join(dir, "worker")
      system("git", "init", "-q", @workspace, exception: true)
      example.run
    end
  end

  before do
    driver = IosSimulatorFakes::FakeDriver.new(devices: [ IosSimulatorFakes.device("AAAA-1111", state: "Booted") ])
    handler = Ios::Simulator::RelayHandler.new(driver: driver, runner: IosSimulatorFakes::FakeRunner.new,
      thread_factory: IosSimulatorFakes::INLINE_THREADS)
    source = RuntimeRelay::SourceHandler.new(store: RuntimeRelay::SourceStore.new(root: @worker_root))
    relay = IosSimulatorFakes::FakeRelay.new(handler, source_handler: source)
    allow(RuntimeRelay).to receive(:for_worker).and_call_original
    allow(RuntimeRelay).to receive(:for_worker).with("mac-1").and_return(relay)
  end

  # The session already owns a different device when the reaper lists devices.
  let!(:session) { ios_session(workspace_ref: @workspace, metadata: { "simulator_udid" => "BBBB-2222" }) }

  def claim_device
    Ios::RuntimeSessionProvider.new.start_session(@workspace, runtime_session: session, udid: "AAAA-1111")
  end

  let(:booted_json) do
    JSON.generate("devices" => { "ios" => [
      { "udid" => "AAAA-1111", "state" => "Booted" },
      { "udid" => "CCCC-3333", "state" => "Booted" }
    ] })
  end

  it "preserves a device recorded at the final re-check boundary" do
    calls = []
    listed = Queue.new
    recorded = Queue.new
    result = nil
    shell = lambda do |argv|
      calls << argv
      if argv.include?("list")
        listed << true
        recorded.pop
        [ true, booted_json ]
      else
        [ true, "" ]
      end
    end

    run_concurrent_writers([
      lambda do |barrier|
        barrier.wait(:start)
        result = IosSimulatorReaper.call(hostname: "mac-host", now: Time.current, shell: shell, worker_key: "mac-1")
      end,
      lambda do |barrier|
        barrier.wait(:start)
        listed.pop
        claim_device
        recorded << true
      end
    ], timeout: 60, barrier_timeout: 60)

    expect(result.shut_down).to contain_exactly("CCCC-3333")
    expect(calls).not_to include([ "xcrun", "simctl", "shutdown", "AAAA-1111" ])
  end

  it "serializes a recording that reaches the final re-check-to-shutdown boundary" do
    lock = Mutex.new
    shutting_down = Queue.new
    writer_waiting = Queue.new
    writer_finished = Queue.new
    result = nil
    shell = lambda do |argv|
      if argv.include?("list")
        [ true, JSON.generate("devices" => { "ios" => [ { "udid" => "AAAA-1111", "state" => "Booted" } ] }) ]
      else
        shutting_down << true
        writer_waiting.pop
        expect(writer_finished.empty?).to be(true)
        [ true, "" ]
      end
    end
    # SQLite has no row locks. Model the worker lock with a mutex so the
    # recording thread can signal contention before shutdown completes.
    allow(RuntimeRelay).to receive(:with_worker_resource_lock).and_call_original
    allow(RuntimeRelay).to receive(:with_worker_resource_lock).with("mac-1") do |_worker_key, &block|
      writer_waiting << true if Thread.current[:recording_simulator_claim]
      lock.synchronize(&block)
    end

    run_concurrent_writers([
      lambda do |barrier|
        barrier.wait(:start)
        result = IosSimulatorReaper.call(hostname: "mac-host", now: Time.current, shell: shell, worker_key: "mac-1")
      end,
      lambda do |barrier|
        barrier.wait(:start)
        shutting_down.pop
        Thread.current[:recording_simulator_claim] = true
        begin
          claim_device
        ensure
          Thread.current[:recording_simulator_claim] = false
        end
        writer_finished << session.reload.metadata["simulator_udid"]
      end
    ], timeout: 60, barrier_timeout: 60)

    expect(result.shut_down).to eq([ "AAAA-1111" ])
    expect(writer_finished.pop).to eq("AAAA-1111")
  end
end
