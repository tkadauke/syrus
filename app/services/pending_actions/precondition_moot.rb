module PendingActions
  # Raised when a repair was valid when proposed but an intervening write made
  # its effect unnecessary or unsafe before confirmation.
  class PreconditionMoot < StandardError
    attr_reader :reason_code

    def initialize(message, reason_code: nil)
      @reason_code = reason_code&.to_s
      super(message)
    end
  end
end
