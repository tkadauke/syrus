require "rails_helper"

RSpec.describe AgentProviders::Claude, ".probe" do
  let(:provider_class) { described_class }

  it_behaves_like "an agent provider probe"
end
