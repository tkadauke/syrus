require "rails_helper"

RSpec.describe Syrus::Plugin::AgentProvider do
  it "offers the host probe through every bundled agent provider" do
    request = Object.new
    def request.invoke(provider)
      ProviderProbes::ResultMapper::Result.new(code: "passed", provider_error_code: nil, details: { provider: })
    end

    expect(AgentProviders.providers).not_to be_empty
    AgentProviders.providers.each do |provider|
      expect(provider.probe(request)).to have_attributes(code: "passed", details: { provider: })
    end
  end
end
