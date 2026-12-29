module CredentialStore
  # Resolves the credential handles a typed deploy plan names (`credentials:` on
  # the plan) for the deploy step. The lease goes through the Broker as the
  # deploy Run, so scope, surface, revocation, expiry and the `credential.exec`
  # opt-in are enforced and every use is audited like any other raw-wrapper use.
  # The secret is returned to the deploy step only; it never reaches a plan,
  # `.syrus.yml`, the Job log or artifacts.
  class DeployCredentialEcosystem
    TOOL_NAME = "credential.exec".freeze
    PURPOSE = "typed deploy credential".freeze

    class << self
      def database_connections(context)
        return if context.consumer.blank?

        DatabaseConnections.new(context) if CredentialStore.enabled?
      end

      def key = :credential_store
      def display_name = "Credential Store"

      # Non-secret metadata for the active, non-expired credentials the acting
      # operator can manage, for the admin plugin settings credential dropdown.
      # Never returns payload material.
      def list_credentials(context)
        return nil if context.user.nil?

        relation = ManagementAuthorization.new(context.user).visible_scope
          .where(revoked_at: nil)
          .where("expires_at IS NULL OR expires_at > ?", Time.current)
        type = context.credential_type.to_s.strip.presence
        relation = relation.where(credential_type: type) if type
        relation.order(Arel.sql("LOWER(name) ASC"), :id).map do |credential|
          {
            id: credential.id,
            name: credential.name,
            credential_type: credential.credential_type,
            scope: credential.scope_type,
            description: credential.description
          }
        end
      end

      def deploy_credential(context)
        handle = context.handle.to_s.strip
        return nil if handle.empty? || context.run.nil?

        tool_context = Syrus::Host::ToolContext.from_run(context.run)
        credential = Broker.resolve_credential!(context: tool_context, credential_ref: handle)
        secret = nil
        Broker.with_credential_payload(
          context: tool_context,
          credential: credential.id,
          type: credential.credential_type,
          purpose: context.purpose.presence || PURPOSE,
          tool_name: TOOL_NAME,
          # Where the deploy sends the secret, so a credential restricted to
          # URLs is checked against it. Without one, a URL-restricted token
          # could never be leased for a deploy.
          target: context.url.present? ? { url: context.url } : {}
        ) { |payload, _metadata| secret = payload.to_s.dup }
        secret
      rescue Broker::NotFound
        nil
      rescue Broker::Error => e
        raise Syrus::Host::CapabilityValidationError, "credential #{handle.inspect}: #{e.message}"
      end
    end
  end
end
