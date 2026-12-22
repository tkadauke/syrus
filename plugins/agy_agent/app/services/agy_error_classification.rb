# Classifies an agy stream-json error/result event from its structured
# status fields only (`code` / `status`, top-level or nested under `error`).
# Message prose is never consulted: text written by a model or a tool can say
# anything, so it must not decide whether a run is auth-expired or exhausted.
module AgyErrorClassification
  AUTH_CODES = %w[401 UNAUTHENTICATED].freeze
  EXHAUSTED_CODES = %w[RESOURCE_EXHAUSTED].freeze
  RATE_LIMIT_CODES = %w[429].freeze

  module_function

  # => :auth, :exhausted, :rate_limit or nil
  def kind(event)
    codes = codes_for(event)
    return :auth if codes.intersect?(AUTH_CODES)
    return :exhausted if codes.intersect?(EXHAUSTED_CODES)
    return :rate_limit if codes.intersect?(RATE_LIMIT_CODES)

    nil
  end

  def codes_for(event)
    return [] unless event.is_a?(Hash)

    nested = event["error"].is_a?(Hash) ? event["error"] : {}
    [ event, nested ].flat_map { |h| [ h["code"], h["status"], h["status_code"] ] }
      .compact.map { |v| v.to_s.strip.upcase }.reject(&:empty?)
  end
end
