module Permissions
  # Refuses an operation when its durable permission rules cannot be read.
  # Callers may safely retry because no protected operation has started.
  class RulesUnavailable < StandardError
    def initialize
      super("Permission rules are temporarily unavailable. Retry the operation.")
    end

    def retryable? = true
  end
end
