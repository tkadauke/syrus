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

    # A temporary disable can expire at any point while a run is waiting or
    # executing. Placement must therefore reserve the step's capabilities for
    # the whole run, even when the step is disabled at the instant we check.
    def self.temporarily_disabled?(step)
      return false unless step["enabled"] == false
      return false if step["disabled_until"].nil?

      Time.iso8601(step["disabled_until"].to_s)
      true
    rescue ArgumentError
      false
    end
  end
end
