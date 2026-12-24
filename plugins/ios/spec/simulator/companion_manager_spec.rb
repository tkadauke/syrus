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
