require "rails_helper"

RSpec.describe "Connected account settings", type: :request do
  let_it_be(:user) { Factories.user }
  let(:credential) do
    CredentialStore::Credential.create!(name: "settings-account", credential_type: "connected_accounts.oauth",
      scope_type: "user", scope_id: user.id, created_by: user, owner_user: user, payload: { access_token: "secret" }.to_json,
      safe_metadata: {}, target_constraints: { "allowed_url_prefixes" => [ "https://api.example/" ] },
      allowed_tools: [ "connected_accounts.broker" ])
  end
  let!(:account) do
    ConnectedAccounts::Account.create!(provider: "fake", display_label: "person@example.com",
      granted_scopes: %w[fake.read fake.write], status: "connected", read_only: false, acting_modes: [ "as_self" ],
      owner_user: user, credential_store_credential: credential)
  end

  before do
    PluginRecord.find_by!(name: "connected_accounts").update!(enabled: true)
    sign_in_as(user)
  end

  it "lists only the signed-in user's accounts with management details" do
    get "/api/v1/app/connected_accounts/accounts"

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("accounts").first).to include(
      "display_label" => "person@example.com", "granted_scopes" => %w[fake.read fake.write],
      "status" => "connected", "read_only" => false, "last_used_at" => nil)
  end

  it "rejects an edit opened before another tab disconnected the account" do
    path = "/api/v1/app/connected_accounts/accounts/#{account.id}"
    target = actions("edit").first
    guard = { action_account: user.id, action_revision: target.fetch("revision") }
    account.update!(display_label: "Changed")
    patch path, params: guard.merge(account: { read_only: true }), as: :json
    expect(response).to have_http_status(:conflict)
    expect(account.reload.read_only).to be(false)
    guard[:action_revision] = actions("edit").first.fetch("revision")
    delete path
    expect(account.reload.status).to eq("revoked")
    patch path, params: guard.merge(account: { read_only: true }), as: :json
    expect(response).to have_http_status(:conflict)
    expect(account.reload).to have_attributes(status: "revoked", read_only: false)
  end

  it "applies the provider's safe read-only ceiling" do
    patch "/api/v1/app/connected_accounts/accounts/#{account.id}", params: { account: { read_only: true } }, as: :json

    expect(response).to have_http_status(:ok)
    expect(account.reload).to have_attributes(read_only: true, scope_ceiling: [ "fake.read" ])
  end

  it "selects an available memory provider for only the signed-in user" do
    allow(Syrus::Host::Memory).to receive(:providers).and_return([
      { key: "agent_memory", display_name: "Agent Memory", capabilities: %w[prompt_context] },
      { key: "cognitum", display_name: "Cognitum", capabilities: %w[prompt_context chat_context_lines] }
    ])

    patch "/api/v1/app/connected_accounts/memory_store", params: { memory_store: { provider: "cognitum" } }, as: :json

    expect(response).to have_http_status(:ok)
    expect(user.reload.memory_store_provider).to eq("cognitum")
  end

  it "rejects an unavailable memory provider" do
    allow(Syrus::Host::Memory).to receive(:providers).and_return([])

    patch "/api/v1/app/connected_accounts/memory_store", params: { memory_store: { provider: "cognitum" } }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(user.reload.memory_store_provider).to be_nil
  end

  it "does not disclose another user's account" do
    sign_in_as(Factories.user)
    patch "/api/v1/app/connected_accounts/accounts/#{account.id}", params: { account: { read_only: true } }, as: :json

    expect(response).to have_http_status(:not_found)
  end

  it "lists an existing account when its provider is no longer registered" do
    allow(ConnectedAccounts::ProviderRegistry).to receive(:all).and_return([])

    get "/api/v1/app/connected_accounts/accounts"

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("accounts", 0)).to include(
      "id" => account.id, "authorization_kind" => "unknown", "status" => "connected"
    )
  end


  context "with a personal-token provider" do
    let(:declaration) do
      ConnectedAccounts::ProviderDeclaration.build(plugin_name: "example_plugin", attributes: {
        provider: "ConnectedAccounts::FakeProvider", key: "personal_example", display_name: "Personal example",
        authorization_kind: "personal_token", capabilities: ConnectedAccounts::Provider::REQUIRED_CAPABILITIES,
        callback_route: "/unused", supports_read_only: false,
        configuration: { api_origins: [ "https://api.personal.example/" ] },
        scopes: [ { key: "memory.write", label: "Write memories", risk: "high", syrus_capabilities: [ "memory.write@v1" ] } ]
      })
    end

    before do
      allow(ConnectedAccounts::ProviderRegistry).to receive(:all).and_return([ declaration ])
      allow(ConnectedAccounts::FakeProvider).to receive(:identity).and_return(label: "personal@example.com")
    end

    it "validates and stores a user-scoped token without returning or auditing the secret" do
      post "/api/v1/app/connected_accounts/personal_tokens", params: {
        account: { provider: "personal_example", token: "personal-secret-token", display_label: "ignored label" }
      }, as: :json

      expect(response).to have_http_status(:created), response.body
      expect(response.body).not_to include("personal-secret-token")
      created = ConnectedAccounts::Account.find(response.parsed_body.dig("account", "id"))
      expect(created).to have_attributes(owner_kind: "user", owner_user: user, display_label: "personal@example.com",
        acting_modes: [ "as_owner" ])
      expect(created.credential_store_credential).to have_attributes(scope_type: "user", scope_id: user.id, owner_user: user)
      expect(created.credential_store_credential.target_constraints).to eq("allowed_url_prefixes" => [ "https://api.personal.example/" ])
      expect(created.credential_store_credential.access_events.map(&:attributes).to_s).not_to include("personal-secret-token")
    end

    it "cannot revive a disconnected account from an open rotation form" do
      post "/api/v1/app/connected_accounts/personal_tokens", params: {
        account: { provider: declaration.key, token: "first-personal-secret" }
      }, as: :json
      target = actions("rotatePersonal").first
      created = ConnectedAccounts::Account.find(target.fetch("id"))
      previous = created.credential_store_credential_id
      path = "/api/v1/app/connected_accounts/accounts/#{created.id}"
      delete path
      expect(created.reload.status).to eq("revoked")
      patch "#{path}/personal_token", params: {
        action_account: user.id, action_revision: target.fetch("revision"), account: { token: "replacement" }
      }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(created.reload).to have_attributes(status: "revoked", credential_store_credential_id: previous)
    end

    it "rotates only an account owned by the signed-in user" do
      post "/api/v1/app/connected_accounts/personal_tokens", params: {
        account: { provider: "personal_example", token: "first-personal-secret" }
      }, as: :json
      created = ConnectedAccounts::Account.find(response.parsed_body.dig("account", "id"))
      previous = created.credential_store_credential
      expect(actions("createPersonal")).to include(include("id" => declaration.key))
      expect(actions("rotatePersonal")).to include(include("id" => created.id.to_s))
      expect(response.body).not_to include("first-personal-secret")
      expect(actions("connect")).to be_empty

      patch "/api/v1/app/connected_accounts/accounts/#{created.id}/personal_token", params: {
        action_account: user.id, action_revision: actions("rotatePersonal").first.fetch("revision"),
        account: { token: "rotated-personal-secret" }
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.body).not_to include("rotated-personal-secret")
      expect(previous.reload).to be_revoked
      expect(created.reload.credential_store_credential.access_events.where(action: "rotate", result: "allowed")).to exist

      sign_in_as(Factories.user(global_role: "admin"))
      patch "/api/v1/app/connected_accounts/accounts/#{created.id}/personal_token", params: {
        account: { token: "administrator-secret" }
      }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(created.reload.credential_store_credential.payload).to include("rotated-personal-secret")
    end

    it "does not offer personal providers on the instance-token endpoint" do
      sign_in_as(Factories.user(global_role: "admin"))
      post "/api/v1/app/admin/connected_accounts/instance_accounts", params: {
        account: { provider: "personal_example", token: "personal-secret-token" }
      }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(ConnectedAccounts::Account.where(owner_kind: "instance", provider: "personal_example")).not_to exist
    end

    it "rejects a display label containing the submitted token" do
      allow(ConnectedAccounts::FakeProvider).to receive(:identity).and_return(label: nil)

      post "/api/v1/app/connected_accounts/personal_tokens", params: {
        account: { provider: "personal_example", token: "personal-secret-token", display_label: "personal-secret-token" }
      }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).not_to include("personal-secret-token")
      expect(ConnectedAccounts::Account.where(provider: "personal_example")).not_to exist
    end

    it "redacts the submitted token from provider validation errors" do
      allow(ConnectedAccounts::FakeProvider).to receive(:validate).and_return(
        healthy: false, message: "Token personal-secret-token was rejected"
      )

      post "/api/v1/app/connected_accounts/personal_tokens", params: {
        account: { provider: "personal_example", token: "personal-secret-token" }
      }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).not_to include("personal-secret-token")
      expect(ConnectedAccounts::Account.where(provider: "personal_example")).not_to exist
    end
  end

  def actions(command = nil, **params)
    body = { provider: "connected_accounts.connections", account: user.id, route: "/settings/connected_accounts",
      selection: [], command:, query: "" }
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params: body.merge(params), as: :json
    response.parsed_body.fetch("rows") if response.successful?
  end

  it "withdraws unavailable providers and rejects a stale disconnect before revocation" do
    expect(actions.pluck("key")).to include("connect", "edit", "disconnect")
    target = actions("disconnect").find { |row| row["id"] == account.id.to_s }
    expect(target).to include("label" => /person@example.com/)
    expect(response.body).not_to include("secret")
    account.update!(display_label: "Renamed")
    expect(actions(current: target).pluck("key")).not_to include("disconnect")
    path = "/api/v1/app/connected_accounts/accounts/#{account.id}"
    delete path, params: { action_account: user.id, action_revision: target.fetch("revision") }
    expect(response).to have_http_status(:conflict)
    expect(account.reload.status).to eq("connected")
    delete path, params: { action_account: user.id, action_revision: actions("disconnect").first.fetch("revision") }
    expect(response).to have_http_status(:no_content)
    expect(account.reload.status).to eq("revoked")
    expect(actions("disconnect")).to be_empty
    PluginRecord.find_by!(name: "connected_accounts").update!(enabled: false)
    actions
    expect(response).to have_http_status(:conflict)
  end
end
