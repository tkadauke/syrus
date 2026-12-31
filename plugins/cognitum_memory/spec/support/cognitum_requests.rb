module CognitumRequests
  def create_account(owner, scopes: %w[cognition.read], read_only: true)
    endpoint = CognitumMemory::Client::ENDPOINT.to_s
    ConnectedAccounts::ProviderConfig.find_or_create_by!(provider_key: "cognitum") do |config|
      config.assign_attributes(allow_as_owner: true, client_id: "client", client_secret: "secret",
        authorize_url: endpoint, token_url: endpoint, identity_url: endpoint, api_origins: [ endpoint ])
    end
    credential = CredentialStore::Credential.create!(name: "cognition-#{owner.id}-#{scopes.join('-')}",
      credential_type: "connected_accounts.oauth", scope_type: "user", scope_id: owner.id,
      owner_user: owner, created_by: owner, payload: JSON.generate(access_token: "stored-secret"),
      safe_metadata: { "refreshable" => false },
      target_constraints: { "allowed_url_prefixes" => [ CognitumMemory::Client::ENDPOINT.to_s ] },
      allowed_surfaces: [ "api", "chat" ], allowed_tools: [ "connected_accounts.broker" ])
    ConnectedAccounts::Account.create!(provider: "cognitum", display_label: "Cognitum account",
      granted_scopes: scopes, scope_ceiling: scopes, status: "connected", owner_kind: "user", owner_user: owner,
      credential_store_credential: credential, read_only:, acting_modes: [ "as_owner" ])
  end

  def server_context
    { chat_session: ChatSession.create!(user: user),
      permission_authorization: { tool_name: "cognitum_write_memory", invocation_fingerprint: "approved-write" } }
  end

  def stub_cognitum(result)
    endpoint = CognitumMemory::Client::ENDPOINT.to_s
    headers = { "Authorization" => "Bearer stored-secret" }
    stub_request(:post, endpoint).with(headers:) { |request| JSON.parse(request.body)["method"] == "initialize" }
      .to_return(body: Rails.root.join("plugins/cognitum_memory/spec/fixtures/mcp/initialize.json").read, headers: { "Mcp-Session-Id" => "session-1" })
    stub_request(:post, endpoint).with(headers:) { |request| JSON.parse(request.body)["method"] == "notifications/initialized" }
      .to_return(status: 202)
    stub_request(:post, endpoint).with(headers:) { |request| JSON.parse(request.body)["method"] == "tools/call" }
      .to_return(body: JSON.generate(jsonrpc: "2.0", id: 2, result: { structuredContent: result }))
  end
end
