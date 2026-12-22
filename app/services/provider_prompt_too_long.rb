# A provider rejecting a request because the prompt exceeded the model's
# context budget. Only the provider adapter names this, from the provider's
# own structured error; it is never inferred from what the agent wrote.
class ProviderPromptTooLong
  OUTCOME = "provider_prompt_too_long".freeze
  CLASSIFICATION = "provider_prompt_too_long".freeze

  def self.outcome?(outcome)
    outcome.to_s == OUTCOME
  end
end
