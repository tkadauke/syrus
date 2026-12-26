module ProviderProbes
  class ResultMapper
    START_FAILURE_OUTCOMES = %w[process_start_failed executable_not_found permission_denied].freeze
    TIMEOUT_PROCESS_OUTCOMES = %w[timed_out silent_timed_out].freeze

    Result = Data.define(:code, :provider_error_code, :details)

    def self.call(invocation:, tool_call:, expected_arguments:)
      return result("timeout") if invocation.timed_out || invocation.silent_timed_out || TIMEOUT_PROCESS_OUTCOMES.include?(invocation.process_outcome)
      return result("start_failed", invocation.outcome || invocation.process_outcome) if START_FAILURE_OUTCOMES.include?(invocation.outcome) || START_FAILURE_OUTCOMES.include?(invocation.process_outcome)
      return result("provider_error", provider_error_code(invocation)) unless invocation.success?
      return result("tool_not_called") if tool_call.nil?
      return result("wrong_arguments", nil, "expected" => expected_arguments, "actual" => tool_call) unless tool_call == expected_arguments

      result("passed")
    end

    def self.result(code, provider_error_code = nil, details = {})
      Result.new(code:, provider_error_code:, details:)
    end

    def self.provider_error_code(invocation)
      outcome = invocation.outcome.to_s
      return outcome if outcome.present? && outcome != "success"

      invocation.process_outcome.presence || "unknown"
    end
    private_class_method :result, :provider_error_code
  end
end
