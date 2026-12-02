module ConnectedAccounts
  class TokenMaintenance
    REFRESH_WINDOW = 5.minutes

    def self.call(account)
      credential = account.credential_store_credential
      tokens = JSON.parse(credential.payload)
      declaration = ProviderRegistry.fetch(account.provider)
      if tokens["expires_at"].present? && Time.iso8601(tokens.fetch("expires_at")) <= REFRESH_WINDOW.from_now
        CredentialStore::Broker.refresh_credential!(credential: credential, plugin_name: "connected_accounts", purpose: "[purpose redacted]",
          user: account.owner_user, metadata: { connected_account_id: account.id, provider: account.provider }) do |payload|
          current = JSON.parse(payload)
          refreshed = declaration.call("refresh", Provider::RefreshContext.new(tokens: current)).stringify_keys
          refreshed["refresh_token"] ||= current["refresh_token"]
          refreshed["expires_at"] = refreshed.delete("expires_at") || refreshed.delete("expires_in").to_i.seconds.from_now.iso8601
          JSON.generate(refreshed)
        end
      end
      fresh = JSON.parse(credential.reload.payload)
      result = declaration.call("validate", Provider::ValidateContext.new(access_token: fresh.fetch("access_token")))
      if result[:healthy] || result["healthy"]
        account.update!(status: "connected", last_success_at: Time.current, last_error_at: nil, last_error: nil)
      else
        account.update!(status: "needs_reauth", last_error_at: Time.current,
          last_error: safe_error(result[:message] || result["message"] || "Account validation failed", fresh))
      end
    rescue Provider::TransientError => error
      account.update!(last_error_at: Time.current, last_error: safe_error(error.message, tokens, fresh))
      raise
    rescue Provider::PermanentError, KeyError, JSON::ParserError, ArgumentError => error
      account.update!(status: "needs_reauth", last_error_at: Time.current, last_error: safe_error(error.message, tokens, fresh))
    end

    def self.safe_error(message, *token_sets)
      secrets = token_sets.flat_map { |token_set| token_set.to_h.values }.map(&:to_s)
      CredentialStore::Broker.redact(message.to_s, extra_secrets: secrets).safe_byteslice(0, 500)
    end
    private_class_method :safe_error
  end
end
