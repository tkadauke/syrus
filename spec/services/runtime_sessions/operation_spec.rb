require "rails_helper"

RSpec.describe RuntimeSessions::Operation do
  let_it_be(:repository) { Factories.repository }
  let_it_be(:owner) { Factories.user }

  before { register_stub_runtime_provider! }
  after { Syrus::PluginRegistry.reset! }

  def session(state: "starting")
    RuntimeSession.create!(repository:, workspace_ref: "workspace", provider_key: "stub", display_name: "Runtime", state:)
  end

  def lease_for(runtime_session)
    RuntimeControlLease.acquire!(runtime_session:, owner: "agent", owner_ref: "agent:1", mode: "lifecycle")
  end

  def seed_operation(runtime_session, lease: nil, started: Time.current, deadline: 5.minutes, heartbeat: started, state: "active")
    operation = {
      "id" => SecureRandom.uuid, "kind" => "startup", "state" => state,
      "started_at" => started.iso8601, "deadline_at" => (started + deadline).iso8601,
      "heartbeat_at" => heartbeat.iso8601, "success_state" => "running", "lease_id" => lease&.id
    }.compact
    runtime_session.update!(metadata: runtime_session.metadata.merge("runtime_operation" => operation))
    operation
  end

  def probe_returns(value)
    allow(RuntimeSessions::LivenessReconciler).to receive(:probe).and_return(value)
  end

  describe ".classify" do
    let(:now) { Time.zone.parse("2026-01-01 12:00:00") }

    around { |example| travel_to(now) { example.run } }

    def op(deadline_in:, heartbeat_age:)
      { "state" => "active", "deadline_at" => (now + deadline_in).iso8601, "heartbeat_at" => (now - heartbeat_age).iso8601 }
    end

    it "treats a fresh heartbeat as live and owned, before and after the deadline" do
      expect(described_class.classify(op(deadline_in: 10.seconds, heartbeat_age: 1.second))).to eq(:live_owned)
      expect(described_class.classify(op(deadline_in: -10.seconds, heartbeat_age: 1.second))).to eq(:live_owned)
    end

    it "treats a stale heartbeat inside the deadline as live but uncertain" do
      expect(described_class.classify(op(deadline_in: 10.seconds, heartbeat_age: 1.minute))).to eq(:live_uncertain)
    end

    it "uses an inclusive deadline boundary and an inclusive stale-heartbeat boundary" do
      stale = described_class::HEARTBEAT_STALE_AFTER
      expect(described_class.classify(op(deadline_in: 1.second, heartbeat_age: stale))).to eq(:live_uncertain)
      expect(described_class.classify(op(deadline_in: 0.seconds, heartbeat_age: stale))).to eq(:expired)
      expect(described_class.classify(op(deadline_in: 0.seconds, heartbeat_age: stale - 1.second))).to eq(:live_owned)
      expect(described_class.classify(op(deadline_in: -1.second, heartbeat_age: stale))).to eq(:expired)
    end

    it "classifies non-active operations as inactive" do
      expect(described_class.classify(nil)).to eq(:inactive)
      expect(described_class.classify("state" => "completed")).to eq(:inactive)
    end
  end

  describe ".reconcile_expired!" do
    let(:runtime_session) { session }

    it "leaves an operation within its deadline fenced even when its heartbeat is stale" do
      lease = lease_for(runtime_session)
      seed_operation(runtime_session, lease:, started: 1.minute.ago, deadline: 5.minutes, heartbeat: 1.minute.ago)
      expect(RuntimeSessions::LivenessReconciler).not_to receive(:probe)

      result = described_class.reconcile_expired!(runtime_session)

      expect(result).to include("state" => "active")
      expect(runtime_session.reload.state).to eq("starting")
      expect(lease.reload.state).to eq("active")
    end

    it "does not abandon an expired operation whose heartbeat is still being renewed" do
      lease = lease_for(runtime_session)
      seed_operation(runtime_session, lease:, started: 10.minutes.ago, deadline: 5.minutes, heartbeat: 1.second.ago)

      expect(described_class.reconcile_expired!(runtime_session)).to include("state" => "active")
      expect(lease.reload.state).to eq("active")
    end

    it "keeps the fence after expiry when the provider is live or the probe is transiently inconclusive" do
      lease = lease_for(runtime_session)
      seed_operation(runtime_session, lease:, started: 6.minutes.ago, deadline: 5.minutes, heartbeat: 6.minutes.ago)

      %i[live inconclusive].each do |outcome|
        probe_returns(outcome)
        expect(described_class.reconcile_expired!(runtime_session)).to include("state" => "active")
      end
      expect(runtime_session.reload.state).to eq("starting")
      expect(lease.reload.state).to eq("active")
    end

    it "abandons once the provider is conclusively gone, even before the grace elapses" do
      lease = lease_for(runtime_session)
      seed_operation(runtime_session, lease:, started: 6.minutes.ago, deadline: 5.minutes, heartbeat: 6.minutes.ago)
      probe_returns(:dead)

      result = described_class.reconcile_expired!(runtime_session)

      expect(result).to include("state" => "timed_out", "outcome" => "provider_gone")
      expect(runtime_session.reload).to have_attributes(state: "failed")
      expect(runtime_session.last_error).to include("lost its provider resource")
      expect(lease.reload.state).to eq("released")
    end

    it "treats the expired deadline plus grace as durable terminal evidence" do
      lease = lease_for(runtime_session)
      started = 5.minutes.ago - described_class::EXPIRY_GRACE - 1.second
      seed_operation(runtime_session, lease:, started:, deadline: 5.minutes, heartbeat: started)
      probe_returns(:inconclusive)

      result = described_class.reconcile_expired!(runtime_session)

      expect(result).to include("state" => "timed_out", "outcome" => "provider_deadline_exceeded")
      expect(runtime_session.reload.state).to eq("failed")
      expect(lease.reload.state).to eq("released")
    end

    it "has a single winner when reconcilers race, and a heartbeat that lands first wins" do
      started = 6.minutes.ago
      seed_operation(runtime_session, started:, deadline: 5.minutes, heartbeat: started)
      probe_returns(:dead)
      stale_copy = RuntimeSession.find(runtime_session.id)

      first = described_class.reconcile_expired!(runtime_session)
      second = described_class.reconcile_expired!(stale_copy)

      expect(first).to include("outcome" => "provider_gone")
      expect(second).to eq(first)
      expect(runtime_session.reload.runtime_operation_logs.count { |entry| entry["message"].include?("lost its provider") }).to eq(1)

      other = session
      seed_operation(other, started:, deadline: 5.minutes, heartbeat: started)
      stale_view = RuntimeSession.find(other.id)
      allow(RuntimeSessions::LivenessReconciler).to receive(:probe) do
        op = other.reload.metadata.fetch("runtime_operation")
        other.update!(metadata: other.metadata.merge("runtime_operation" => op.merge("heartbeat_at" => Time.current.iso8601)))
        :dead
      end

      expect(described_class.reconcile_expired!(stale_view)).to include("state" => "active")
      expect(other.reload.state).to eq("starting")
    end

    it "never rewrites an operator-stopped session" do
      stopped = session(state: "stopped")
      started = 6.minutes.ago
      seed_operation(stopped, started:, deadline: 5.minutes, heartbeat: started)
      probe_returns(:dead)

      described_class.reconcile_expired!(stopped)

      expect(stopped.reload.state).to eq("stopped")
    end
  end

  describe "#call" do
    # A kill could land inside the heartbeat's row-lock transaction and leave
    # the connection it shares with other threads mid-transaction.
    it "stops the heartbeat by signalling it, never by killing it" do
      stub_const("#{described_class}::HEARTBEAT_INTERVAL", 0.01.seconds)
      expect_any_instance_of(Thread).not_to receive(:kill)

      runtime_session = session
      result = described_class.new(session: runtime_session, kind: :startup).call do
        initial = described_class.current(runtime_session.reload).fetch("heartbeat_at")
        Timeout.timeout(60, nil, "operation heartbeat never advanced") do
          sleep 0.01 until described_class.current(runtime_session.reload).fetch("heartbeat_at") != initial
        end
      end

      expect(result).to be_succeeded
      expect(described_class.background_threads).to be_empty
    end

    it "lists the threads of a timed-out call until the provider finishes" do
      stub_const("#{described_class}::HEARTBEAT_INTERVAL", 0.01.seconds)
      release = Queue.new
      result = described_class.new(session: session, kind: :startup, timeout: 0.01.seconds).call { release.pop }
      expect(result).to be_timed_out

      threads = described_class.background_threads
      expect(threads.size).to be >= 2

      release << true
      threads.each { |thread| expect(thread.join(60)).to be(thread) }
      expect(described_class.background_threads).to be_empty
    ensure
      release << true if release
    end

    it "keeps the lease and fence after the caller times out and releases only on completion" do
      lease = lease_for(runtime_session = session)
      release = Queue.new
      operation = described_class.new(session: runtime_session, kind: :startup, lease:, active_state: "starting", timeout: 0.01)

      result = operation.call { release.pop; { pid: 1 } }

      expect(result).to be_timed_out
      expect(lease.reload.state).to eq("active")
      expect(runtime_session.reload.state).to eq("starting")
      expect(described_class.current(runtime_session)).to include("state" => "active", "outcome" => "provider_still_running")

      release << true
      Timeout.timeout(60) { sleep 0.01 until lease.reload.state == "released" }
      expect(runtime_session.reload).to have_attributes(state: "running")
      expect(described_class.current(runtime_session)).to include("state" => "completed", "outcome" => "late_succeeded")
    end

    it "serves repeated polling without disturbing the live operation" do
      lease = lease_for(runtime_session = session)
      release = Queue.new
      described_class.new(session: runtime_session, kind: :startup, lease:, active_state: "starting", timeout: 0.01)
        .call { release.pop; {} }
      before = described_class.current(runtime_session.reload)

      3.times { described_class.reconcile_expired!(runtime_session.reload) }

      expect(described_class.current(runtime_session.reload)).to eq(before)
      expect(lease.reload.state).to eq("active")
      release << true
      Timeout.timeout(60) { sleep 0.01 until lease.reload.state == "released" }
    end

    it "rejects a concurrent start with a single winner" do
      runtime_session = session
      release = Queue.new
      first = described_class.new(session: runtime_session, kind: :startup, active_state: "starting", timeout: 0.01)
      first.call { release.pop; {} }

      second = described_class.new(session: RuntimeSession.find(runtime_session.id), kind: :startup, active_state: "starting")
      expect { second.call { {} } }.to raise_error(described_class::AlreadyActive)

      release << true
      Timeout.timeout(60) { sleep 0.01 until described_class.current(runtime_session.reload)["state"] == "completed" }
    end

    it "still records the provider result and releases the lease when the caller is cancelled" do
      lease = lease_for(runtime_session = session)
      release = Queue.new
      operation = described_class.new(session: runtime_session, kind: :startup, lease:, active_state: "starting", timeout: 5)
      caller = Thread.new do
        Thread.current.report_on_exception = false
        ActiveRecord::Base.connection_pool.with_connection do
          operation.call { release.pop; { pid: 2 } }
        end
      end
      Timeout.timeout(60) { sleep 0.01 until described_class.current(runtime_session.reload) }
      caller.raise(Class.new(StandardError), "caller cancelled")
      caller.join rescue nil

      expect(lease.reload.state).to eq("active")
      release << true
      Timeout.timeout(60) { sleep 0.01 until lease.reload.state == "released" }
      expect(runtime_session.reload.state).to eq("running")
    end

    it "quarantines a late provider result after reconciliation abandoned the operation" do
      lease = lease_for(runtime_session = session)
      started = Queue.new
      release = Queue.new
      cleaned = Queue.new
      operation = described_class.new(session: runtime_session, kind: :startup, lease:, active_state: "starting", timeout: 0.01)
      operation.call(on_superseded: ->(value) { cleaned << value }) do
        started << true
        release.pop
        { pid: 3 }
      end
      # Reconciliation releases the lease, so the provider must already have passed its control check.
      expect(started.pop(timeout: 60)).to be(true), "provider never started"
      # Simulate worker restart: heartbeat stale and the durable deadline elapsed.
      current = described_class.current(runtime_session.reload)
      runtime_session.update!(metadata: runtime_session.metadata.merge("runtime_operation" => current.merge(
        "deadline_at" => 10.minutes.ago.iso8601, "heartbeat_at" => 10.minutes.ago.iso8601
      )))
      allow(RuntimeSessions::LivenessReconciler).to receive(:probe).and_return(:dead)
      described_class.reconcile_expired!(runtime_session)
      expect(runtime_session.reload.state).to eq("failed")

      release << true
      Timeout.timeout(60) { sleep 0.01 until runtime_session.reload.runtime_operation_logs.any? { |e| e["message"].include?("quarantined") } }

      expect(runtime_session.reload).to have_attributes(state: "failed")
      expect(runtime_session.metadata).not_to include("pid")
      expect(described_class.current(runtime_session)).to include("state" => "timed_out", "outcome" => "provider_gone")
      expect(cleaned.pop(true)).to eq({ pid: 3 })
    ensure
      release << true if release
    end

    it "renews the lifecycle lease while the provider operation heartbeats" do
      stub_const("RuntimeSessions::Operation::HEARTBEAT_INTERVAL", 0.02)
      lease = lease_for(runtime_session = session)
      lease.update!(expires_at: 16.seconds.from_now)
      release = Queue.new
      described_class.new(session: runtime_session, kind: :startup, lease:, active_state: "starting", timeout: 0.01)
        .call { release.pop; {} }

      Timeout.timeout(60) { sleep 0.02 until lease.reload.expires_at > 25.seconds.from_now }
      release << true
      Timeout.timeout(60) { sleep 0.01 until lease.reload.state == "released" }
    end
  end
end
