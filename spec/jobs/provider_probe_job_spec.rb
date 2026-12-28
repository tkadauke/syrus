require "rails_helper"

RSpec.describe ProviderProbeJob do
  let(:user) { Factories.user(agent_provider: "codex", codex_api_key: "test-key") }
  let(:probe) { ProviderProbe.create!(user:, provider: "codex", worker_os: "linux") }

  it "runs the registered provider probe and persists its typed result" do
    probe
    provider = class_double(AgentProviders::Codex)
    request = instance_double(ProviderProbes::Request)
    result = ProviderProbes::ResultMapper::Result.new(code: "wrong_arguments", provider_error_code: nil, details: { "actual" => {} })
    allow(AgentProviders).to receive(:for).and_call_original
    allow(AgentProviders).to receive(:for).with("codex").and_return(provider)
    allow(ProviderProbes::Request).to receive(:new).with(probe: probe).and_return(request)
    allow(provider).to receive(:probe).with(request).and_return(result)

    described_class.perform_now(probe.id)

    expect(probe.reload).to have_attributes(state: "completed", result_code: "wrong_arguments", details: { "actual" => {} })
  end

  it "routes to the requested operating-system queue" do
    macos_probe = ProviderProbe.create!(user:, provider: "codex", worker_os: "macos")
    configured = instance_double(ActiveJob::ConfiguredJob)
    allow(described_class).to receive(:set).with(queue: "runs-macos-arm64").and_return(configured)
    allow(configured).to receive(:perform_later)

    described_class.enqueue(macos_probe)

    expect(configured).to have_received(:perform_later).with(macos_probe.id)
  end
end
