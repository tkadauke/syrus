module PendingActions
  class PreconditionMoot < ArgumentError
    attr_reader :reason_code

    def initialize(message, reason_code: "precondition_moot")
      @reason_code = reason_code.to_s
      super(message)
    end
  end
end
