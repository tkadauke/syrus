require "rails_helper"

RSpec.describe "Sign-in providers", type: :request do
  let(:provider) do
    Class.new do
      def self.provider_key = "example"
      def self.display_name = "Example"
      def self.authorization_url(redirect_uri:, state:, nonce:, code_challenge:)
        "https://login.example.test/authorize?#{Rack::Utils.build_query(redirect_uri:, state:, nonce:, code_challenge:)}"
      end
      def self.authenticate_callback(**) = nil
    end
  end

  it "returns 404 when a provider is not available" do
    allow(SignInProviders).to receive(:find).with("example").and_return(nil)

    get "/auth/example"

    expect(response).to have_http_status(:not_found)
  end

  it "starts authorization with state, nonce, and S256 PKCE" do
    allow(SignInProviders).to receive(:find).with("example").and_return(provider)

    get "/auth/example"

    expect(response).to redirect_to(%r{\Ahttps://login\.example\.test/authorize\?})
    query = Rack::Utils.parse_query(URI(response.location).query)
    expect(query.values_at("state", "nonce", "code_challenge")).to all(be_present)
    expect(query.fetch("redirect_uri")).to eq("http://www.example.com/auth/example/callback")
  end

  it "links the verified identity and starts the normal browser session" do
    user = Factories.user(email_address: "ada@example.com")
    identity = Syrus::Plugin::SignInProvider::Identity.new(
      provider: "example", subject: "stable-1", email: user.email_address,
      email_verified: true, name: "Ada", groups: %w[admins]
    )
    allow(provider).to receive(:authenticate_callback).and_return(identity)
    allow(SignInProviders).to receive(:find).with("example").and_return(provider)
    get "/auth/example"
    state = Rack::Utils.parse_query(URI(response.location).query).fetch("state")

    get "/auth/example/callback", params: { state:, code: "authorization-code" }

    expect(response).to redirect_to("http://www.example.com/onboarding")
    expect(user.reload.sign_in_identities).to contain_exactly(have_attributes(subject: "stable-1"))
    expect(user.sessions.count).to eq(1)
  end

  it "refreshes sudo mode only when the external identity belongs to the current user" do
    user = Factories.user(email_address: "ada@example.com")
    user.sign_in_identities.create!(provider: "example", subject: "stable-1")
    identity = Syrus::Plugin::SignInProvider::Identity.new(
      provider: "example", subject: "stable-1", email: user.email_address,
      email_verified: true, name: "Ada", groups: []
    )
    allow(provider).to receive(:authenticate_callback).and_return(identity)
    allow(SignInProviders).to receive(:find).with("example").and_return(provider)
    sign_in_as(user)
    travel 11.minutes

    get "/auth/example", params: { sudo: "1" }
    state = Rack::Utils.parse_query(URI(response.location).query).fetch("state")
    get "/auth/example/callback", params: { state:, code: "authorization-code" }

    expect(response).to redirect_to("http://www.example.com/profile")
    get "/api/v1/app/account_security"
    expect(JSON.parse(response.body).fetch("sudo_mode")).to be(true)
  end
end
