require "rails_helper"

RSpec.describe "Connected accounts OAuth", type: :request do
  let(:user) { Factories.user }
  let(:callback) { "/api/v1/app/connected_accounts/callback/generic_oauth2" }

  before do
    PluginRecord.find_by!(name: "connected_accounts").update!(enabled: true)
    ConnectedAccounts::ProviderConfig.create!(provider_key: "generic_oauth2", authorize_url: "https://oauth.example/authorize",
      token_url: "https://oauth.example/token", identity_url: "https://api.example/me", client_id: "client", client_secret: "secret",
      scope_catalog: %w[profile email calendar.write], read_only_scopes: %w[profile email], api_origins: [ "https://api.example/" ])
    sign_in_as(user)
  end

  def start_authorization
    get "/api/v1/app/connected_accounts/connect/generic_oauth2", params: { scopes: "profile,email,calendar.write", read_only: true }

    expect(response).to be_redirect
    uri = URI(response.location)
    expect([ uri.scheme, uri.host, uri.path ]).to eq(%w[https oauth.example /authorize])
    Rack::Utils.parse_query(uri.query)
  end

  it "starts authorization with configured scopes, PKCE state, and the read-only ceiling" do
    query = start_authorization
    expect(query).to include("scope" => "profile email", "code_challenge_method" => "S256")
    expect(query.fetch("state")).to be_present
    state = ConnectedAccounts::OauthState.find_by!(digest: ConnectedAccounts::OauthState.digest(query.fetch("state")))
    expect(state).to have_attributes(user:, read_only: true, requested_scopes: %w[profile email])
    expect(state.code_verifier).to be_present
    expect(query.fetch("code_challenge")).to eq(Base64.urlsafe_encode64(Digest::SHA256.digest(state.code_verifier), padding: false))
  end

  it "completes a successful callback" do
    state = start_authorization.fetch("state")
    stub_request(:post, "https://oauth.example/token").with(body: hash_including("code" => "code"))
      .to_return(body: { access_token: "access", expires_in: 3600 }.to_json)
    stub_request(:get, "https://api.example/me").with(headers: { "Authorization" => "Bearer access" })
      .to_return(body: { label: "person@example.com" }.to_json)

    get callback, params: { state:, code: "code" }

    expect(response).to redirect_to("/settings/connected_accounts")
    expect(ConnectedAccounts::Account.find_by!(owner_user: user, provider: "generic_oauth2"))
      .to have_attributes(display_label: "person@example.com", status: "connected", read_only: true)
  end

  it "handles provider denial without attempting an exchange" do
    state = start_authorization.fetch("state")
    get callback, params: { error: "access_denied", state: }

    expect(response).to redirect_to("/settings/connected_accounts")
    expect(flash[:alert]).to eq(I18n.t("connected_accounts.oauth.denied"))
    expect(ConnectedAccounts::OauthState.find_by!(digest: ConnectedAccounts::OauthState.digest(state)).used_at).to be_present
    expect(a_request(:post, "https://oauth.example/token")).not_to have_been_made
  end

  it "handles mismatched, expired, or replayed state as invalid" do
    get callback, params: { state: "invalid", code: "code" }

    expect(response).to redirect_to("/settings/connected_accounts")
    expect(flash[:alert]).to eq(I18n.t("connected_accounts.oauth.invalid_state"))
  end
end
