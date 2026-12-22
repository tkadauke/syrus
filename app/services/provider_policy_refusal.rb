# A provider declining a request under its usage policy. Only the provider's
# own structured outcome says so: an adapter reports OUTCOME when the
# provider's terminal event names a refusal.
#
# This is never inferred from what the agent wrote. A reviewer that approves
# code which "enforces refusal ... as a safety property" is not refusing
# anything, and reading prose for refusal words once failed exactly such an
# approved review as a non-retryable policy refusal.
class ProviderPolicyRefusal
  OUTCOME = "provider_policy_refusal".freeze
  CLASSIFICATION = "provider_policy_refusal".freeze

  def self.outcome?(outcome)
    outcome.to_s == OUTCOME
  end
end
