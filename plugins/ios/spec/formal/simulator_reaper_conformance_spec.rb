require "rails_helper"

# Interleaving conformance for SimulatorReaper.lean. Metadata recording lands
# after the reaper's initial session read but before its per-device re-check;
# the re-check must observe the claim and preserve that simulator.
RSpec.describe "iOS simulator reaper model conformance", :ci_only do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:session) do
    RuntimeSession.create!(repository: repository, workspace_ref: "/ws", provider_key: "ios_simulator",
      display_name: "iOS Simulator", state: "running", metadata: { "relay_worker_key" => "mac-2" })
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
        Ios::RuntimeSessionProvider.new.send(:record_metadata!, session,
          "relay_worker_key" => "mac-1", "simulator_udid" => "AAAA-1111")
        recorded << true
      end
    ])

    expect(result.shut_down).to contain_exactly("CCCC-3333")
    expect(calls).not_to include([ "xcrun", "simctl", "shutdown", "AAAA-1111" ])
  end

  it "serializes a recording that reaches the final re-check-to-shutdown boundary" do
    session # Create it in the example's owning transaction, not a writer thread.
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
    allow(RuntimeRelay).to receive(:with_worker_resource_lock) do |_worker_key, &block|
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
          Ios::RuntimeSessionProvider.new.send(:record_metadata!, session,
            "relay_worker_key" => "mac-1", "simulator_udid" => "AAAA-1111")
        ensure
          Thread.current[:recording_simulator_claim] = false
        end
        writer_finished << session.reload.metadata["simulator_udid"]
      end
    ])

    expect(result.shut_down).to eq([ "AAAA-1111" ])
    expect(writer_finished.pop).to eq("AAAA-1111")
  end
end
