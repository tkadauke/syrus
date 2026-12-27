require "rails_helper"

RSpec.describe "runtime relay call liveness" do
  FixtureClock = Struct.new(:origin, :elapsed) do
    def now = origin + elapsed
    def advance(seconds) = self.elapsed += seconds
    def elapsed_ms = (elapsed * 1000).round
  end

  let(:worker_key) { "relay-liveness-worker" }
  let(:clock) { FixtureClock.new(Time.utc(2026, 1, 1), 0.0) }
  let(:relay) { RuntimeRelay::WorkerRelay.new(worker_key) }

  before do
    allow(Time).to receive(:current) { clock.now }
    allow(RuntimeRelay::Hub).to receive(:wake)
  end

  def connected_daemon
    RuntimeRelayDaemon.create!(worker_key:, connection_id: "fixture-connection",
      connected_at: clock.now, last_seen_at: clock.now)
  end

  def disconnected_daemon
    RuntimeRelayDaemon.create!(worker_key:, connected_at: clock.now,
      last_seen_at: clock.now, disconnected_at: clock.now)
  end

  JSON.parse(Rails.root.join("spec/fixtures/formal/runtime_relay_call_liveness.json").read).each do |fixture|
    it fixture.fetch("name") do
      case fixture.fetch("liveness")
      when "live" then connected_daemon
      when "disconnected" then disconnected_daemon
      end

      terminal_at = fixture["terminal_at_ms"]
      disconnect_at = fixture["disconnect_at_ms"]
      allow(relay).to receive(:sleep) do |seconds|
        clock.advance(seconds)
        if disconnect_at && clock.elapsed_ms >= disconnect_at
          RuntimeRelayDaemon.where(worker_key:).update_all(connection_id: nil, disconnected_at: clock.now)
        end
        if terminal_at && clock.elapsed_ms >= terminal_at
          RuntimeRelayCall.where(worker_key:, state: %w[pending dispatched]).update_all(
            state: "completed", result: { "value" => "fixture-result" }, completed_at: clock.now
          )
        end
      end

      outcome = begin
        relay.call("fixture", "call", deadline: fixture.fetch("deadline_ms") / 1000.0)
      rescue RuntimeRelay::Error => e
        e.class.name
      end

      expect(outcome).to eq(fixture.fetch("outcome") == "result" ? "fixture-result" : fixture.fetch("outcome"))
      expect(clock.elapsed_ms).to be <= fixture.fetch("returned_by_ms")
    end
  end
end
