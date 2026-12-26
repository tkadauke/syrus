# Classifies a `codex exec --json` turn.failed / error event from structured
# data only. The event carries a message string (or sometimes a Hash); the only
# structure in it is the upstream API error body, which Codex embeds as JSON:
#
#   {"type":"error","status":401,"error":{"type":"...","code":"...","message":"..."}}
#   unexpected status 401 Unauthorized: {"error":{"code":"token_expired", ...}}
#
# We parse that JSON and read `type`, `code` and `status`. The prose in
# `message` is never inspected: anything without a recognised structured
# signal stays a generic failure.
class CodexErrorClassifier
  USAGE_LIMIT_CODES = %w[usage_limit_reached insufficient_quota usage_not_included].freeze
  AUTH_CODES = %w[token_expired token_invalidated invalid_api_key authentication_error unauthorized].freeze
  MODEL_CODES = %w[model_not_found unsupported_model model_not_supported].freeze
  CONTENT_CODES = %w[cyber_policy content_policy_violation content_filter].freeze
  PROMPT_TOO_LONG_CODES = %w[context_length_exceeded context_window_exceeded].freeze

  # Returns a provider outcome string, or nil when no structured signal matches.
  def self.outcome_for(raw)
    new(raw).outcome
  end

  def initialize(raw)
    @raw = raw
  end

  def outcome
    bodies = error_bodies
    identifiers = bodies.flat_map { |body| [ body["type"], body["code"] ] }.map { |v| v.to_s.downcase }
    statuses = bodies.map { |body| body["status"] || body["status_code"] }.map(&:to_s)

    return Syrus::Host::ProviderUsageLimit::OUTCOME if (identifiers & USAGE_LIMIT_CODES).any?
    return Syrus::Host::ProviderAuthFailure::OUTCOME if (identifiers & AUTH_CODES).any? || statuses.include?("401")
    return Syrus::Host::ProviderModelUnsupported::OUTCOME if (identifiers & MODEL_CODES).any?
    return Syrus::Host::ProviderContentRefusals.outcome if (identifiers & CONTENT_CODES).any?
    return Syrus::Host::ProviderPromptTooLong::OUTCOME if (identifiers & PROMPT_TOO_LONG_CODES).any?
    return "server_error" if statuses.any? { |status| status.to_i >= 500 }

    nil
  end

  private

  # Every Hash in the parsed payload that can describe the error: the payload
  # itself and its nested "error" object(s).
  def error_bodies
    payload = parse(@raw)
    return [] unless payload.is_a?(Hash)

    bodies = [ payload ]
    nested = payload["error"]
    nested = parse(nested) if nested.is_a?(String)
    bodies << nested if nested.is_a?(Hash)
    bodies
  end

  def parse(value)
    return value if value.is_a?(Hash)
    return nil unless value.is_a?(String)

    parse_json(value) || parse_json(value[/\{.*\}/m])
  end

  def parse_json(text)
    return nil if text.blank?

    parsed = JSON.parse(text)
    parsed.is_a?(Hash) ? parsed : nil
  rescue JSON::ParserError
    nil
  end
end
