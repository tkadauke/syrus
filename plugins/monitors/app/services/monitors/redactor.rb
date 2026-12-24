module Monitors
  # Removes secrets from every value a run stores. A value is redacted when it
  # contains a known secret, when it is a bearer token, or when it sits under a
  # key that names a secret.
  class Redactor
    MASK = "[REDACTED]".freeze
    SECRET_KEY = /(authorization|cookie|password|passwd|secret|token|api[_-]?key)/i
    BEARER = /\b(Bearer|Basic)\s+[A-Za-z0-9\-._~+\/]+=*/

    def initialize(secrets: [])
      @secrets = Array(secrets).map(&:to_s).reject { |secret| secret.length < 4 }.uniq.sort_by { |secret| -secret.length }
    end

    # The same redactor that also knows `more` secrets, such as the ones a run
    # resolved when it started.
    def with_secrets(more) = self.class.new(secrets: @secrets + Array(more))

    def redact(value, key: nil)
      return MASK if key && secret_key?(key) && !value.nil? && !value.is_a?(Hash) && !value.is_a?(Array)

      case value
      when String then redact_string(value)
      when Hash then value.to_h { |name, item| [ name, redact(item, key: name) ] }
      when Array then value.map { |item| redact(item, key: key) }
      else value
      end
    end

    private

    def secret_key?(key) = key.to_s.match?(SECRET_KEY)

    def redact_string(text)
      scrubbed = text.gsub(BEARER) { "#{Regexp.last_match(1)} #{MASK}" }
      @secrets.reduce(scrubbed) { |memo, secret| memo.gsub(secret, MASK) }
    end
  end
end
