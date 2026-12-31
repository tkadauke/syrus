require "rails_helper"

RSpec.describe ConnectedAccounts::TokenMaintenance do
  let_it_be(:user) { Factories.user }
  let(:credential) do
    CredentialStore::Credential.create!(name: "oauth-maintenance", credential_type: "connected_accounts.oauth", scope_type: "user", scope_id: user.id,
      created_by: user, owner_user: user, payload: { access_token: "old-secret", refresh_token: "refresh-secret", expires_at: 1.minute.from_now.iso8601 }.to_json,
      safe_metadata: { "refreshable" => true }, target_constraints: { "allowed_url_prefixes" => [ "https://api.example/" ] }, allowed_tools: [ "connected_accounts.broker" ])
  end
  let(:account) do
    ConnectedAccounts::Account.create!(provider: "fake", display_label: "person@example.com", granted_scopes: [ "fake.read" ], status: "connected",
      read_only: true, scope_ceiling: [ "fake.read" ], acting_modes: [ "as_self" ], owner_user: user, credential_store_credential: credential)
  end
  let(:declaration) { SimpleDelegator.new(ConnectedAccounts::ProviderRegistry.fetch("fake")) }

  before do
    PluginRecord.find_by!(name: "connected_accounts").update!(enabled: true)
    allow(ConnectedAccounts::ProviderRegistry).to receive(:fetch).and_call_original
    allow(ConnectedAccounts::ProviderRegistry).to receive(:fetch).with("fake").and_return(declaration)
    allow(declaration).to receive(:call).and_call_original
  end

  it "refreshes under the credential broker and records its dedicated audit action" do
    allow(declaration).to receive(:call).with("refresh", anything).and_return(access_token: "new-secret", expires_in: 3600)
    allow(declaration).to receive(:call).with("validate", anything).and_return(healthy: true)
    described_class.call(account)
    expect(JSON.parse(credential.reload.payload)["access_token"]).to eq("new-secret")
    expect(credential.access_events.where(action: "refresh", result: "allowed")).to exist
  end

  it "moves permanently invalid refresh authorization to needs_reauth" do
    allow(declaration).to receive(:call).with("refresh", anything).and_raise(ConnectedAccounts::Provider::PermanentError, "invalid grant")
    described_class.call(account)
    expect(account.reload).to be_needs_reauth
  end

  it "lets transient failures reach Active Job's bounded retry policy" do
    failure = ConnectedAccounts::Provider::TransientError.new("try later with old-secret")
    allow(declaration).to receive(:call).with("refresh", anything).and_raise(failure)
    expect { described_class.call(account) }.to raise_error(ConnectedAccounts::Provider::TransientError) { |error|
      expect(error).to equal(failure)
    }
    expect(account.reload.status).to eq("connected")
    expect(account.last_error).to include("try later")
    expect(account.last_error).not_to include("old-secret")
    expect(account.last_error_at).to be_present
  end

  it "redacts a rotated token from transient validation errors" do
    allow(declaration).to receive(:call).with("refresh", anything).and_return(access_token: "new-secret", expires_in: 3600)
    allow(declaration).to receive(:call).with("validate", anything)
      .and_raise(ConnectedAccounts::Provider::TransientError, "validation failed for new-secret")

    expect { described_class.call(account) }.to raise_error(ConnectedAccounts::Provider::TransientError)

    expect(account.reload.last_error).to include("validation failed")
    expect(account.last_error).not_to include("new-secret")
  end

  it "redacts a rotated token from permanent validation errors" do
    allow(declaration).to receive(:call).with("refresh", anything).and_return(access_token: "new-secret", expires_in: 3600)
    allow(declaration).to receive(:call).with("validate", anything)
      .and_raise(ConnectedAccounts::Provider::PermanentError, "validation rejected new-secret")

    described_class.call(account)

    expect(account.reload).to be_needs_reauth
    expect(account.last_error).to include("validation rejected")
    expect(account.last_error).not_to include("new-secret")
  end

  it "validates a non-expiring provider token without trying to refresh it" do
    credential.update!(payload: { access_token: "static-secret" }.to_json, safe_metadata: { "refreshable" => false })

    described_class.call(account)

    expect(credential.reload.access_events.where(action: "refresh")).not_to exist
    expect(declaration).to have_received(:call).with("validate", have_attributes(access_token: "static-secret"))
    expect(account.reload).to be_connected
    expect(account.last_success_at).to be_present
    expect(account.last_error).to be_nil
  end
end
