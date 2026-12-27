require "time"

module Monitors
  # Canonical comparison for an existing disable's expiry. Removing an expiry
  # extends a temporary disable indefinitely; adding one to a permanent disable
  # shortens it. Callers may supply normalized ISO 8601 strings or Time values.
  module DisableExpiry
    def self.extended?(before, after)
      return false if before.nil?
      return true if after.nil?

      normalize(after) > normalize(before)
    end

    def self.normalize(value) = value.is_a?(String) ? Time.iso8601(value) : value
    private_class_method :normalize
  end
end
