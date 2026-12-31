require "rails_helper"
require "connected_accounts/provider_test_kit"

RSpec.describe CognitumMemory::ConnectedAccountProvider do
  let(:provider_class) { described_class }
  let_it_be(:provider_declaration) do
    manifest = Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "cognitum_memory" }
    ConnectedAccounts::ProviderDeclaration.build(plugin_name: manifest.name,
      attributes: manifest.provides.fetch("connected_accounts:provider").sole)
  end

  it_behaves_like "a connected accounts provider"
end
