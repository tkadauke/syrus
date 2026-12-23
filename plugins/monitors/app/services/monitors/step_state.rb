require "time"

module Monitors
  # The effective enabled state of a step in a saved definition. A version is
  # immutable, so a disable that has expired is never written back; it reads
  # as enabled instead.
  module StepState
    def self.enabled?(step, now: Time.current)
      return true unless step["enabled"] == false

      expiry = step["disabled_until"]
      return false if expiry.nil?

      Time.iso8601(expiry.to_s) <= now
    rescue ArgumentError
      false
    end
  end
end
