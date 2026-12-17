module CognitumMemory
  class ConnectedAccountProvider
    class << self
      def authorization(_context)
        { authorization_kind: "personal_token", instructions: "Paste the scoped personal key from your Cognitum account." }
      end

      def exchange_code(_context)
        raise ConnectedAccounts::Provider::PermanentError, "Cognitum personal keys do not use an authorization code"
      end

      def refresh(context) = context.tokens
      def revoke(_context) = { revoked: true }

      def identity(context)
        result = Client.new(token: context.access_token).assist(intent: "Verify this Cognitum account connection.")
        { label: result.fetch("workspace_label", "Cognitum account") }
      rescue Client::AuthenticationError => error
        raise ConnectedAccounts::Provider::PermanentError, error.message
      rescue Client::Error => error
        raise ConnectedAccounts::Provider::TransientError, error.message
      end

      def validate(context)
        identity(context)
        { healthy: true, message: "ok" }
      rescue ConnectedAccounts::Provider::PermanentError => error
        { healthy: false, message: error.message }
      end
    end
  end
end
