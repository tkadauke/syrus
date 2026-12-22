require "rails_helper"

RSpec.describe ProviderPolicyRefusal do
  it "recognizes the provider's structured refusal outcome" do
    expect(described_class.outcome?("provider_policy_refusal")).to be(true)
    expect(described_class.outcome?(:provider_policy_refusal)).to be(true)
  end

  it "does not treat any other outcome as a refusal" do
    expect(described_class.outcome?("success")).to be(false)
    expect(described_class.outcome?(nil)).to be(false)
  end

  it "offers no way to infer a refusal from text" do
    expect(described_class).not_to respond_to(:detect?)
  end
end
