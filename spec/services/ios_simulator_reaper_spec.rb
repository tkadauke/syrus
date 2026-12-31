require "rails_helper"

# Regression: a simulator booted by `xcodebuild test` on a Mac worker stayed up
# for as long as the worker ran -- one device was ~300 processes and ~37 GB on
# the host, 19 hours after its Run finished.
RSpec.describe IosSimulatorReaper do
  let(:host) { "mac-mini-a" }
  let(:now) { Time.current }
  let(:calls) { [] }
  let(:booted_json) do
    JSON.generate("devices" => {
      "com.apple.CoreSimulator.SimRuntime.iOS-27-0" => [
        { "udid" => "AAAA-1111", "name" => "iPhone 17", "state" => "Booted" },
        { "udid" => "BBBB-2222", "name" => "iPhone 17 Pro", "state" => "Shutdown" }
      ],
      "com.apple.CoreSimulator.SimRuntime.watchOS-27-0" => [
        { "udid" => "CCCC-3333", "name" => "Apple Watch", "state" => "Booted" }
      ]
    })
  end
  let(:shell) do
    lambda do |argv|
      calls << argv
      argv.include?("list") ? [ true, booted_json ] : [ true, "" ]
    end
  end

  def process(kind:, finished_at:, hostname: host)
    SpawnedProcess.create!(kind: kind, command: "#{kind} command", hostname: hostname,
      started_at: (finished_at || now) - 5.minutes, finished_at: finished_at)
  end

  def reap = described_class.call(hostname: host, now: now, shell: shell)

  it "shuts down every booted simulator once the host has been idle for the idle window" do
    process(kind: "grader", finished_at: now - described_class::IDLE_AFTER - 1.minute)

    result = reap

    expect(result.status).to eq("reaped")
    expect(result.shut_down).to contain_exactly("AAAA-1111", "CCCC-3333")
    expect(calls).to include([ "xcrun", "simctl", "shutdown", "AAAA-1111" ], [ "xcrun", "simctl", "shutdown", "CCCC-3333" ])
    expect(calls).not_to include([ "xcrun", "simctl", "shutdown", "BBBB-2222" ])
  end

  # Runs on a host share the worker account's devices: shutting one down
  # while any work runs could kill another Run's tests.
  it "leaves simulators alone while any work runs on the host" do
    process(kind: "grader", finished_at: nil)

    expect(reap.status).to eq("busy")
    expect(calls).to be_empty
  end

  it "waits out the idle window after the last work finished" do
    process(kind: "agent", finished_at: now - 2.minutes)

    expect(reap.status).to eq("busy")
    expect(calls).to be_empty
  end

  it "does not count the worker's own probes, or work on other hosts, as work" do
    process(kind: "runtime_probe", finished_at: nil)
    process(kind: "diagnostic", finished_at: now - 1.minute)
    process(kind: "grader", finished_at: nil, hostname: "linux-worker")

    expect(reap.status).to eq("reaped")
  end

  # Regression: the Mac worker samples disk usage with `df` every minute, as a
  # `filesystem` process. Counting those as work kept the host permanently
  # busy, and a booted simulator stayed up for hours after the last grader.
  it "reaps a host whose only recent processes are periodic housekeeping samples" do
    process(kind: "grader", finished_at: now - described_class::IDLE_AFTER - 1.minute)
    process(kind: "filesystem", finished_at: nil)
    process(kind: "filesystem", finished_at: now - 1.minute)
    process(kind: "git", finished_at: now - 30.seconds)

    result = reap

    expect(result.status).to eq("reaped")
    expect(result.shut_down).to contain_exactly("AAAA-1111", "CCCC-3333")
  end

  it "keeps the host busy for a live grader or agent even beside housekeeping samples" do
    process(kind: "filesystem", finished_at: nil)
    process(kind: "agent", finished_at: nil)

    expect(reap.status).to eq("busy")
    expect(calls).to be_empty
  end

  # A new SpawnedProcess kind must be classified deliberately: left out of
  # WORK_KINDS by default, it could let the reaper kill a simulator a Run uses.
  it "classifies every SpawnedProcess kind as either work or housekeeping" do
    expect(described_class::WORK_KINDS & described_class::HOUSEKEEPING_KINDS).to be_empty
    expect(described_class::WORK_KINDS + described_class::HOUSEKEEPING_KINDS)
      .to match_array(SpawnedProcess::KINDS)
  end

  it "stops shutting down as soon as work starts on the host" do
    calls_before_work = 0
    work_starting = lambda do |argv|
      calls << argv
      next [ true, booted_json ] if argv.include?("list")

      calls_before_work += 1
      process(kind: "grader", finished_at: nil)
      [ true, "" ]
    end

    result = described_class.call(hostname: host, now: now, shell: work_starting)

    expect(result.shut_down.size).to eq(1)
    expect(calls_before_work).to eq(1)
  end

  it "does nothing when no simulator is booted or simctl cannot list them" do
    expect(described_class.call(hostname: host, now: now, shell: ->(_argv) { [ true, '{"devices":{}}' ] }).status).to eq("idle")
    expect(described_class.call(hostname: host, now: now, shell: ->(_argv) { [ false, "" ] }).status).to eq("idle")
  end

  describe "simulators owned by an active runtime session" do
    let_it_be(:user) { Factories.user }
    let_it_be(:repository) { Factories.repository(user: user) }

    def runtime_session(state: "running", metadata: {}, provider_key: "ios_simulator")
      RuntimeSession.create!(repository: repository, workspace_ref: "/ws", provider_key: provider_key,
        display_name: "iOS Simulator", state: state, metadata: metadata)
    end

    def reap_on(worker_key = "mac-1") = described_class.call(hostname: host, now: now, shell: shell, worker_key: worker_key)

    before { process(kind: "grader", finished_at: now - described_class::IDLE_AFTER - 1.minute) }

    it "does not shut down a session's simulator even though the host has been idle" do
      runtime_session(metadata: { "relay_worker_key" => "mac-1", "simulator_udid" => "AAAA-1111" })

      result = reap_on

      expect(result.shut_down).to contain_exactly("CCCC-3333")
      expect(calls).not_to include([ "xcrun", "simctl", "shutdown", "AAAA-1111" ])
    end

    it "reports idle, not reaped, when the session's device is the only booted iOS simulator" do
      runtime_session(metadata: { "relay_worker_key" => "mac-1", "simulator_udid" => "AAAA-1111" })
      only_ios = JSON.generate("devices" => { "ios" => [ { "udid" => "AAAA-1111", "state" => "Booted" } ] })

      result = described_class.call(hostname: host, now: now, shell: ->(_argv) { [ true, only_ios ] }, worker_key: "mac-1")

      expect(result.status).to eq("idle")
      expect(result.shut_down).to be_empty
    end

    it "reaps the device once the session has stopped" do
      runtime_session(state: "stopped", metadata: { "relay_worker_key" => "mac-1", "simulator_udid" => "AAAA-1111" })

      expect(reap_on.shut_down).to contain_exactly("AAAA-1111", "CCCC-3333")
    end

    it "ignores sessions on another worker and sessions of other providers" do
      runtime_session(metadata: { "relay_worker_key" => "mac-2", "simulator_udid" => "AAAA-1111" })
      runtime_session(provider_key: "browser", metadata: { "simulator_udid" => "CCCC-3333" })

      expect(reap_on.shut_down).to contain_exactly("AAAA-1111", "CCCC-3333")
    end

    it "does not let an unassigned session block every worker" do
      runtime_session(state: "starting")

      expect(reap_on.shut_down).to contain_exactly("AAAA-1111", "CCCC-3333")
    end

    it "reaps nothing while a session on this worker is still choosing its device" do
      runtime_session(state: "starting", metadata: { "relay_worker_key" => "mac-1" })

      result = reap_on

      expect(result.status).to eq("busy")
      expect(calls).to be_empty
    end

    it "re-checks for a session claiming a device between shutdowns" do
      claiming = lambda do |argv|
        calls << argv
        next [ true, booted_json ] if argv.include?("list")

        runtime_session(metadata: { "relay_worker_key" => "mac-1", "simulator_udid" => "CCCC-3333" })
        [ true, "" ]
      end

      result = described_class.call(hostname: host, now: now, shell: claiming, worker_key: "mac-1")

      expect(result.shut_down).to eq([ "AAAA-1111" ])
      expect(calls).not_to include([ "xcrun", "simctl", "shutdown", "CCCC-3333" ])
    end
  end
end
