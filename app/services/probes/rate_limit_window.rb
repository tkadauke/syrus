module Probes
  # The provider's rate-limit or usage-limit window has reset: its circuit is
  # not held open by a limit that names a time to retry.
  class RateLimitWindow < Base
    probe_name :rate_limit_window

    def call(provider:, user: nil, provider_account: nil, **)
      circuit = ProviderCircuitBreaker.call(provider, include_logs: false, user: user, provider_account: provider_account)
      limited = circuit.open? && (circuit.usage_limit? || circuit.retry_after.present?)
      return passed(evidence: { provider: provider.to_s }) unless limited

      failed(:rate_limit_window_open, evidence: { provider: provider.to_s, usage_limit: circuit.usage_limit? }, retry_at: circuit.retry_after)
    end
  end
end
