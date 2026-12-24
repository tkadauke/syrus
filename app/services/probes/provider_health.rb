module Probes
  # The provider is configured and its circuit is closed. An open circuit fails
  # the probe with the circuit's own retry time.
  class ProviderHealth < Base
    probe_name :provider_health

    def call(provider:, user: nil, provider_account: nil, **)
      AgentProviders.for(provider)
      circuit = ProviderCircuitBreaker.call(provider, include_logs: false, user: user, provider_account: provider_account)
      return passed(evidence: { provider: provider.to_s }) unless circuit.open?

      failed(:provider_circuit_open, evidence: { provider: provider.to_s, reason: circuit.reason, usage_limit: circuit.usage_limit? }, retry_at: circuit.retry_after)
    rescue AgentProviders::ConfigurationError => e
      failed(e.problem_code || :provider_not_configured, evidence: { provider: provider.to_s })
    end
  end
end
