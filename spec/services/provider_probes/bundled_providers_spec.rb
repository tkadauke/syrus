require "rails_helper"

# Every bundled agent provider must offer a probe, so a provider added later
# cannot silently report `probe_unsupported`.
RSpec.describe "bundled agent provider probes" do
  before do
    PluginRecord.find_or_create_by!(name: "muse_agent").update!(enabled: true, default_enabled: false, disableable: true)
  end

  it "has every bundled agent provider plugin override the probe hook" do
    providers = Syrus::Plugin::ServiceProvider.providers(:agent_provider)
    expect(providers.map(&:provider_key)).to include("claude", "codex", "muse", "agy")

    providers.each do |provider|
      expect(provider.method(:probe).owner).not_to eq(Syrus::Plugin::AgentProvider::ClassMethods),
        "#{provider.name} does not offer a provider probe"
    end
  end
end
