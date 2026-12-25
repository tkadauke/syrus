class ProviderUsageLimit
  OUTCOME = "provider_usage_limit".freeze
  CLASSIFICATION = "provider_usage_limit".freeze

  INCONCLUSIVE_PATTERNS = [
    /failed to refresh available models/i,
    /failed to refresh model metadata/i,
    /stream disconnected before completion/i,
    /failed to decode models response/i,
    /unknown variant [`'"]?max[`'"]?/i,
    /model(?:s)? metadata decode/i,
    /model(?:s)? schema/i
  ].freeze

  SUSPICIOUS_MODEL_WORDS = %w[
    a an and are as at available by decode direct error for from in into is job max metadata model models
    of on or response schema the this to unknown usage variant with
  ].freeze

  def self.inconclusive?(text)
    INCONCLUSIVE_PATTERNS.any? { |pattern| text.to_s.match?(pattern) }
  end

  def self.run_can_exhaust_provider?(run)
    return true if run.agent_outcome.to_s == OUTCOME
    return true if run.step.nil?

    run.step&.agentic? == true
  end

  def self.for_run?(run, text)
    return false if run.run_failure_classification&.repaired_for_circuit?
    return false if inconclusive?(text)
    return true if run.agent_outcome.to_s == OUTCOME
    return false unless run_can_exhaust_provider?(run)

    run.run_failure_classification&.classification == CLASSIFICATION
  end

  # The model is whatever the run or caller recorded as requested; it is never
  # pulled out of the provider's message text. `text` is accepted so callers
  # that still pass the failure message keep working.
  def self.extract_model(_text = nil, fallback: nil, run: nil)
    fallback.to_s.strip.presence || run&.model.to_s.strip.presence
  end

  def self.suspicious_model?(model)
    normalized = model.to_s.strip.downcase
    return true if normalized.blank?
    return true if SUSPICIOUS_MODEL_WORDS.include?(normalized)
    return true unless normalized.match?(/\A[A-Za-z0-9][A-Za-z0-9._:-]*\z/)

    false
  end

  def self.detail(provider:, model: nil, message:)
    scope = [ provider.to_s.presence&.capitalize, model.to_s.presence ].compact.join(" ")
    scope = "provider/model" if scope.blank?
    "Syrus halted work for #{scope}: usage limit or quota exhausted. #{message.to_s.strip}"
  end
end
