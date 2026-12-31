require "rails_helper"

# The harness clears process-wide caches before every example. These two
# examples run in order and build a runtime session with the same id and
# timestamp, as a rolled-back example's successor can: the second must not see
# the first one's remembered liveness.
RSpec.describe "Process caches between examples", order: :defined do
  let(:repository) { Factories.repository }

  before do
    register_stub_runtime_provider!
    travel_to(Time.zone.parse("2026-03-01 12:00:00"))
  end

  after { Syrus::PluginRegistry.reset! }

  def same_session
    RuntimeSession.create!(id: 987_654, repository:, workspace_ref: "workspace", provider_key: "stub",
      display_name: "Runtime", state: "running")
  end

  it "remembers a live verdict within an example" do
    allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?).and_return(true)

    expect(RuntimeSessions::LivenessReconciler.reconcile!(same_session)).to be_live
  end

  it "probes the provider again in the next example" do
    allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?).and_return(false)

    expect(RuntimeSessions::LivenessReconciler.reconcile!(same_session)).to be_dead
  end
end
