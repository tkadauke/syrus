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

  it "uses each session's provider when reconciling multiple providers" do
    other_provider = Class.new(stub_runtime_provider_class) do
      def self.provider_key = "other"
    end
    Syrus::PluginRegistry.register_direct(:runtime_session_provider, other_provider)
    sessions = [ session, session(provider_key: "other") ]
    expect_any_instance_of(stub_runtime_provider_class).to receive(:session_live?).and_return(true)
    expect_any_instance_of(other_provider).to receive(:session_live?).and_return(false)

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
