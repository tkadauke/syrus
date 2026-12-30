module GoogleAccount
  def connected_google_account
    user = Factories.user
    credential = CredentialStore::Credential.create!(name: "workspace", credential_type: "connected_accounts.oauth",
      scope_type: "user", scope_id: user.id, owner_user: user, created_by: user, payload: { access_token: "test-token" }.to_json,
      target_constraints: { "allowed_url_prefixes" => [ "https://www.googleapis.com/", "https://gmail.googleapis.com/" ] },
      allowed_tools: [ "connected_accounts.broker" ])
    ConnectedAccounts::Account.create!(provider: "google_workspace", display_label: "person@example.com",
      status: "connected", granted_scopes: %w[mail.read calendar.read], read_only: true, acting_modes: [ "as_self" ],
      owner_user: user, credential_store_credential: credential)
  end
end
