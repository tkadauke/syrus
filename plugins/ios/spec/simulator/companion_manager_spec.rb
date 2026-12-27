require "rails_helper"

RSpec.describe Ios::Simulator::CompanionManager do
  let(:spawned) { [] }
  let(:killed) { [] }
  let(:alive) { Hash.new(true) }
  let(:health) { { value: true } }
  let(:manager) do
    described_class.new(
      companion_path: "/fake/idb_companion",
      spawner: ->(argv) { spawned << argv; 100 + spawned.length },
      killer: ->(pid) { killed << pid },
      liveness: ->(pid) { alive[pid] },
      health_check: ->(_host, _port) { health[:value] },
      port_allocator: -> { 9000 + spawned.length },
      sleeper: ->(_seconds) { },
      start_timeout: 1
    )
  end

  it "starts one companion per device and reuses a healthy one" do
    expect(manager.ensure_running("U1")).to eq("localhost:9000")
    expect(manager.ensure_running("U1")).to eq("localhost:9000")
    expect(manager.ensure_running("U2")).to eq("localhost:9001")

    expect(spawned).to eq([
      %w[/fake/idb_companion --udid U1 --grpc-port 9000],
      %w[/fake/idb_companion --udid U2 --grpc-port 9001]
    ])
  end

  it "does not block another device while one companion starts slowly", :ci_only do
    slow_check_started = Queue.new
    release_slow_check = Queue.new
    fast_finished = Queue.new
    concurrent = described_class.new(
      spawner: ->(argv) { argv.include?("U1") ? 101 : 102 },
      killer: ->(_pid) { },
      liveness: ->(_pid) { true },
      health_check: lambda { |_host, port|
        if port == 9001
          slow_check_started << true
          release_slow_check.pop
        end
        true
      },
      port_allocator: (ports = [ 9001, 9002 ]; -> { ports.shift }),
      sleeper: ->(_seconds) { },
      start_timeout: 1
    )

    callers = [
      ->(barrier) do
        barrier.wait(:start)
        concurrent.ensure_running("U1")
      end,
      ->(barrier) do
        barrier.wait(:start)
        slow_check_started.pop
        concurrent.ensure_running("U2")
        fast_finished << true
        release_slow_check << true
      end
    ]

    run_concurrent_writers(callers, timeout: 2, checkout_connections: false)
    expect(fast_finished.pop(timeout: 1)).to be(true)
  ensure
    release_slow_check << true if release_slow_check&.empty?
  end

  it "serializes concurrent starts for the same device" do
    health_check_started = Queue.new
    release_health_check = Queue.new
    spawn_count = 0
    concurrent = described_class.new(
      spawner: ->(_argv) { spawn_count += 1; 101 },
      killer: ->(_pid) { },
      liveness: ->(_pid) { true },
      health_check: lambda { |_host, _port|
        health_check_started << true
        release_health_check.pop
        true
      },
      port_allocator: -> { 9001 },
      sleeper: ->(_seconds) { },
      start_timeout: 1
    )

    first = Thread.new { concurrent.ensure_running("U1") }
    health_check_started.pop
    second = Thread.new { concurrent.ensure_running("U1") }
    release_health_check << true
    expect(first.value).to eq("localhost:9001")
    health_check_started.pop
    release_health_check << true

    expect(second.value).to eq("localhost:9001")
    expect(spawn_count).to eq(1)
  ensure
    release_health_check << true if release_health_check&.empty?
    first&.join
    second&.join
  end

  it "restarts a companion whose health check fails" do
    manager.ensure_running("U1")
    health[:value] = false
    expect(manager).not_to be_healthy("U1")

    # The old process is killed, then a new one is started (and must pass).
    health[:value] = true
    allow(manager).to receive(:healthy?).and_call_original
    flaky = described_class.new(
      spawner: ->(argv) { spawned << argv; 200 + spawned.length }, killer: ->(pid) { killed << pid },
      liveness: ->(_pid) { true }, port_allocator: -> { 9100 + spawned.length }, sleeper: ->(_s) { },
      health_check: (checks = 0; ->(_h, _p) { (checks += 1) != 2 })
    )
    flaky.ensure_running("U9")
    flaky.ensure_running("U9")

    expect(killed.length).to eq(1)
    expect(spawned.count { |argv| argv.include?("U9") }).to eq(2)
  end

  it "raises CompanionNotRunning when the process dies during startup" do
    alive[101] = false
    health[:value] = false

    expect { manager.ensure_running("U1") }.to raise_error(Ios::Simulator::CompanionNotRunning)
    expect(manager.running?("U1")).to be(false)
    expect(killed).to eq([ 101 ])
  end

  it "kills and forgets a spawned companion when its health probe fails" do
    failed_probe = described_class.new(
      spawner: ->(_argv) { 501 }, killer: ->(pid) { killed << pid },
      liveness: ->(_pid) { true }, health_check: ->(_host, _port) { raise IOError, "probe failed" },
      port_allocator: -> { 9501 }
    )

    expect { failed_probe.ensure_running("U5") }.to raise_error(IOError, "probe failed")
    expect(failed_probe.running?("U5")).to be(false)
    expect(killed).to eq([ 501 ])
  end

  it "stops the process and raises a timeout when it never becomes healthy" do
    health[:value] = false

    expect { manager.ensure_running("U1") }.to raise_error(Ios::Simulator::CommandTimeout)
    expect(killed).to eq([ 101 ])
  end

  it "reports a missing binary as ToolMissing" do
    missing = described_class.new(spawner: ->(_argv) { raise Errno::ENOENT }, port_allocator: -> { 1 })

    expect { missing.ensure_running("U1") }.to raise_error(Ios::Simulator::ToolMissing)
  end

  it "stops one or all companions" do
    manager.ensure_running("U1")
    manager.ensure_running("U2")
    manager.stop("U1")
    expect(killed).to eq([ 101 ])
    manager.stop_all
    expect(killed).to eq([ 101, 102 ])
    expect(manager.running?("U2")).to be(false)
  end
end
