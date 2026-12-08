require "rails_helper"

RSpec.describe AutheliaSignIn::Provider do
  around do |example|
    original = ENV.values_at("OIDC_ISSUER", "OIDC_CLIENT_ID", "OIDC_CLIENT_SECRET")
    ENV.delete("OIDC_ISSUER")
    ENV.delete("OIDC_CLIENT_ID")
    ENV.delete("OIDC_CLIENT_SECRET")
    example.run
  ensure
    %w[OIDC_ISSUER OIDC_CLIENT_ID OIDC_CLIENT_SECRET].zip(original).each do |key, value|
      value ? ENV[key] = value : ENV.delete(key)
    end
  end

  it "is unavailable unless every required setting is present" do
    expect(described_class.available?).to be(false)

    ENV.update("OIDC_ISSUER" => "https://login.example.test", "OIDC_CLIENT_ID" => "syrus", "OIDC_CLIENT_SECRET" => "secret")
    expect(described_class.available?).to be(true)
  end
end
