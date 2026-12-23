require "rails_helper"

RSpec.describe RuntimeSessions::LivenessReconciler do
  let(:repository) { Factories.repository }

  before { register_stub_runtime_provider! }
  after { Syrus::PluginRegistry.reset! }

  def session(state: "running", provider_key: "stub")
    RuntimeSession.create!(repository:, workspace_ref: "workspace", provider_key:,
      display_name: "Runtime", state:)
  end

  it "durably fails a running session when its provider resource is dead" do
    runtime_session = session
    allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?).and_return(false)

    result = described_class.reconcile!(runtime_session, use_cache: false)

    expect(result).to be_dead
    expect(runtime_session.reload).to have_attributes(state: "failed")
    expect(runtime_session.last_error).to include("provider resource is missing")
    expect(runtime_session.metadata.fetch("runtime_liveness")).to include(
      "status" => "dead", "error_class" => "RuntimeSessionProviders::ConfigurationError"
    )
  end

  # Regression: the provider probe runs outside the row lock. A new operation
  # can begin while it is in flight, and the negative verdict belongs to the
  # generation that was probed, not the operation that replaced it.
  it "does not apply a dead verdict after a newer operation begins" do
    runtime_session = session
    probe_started = Queue.new
    release_probe = Queue.new
    release_operation = Queue.new
    allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?) do
      probe_started << true
      release_probe.pop
      false
    end

    result = Queue.new
    probe_thread = Thread.new do
      result << described_class.reconcile!(runtime_session, use_cache: false)
    end
    probe_started.pop

    operation_thread = Thread.new do
      RuntimeSessions::Operation.new(session: runtime_session, kind: :build, timeout: 1.minute).call do
        release_operation.pop
        :built
      end
    end
    Timeout.timeout(2) do
      sleep 0.01 until RuntimeSessions::Operation.current(runtime_session.reload)&.fetch("kind", nil) == "build"
    end

    release_probe << true
    expect(result.pop).to have_attributes(status: :superseded, error: nil)
    expect(runtime_session.reload).to have_attributes(state: "running", last_error: nil)
    expect(runtime_session.metadata).not_to have_key("runtime_liveness")

    release_operation << true
    expect(operation_thread.join(2)).to be_truthy
    expect(probe_thread.join(2)).to be_truthy
  ensure
    release_probe << true if release_probe
    release_operation << true if release_operation
    probe_thread&.kill&.join
    operation_thread&.kill&.join
  end

  it "retries transient probe exceptions without making the session terminal" do
    runtime_session = session
    calls = 0
    allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?) do
      calls += 1
      raise Errno::ECONNRESET, "relay reset"
    end

    result = described_class.reconcile!(runtime_session, use_cache: false)

    expect(result).to be_inconclusive
    expect(runtime_session.reload).to have_attributes(state: "running", last_error: nil)
    expect(runtime_session.metadata.fetch("runtime_liveness")).to include(
      "status" => "inconclusive", "error_class" => "Errno::ECONNRESET", "message" => a_string_including("relay reset")
    )
    expect(calls).to eq(2)
  end

  describe "sessions owned by a runtime relay daemon" do
    def relay_session(worker_key: "mac-1")
      RuntimeSession.create!(repository:, workspace_ref: "workspace", provider_key: "stub", display_name: "Runtime",
        state: "running", metadata: { "relay_worker_key" => worker_key })
    end

    def connect(worker_key)
      link = RuntimeRelay::Hub::Link.new(authorized_key: worker_key, transmit: ->(_json) { }, closer: ->(_reason) { })
      link.receive(RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: worker_key))
      link
    end

    it "probes the provider normally while the daemon is connected" do
      connect("mac-1")
      runtime_session = relay_session
      allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?).and_return(true)

      expect(described_class.reconcile!(runtime_session, use_cache: false)).to be_live
    end

    it "is inconclusive, without calling the provider, while the daemon is briefly disconnected" do
      connect("mac-1").disconnected!
      runtime_session = relay_session
      expect_any_instance_of(stub_runtime_provider_class).not_to receive(:session_live?)

      result = described_class.reconcile!(runtime_session, use_cache: false)

      expect(result).to be_inconclusive
      expect(result.error).to be_a(RuntimeRelay::Disconnected)
      expect(result.error.message).to include("mac-1", "disconnected")
      expect(runtime_session.reload.state).to eq("running")
      expect(runtime_session.metadata.fetch("runtime_liveness")).to include("status" => "inconclusive")
      expect(described_class.probe(runtime_session)).to eq(:inconclusive)
    end

    it "is dead once the daemon has been gone past the grace period or never existed" do
      RuntimeRelayDaemon.create!(worker_key: "mac-1", last_seen_at: 1.hour.ago, disconnected_at: 1.hour.ago)
      lost = relay_session
      expect(described_class.reconcile!(lost, use_cache: false)).to be_dead
      expect(lost.reload).to have_attributes(state: "failed")
      expect(lost.last_error).to include("disconnected since")

      unknown = relay_session(worker_key: "never-seen")
      expect(described_class.reconcile!(unknown, use_cache: false)).to be_dead
      expect(described_class.probe(relay_session(worker_key: "never-seen"))).to eq(:dead)
    end
  end

  it "does not probe stopped or failed historical sessions" do
    historical = [ session(state: "stopped"), session(state: "failed") ]
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:session_live?)

    described_class.reconcile_all!(historical)

    expect(historical.map(&:state)).to eq(%w[stopped failed])
  end

  it "does not probe while a provider call has a fresh durable heartbeat" do
    runtime_session = session(state: "building")
    runtime_session.update!(metadata: {
      "runtime_operation" => {
        "id" => "active-build", "state" => "active",
        "deadline_at" => 1.minute.ago.iso8601, "heartbeat_at" => Time.current.iso8601
      }
    })
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:session_live?)

    result = described_class.reconcile!(runtime_session, use_cache: false)

    expect(result).to be_live
    expect(runtime_session.reload.state).to eq("building")
  end

  it "reloads the operation before deciding whether a stale caller may probe" do
    runtime_session = session(state: "building")
    stale_session = RuntimeSession.find(runtime_session.id)
    runtime_session.update!(metadata: {
      "runtime_operation" => {
        "id" => "new-build", "state" => "active",
        "deadline_at" => 1.minute.from_now.iso8601, "heartbeat_at" => Time.current.iso8601
      }
    })
    expect_any_instance_of(stub_runtime_provider_class).not_to receive(:session_live?)

    result = described_class.reconcile!(stale_session, use_cache: false)

    expect(result).to be_live
    expect(runtime_session.reload.state).to eq("building")
  end

  it "uses each session's provider when reconciling multiple providers" do
    other_provider = Class.new(stub_runtime_provider_class) do
      def self.provider_key = "other"
    end
    Syrus::PluginRegistry.register_direct(:runtime_session_provider, other_provider)
    sessions = [ session, session(provider_key: "other") ]
    stub_provider = instance_double(stub_runtime_provider_class, session_live?: true)
    other_provider_instance = instance_double(other_provider, session_live?: false)
    allow(stub_runtime_provider_class).to receive(:new).and_return(stub_provider)
    allow(other_provider).to receive(:new).and_return(other_provider_instance)

    described_class.reconcile_all!(sessions)

    expect(sessions.first.reload.state).to eq("running")
    expect(sessions.second.reload.state).to eq("failed")
  end

  it "isolates an unexpected reconciliation failure to its candidate" do
    sessions = [ session, session ]
    allow(described_class).to receive(:reconcile!).with(sessions.first).and_raise(ActiveRecord::StatementInvalid, "database unavailable")
    allow(described_class).to receive(:reconcile!).with(sessions.second).and_call_original

    expect { described_class.reconcile_all!(sessions) }.not_to raise_error
    expect(sessions.second.reload.state).to eq("running")
  end
end
