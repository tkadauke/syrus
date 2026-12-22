class ProviderRateLimitEvidence
  OUTCOMES = %w[rate_limited rate_limit].freeze

  TEXT_PATTERNS = [
    /\b429\b/i,
    /\btoo many requests\b/i,
    /\bquota exceeded\b/i,
    /\brate[ -](?:limit(?:ed|ing)?|limited?)\b/i
  ].freeze

  # Whether the Run's typed agent outcome says the provider rate-limited it.
  # Run text and job logs are deliberately not consulted: agent tool output and
  # GitHub API `rate_limited` log rows are not provider evidence.
  def self.direct?(run)
    OUTCOMES.include?(run.agent_outcome.to_s)
  end

  # Wording match for probe output only (public host API); never for Run text.
  def self.text_match?(text)
    TEXT_PATTERNS.any? { |pattern| text.to_s.match?(pattern) }
  end
end
