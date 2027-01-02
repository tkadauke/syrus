module ConnectedAccounts
  class Disconnector
    def self.call(account:, user:, revision: nil)
      # Pin the reviewed credential under the same row lock used by rotation.
      # Network I/O must not hold that lock.
      reviewed_id = account.credential_store_credential_id
      credential = account.with_lock do
        raise InstanceWrite::Conflict if account.credential_store_credential_id != reviewed_id
        if revision && (account.revoked? || account.updated_at.iso8601(6) != revision)
          raise InstanceWrite::Conflict
        end
        account.credential_store_credential
      end
      tokens = JSON.parse(credential.payload)
      failure = nil
      begin
        ProviderRegistry.fetch(account.provider).call("revoke", Provider::RevokeContext.new(tokens: tokens))
      rescue StandardError => error
        failure = error.class.name
      end

      # A rotation can commit during the revoke. Audit the original token,
      # but never change a replacement or report that it was disconnected.
      conflict = account.with_lock do
        replaced = account.credential_store_credential_id != credential.id
        stale = revision && (account.revoked? || account.updated_at.iso8601(6) != revision)
        credential.update!(revoked_at: Time.current)
        account.update!(status: "revoked") unless replaced || stale
        CredentialStore::CredentialAccessEvent.record!(credential: credential, user: user, surface: "api",
          tool_name: "connected_accounts.broker", action: "revoke", result: failure ? "failed" : "allowed",
          metadata: { provider: account.provider, provider_failure: failure })
        replaced || stale
      end
      raise InstanceWrite::Conflict if conflict

      account
    end
  end
end
