require "rails_helper"

RSpec.describe Syrus::Plugin::AgentProvider do
  it "offers the host probe through every bundled agent provider" do
    request = instance_double(ProviderProbes::Request)
    result = ProviderProbes::ResultMapper::Result.new(code: "passed", provider_error_code: nil, details: {})
    allow(request).to receive(:invoke).and_return(result)

    AgentProviders.providers.each do |provider|
      expect(provider.probe(request)).to equal(result)
      expect(request).to have_received(:invoke).with(provider)
    end
  end
end
