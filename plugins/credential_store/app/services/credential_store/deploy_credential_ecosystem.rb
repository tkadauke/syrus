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
      def key = :credential_store
      def display_name = "Credential Store"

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
