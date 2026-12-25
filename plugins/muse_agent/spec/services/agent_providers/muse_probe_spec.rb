require "rails_helper"

RSpec.describe AgentProviders::Muse, ".probe" do
  let(:provider_class) { described_class }

  before do
    PluginRecord.find_or_create_by!(name: "muse_agent").update!(enabled: true, default_enabled: false, disableable: true)
  end

  it_behaves_like "an agent provider probe"
end
