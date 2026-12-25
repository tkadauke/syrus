require "rails_helper"

RSpec.describe ProviderProbeJob do
  it "runs the probe" do
    probe = ProviderProbe.request!(provider: "claude", worker_os: "linux", requested_by: Factories.user)
    runner = instance_double(ProviderProbes::Runner, call: nil)
    allow(ProviderProbes::Runner).to receive(:new).with(probe).and_return(runner)

    described_class.perform_now(probe.id)

    expect(runner).to have_received(:call)
  end

  it "ignores a probe that no longer exists" do
    expect { described_class.perform_now(0) }.not_to raise_error
  end

  it "is on a consumed queue" do
    expect(described_class.new.queue_name).to eq("runs")
  end
end
