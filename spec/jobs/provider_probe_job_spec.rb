require "rails_helper"

RSpec.describe ProviderProbeJob do
  let_it_be(:user) { Factories.user(agent_provider: "codex", codex_api_key: "test-key") }
  let_it_be(:probe) { ProviderProbe.create!(user:, provider: "codex", worker_os: "linux") }

  it "runs the registered provider probe and persists its typed result" do
    result = ProviderProbes::ResultMapper::Result.new(code: "wrong_arguments", provider_error_code: nil, details: { "actual" => {} })
    allow(AgentProviders::Codex).to receive(:probe).with(an_instance_of(ProviderProbes::Request)).and_return(result)

    described_class.perform_now(probe.id)

    expect(probe.reload).to have_attributes(state: "completed", result_code: "wrong_arguments", details: { "actual" => {} })
  end

  it "routes to the requested operating-system queue" do
    macos_probe = ProviderProbe.create!(user:, provider: "codex", worker_os: "macos")
    expect { described_class.enqueue(macos_probe) }
      .to have_enqueued_job(described_class).with(macos_probe.id).on_queue("runs-macos-arm64")
  end
end
