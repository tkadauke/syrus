require "rails_helper"

RSpec.describe ProviderContentRefusal do
  it "names its outcome and classification" do
    expect(described_class::OUTCOME).to eq("provider_content_refused")
    expect(described_class::CLASSIFICATION).to eq("provider_content_refused")
  end

  it "does not decide refusals from message text" do
    expect(described_class).not_to respond_to(:detect?)
  end
end
