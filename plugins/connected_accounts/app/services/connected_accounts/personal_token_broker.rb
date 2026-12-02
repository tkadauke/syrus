module ConnectedAccounts
  class PersonalTokenBroker
    class Error < StandardError; end

    def self.connect!(provider:, token:, label:, user:, account: nil)
      declaration = ProviderRegistry.fetch(provider)
      raise Error, "provider does not support personal tokens" unless declaration.personal_token_authorization?
      raise Error, "account does not belong to this user" if account && !account.visible_to?(user)
      raise Error, "account provider does not match" if account && account.provider != declaration.key

      secret = token.to_s
      raise Error, "token is required" if secret.blank?
      validation = declaration.call("validate", Provider::ValidateContext.new(access_token: secret)).to_h.stringify_keys
      unless validation["healthy"]
        message = validation["message"].presence || "provider rejected the token"
        raise Error, CredentialStore::Broker.redact(message, extra_secrets: [ secret ])
      end
      origins = declaration.api_origins
      raise Error, "provider API origins are not configured" if origins.empty?
      display_label = identity_label(declaration, secret) || safe_label(label, secret)
      raise Error, "provider returned no safe account label" if display_label.blank?

      Account.transaction do
        account ||= Account.new(owner_kind: "user", owner_user: user, provider: declaration.key)
        previous = account.credential_store_credential
        credential = CredentialStore::Credential.create!(
          name: "connected-account-#{declaration.key}-user-#{user.id}-#{SecureRandom.hex(6)}",
          credential_type: AccountClient::CREDENTIAL_TYPE, scope_type: "user", scope_id: user.id,
          owner_user: user, created_by: user, payload: JSON.generate(access_token: secret),
          safe_metadata: { "refreshable" => false },
          target_constraints: { "allowed_url_prefixes" => origins }, allowed_surfaces: [ "api" ],
          allowed_tools: [ AccountClient::BROKER_TOOL_NAME ], last_rotated_at: Time.current
        )
        account.update!(display_label:, credential_store_credential: credential,
          granted_scopes: declaration.connect_scope_keys, scope_ceiling: declaration.connect_scope_keys,
          status: "connected", read_only: false, acting_modes: [ "as_owner" ],
          last_success_at: Time.current, last_error_at: nil, last_error: nil)
        revoke_previous(declaration, previous)
        previous&.update!(revoked_at: Time.current)
        CredentialStore::CredentialAccessEvent.record!(credential:, user:, surface: "api",
          tool_name: AccountClient::BROKER_TOOL_NAME, action: previous ? "rotate" : "create", result: "allowed",
          metadata: { provider: declaration.key, connected_account_id: account.id, owner_user_id: user.id })
        account
      end
    rescue Error
      raise
    rescue StandardError => error
      raise Error, CredentialStore::Broker.redact(error.message, extra_secrets: [ token.to_s ])
    end

    def self.identity_label(declaration, secret)
      return unless declaration.capabilities.include?("identity")

      value = declaration.call("identity", Provider::IdentityContext.new(access_token: secret)).to_h.stringify_keys["label"]
      safe_label(value, secret)
    rescue StandardError
      nil
    end
    private_class_method :identity_label

    def self.safe_label(value, secret)
      original = value.to_s.strip
      label = CredentialStore::Broker.redact(original, extra_secrets: [ secret ])
      return if label.blank? || label != original

      label
    end
    private_class_method :safe_label

    def self.revoke_previous(declaration, credential)
      return unless credential

      declaration.call("revoke", Provider::RevokeContext.new(tokens: JSON.parse(credential.payload)))
    rescue StandardError
      nil
    end
    private_class_method :revoke_previous
  end
end
