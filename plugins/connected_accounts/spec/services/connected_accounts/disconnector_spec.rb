require "rails_helper"

RSpec.describe ConnectedAccounts::Disconnector do
  let_it_be(:user) { Factories.user }
  let(:credential) do
    CredentialStore::Credential.create!(name: "oauth", credential_type: "connected_accounts.oauth", scope_type: "user", scope_id: user.id,
      created_by: user, owner_user: user, payload: { access_token: "access-secret", refresh_token: "refresh-secret", expires_at: 1.hour.from_now.iso8601 }.to_json,
      safe_metadata: { "refreshable" => true }, target_constraints: { "allowed_url_prefixes" => [ "https://api.example/" ] }, allowed_tools: [ "connected_accounts.broker" ])
  end
  let(:account) do
    ConnectedAccounts::Account.create!(provider: "generic_oauth2", display_label: "person@example.com", granted_scopes: [ "fake.read" ], status: "connected",
      read_only: true, scope_ceiling: [ "fake.read" ], acting_modes: [ "as_self" ], owner_user: user, credential_store_credential: credential)
  end

  before do
    PluginRecord.find_by!(name: "connected_accounts").update!(enabled: true)
    ConnectedAccounts::ProviderConfig.create!(provider_key: "generic_oauth2", authorize_url: "https://oauth.example/authorize",
      token_url: "https://oauth.example/token", revoke_url: "https://oauth.example/revoke", identity_url: "https://api.example/me",
      client_id: "client", client_secret: "secret", scope_catalog: [ "fake.read" ], api_origins: [ "https://api.example/" ])
  end

  it "revokes through the provider and locally records success" do
    request = stub_request(:post, "https://oauth.example/revoke").with(body: hash_including("token" => "refresh-secret"))

    described_class.call(account: account, user: user)

    expect(request).to have_been_requested
    expect(account.reload).to be_revoked
    expect(credential.reload).to be_revoked
    expect(credential.access_events.last).to have_attributes(action: "revoke", result: "allowed")
  end

  it "revokes locally even when the provider fails, without auditing tokens" do
    request = stub_request(:post, "https://oauth.example/revoke").to_return(status: 503, body: "provider failed near access-secret")
    described_class.call(account: account, user: user)
    expect(request).to have_been_requested
    expect(account.reload).to be_revoked
    expect(credential.reload).to be_revoked
    event = credential.access_events.last
    expect(event.result).to eq("failed")
    expect(event.metadata.to_json).not_to include("access-secret", "refresh-secret")
  end
end
