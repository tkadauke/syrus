module ProviderProbes
  # Maps what a provider probe produced to its typed result. Everything it
  # reads is structured: the provider's outcome code, exit status, timeout flag
  # and the tool calls the probe's MCP server recorded. It never reads agent
  # or error text.
  class Classifier
    Verdict = Data.define(:result, :code)

    RESULTS = %w[passed start_failed tool_not_called wrong_arguments timeout provider_error].freeze

    # Outcomes that mean the provider could not begin the turn at all.
    START_FAILED_OUTCOMES = %w[
      process_start_failed
      mcp_sidecar_failed
      provider_not_configured
    ].freeze
    # A command that could not be executed or was not found.
    COULD_NOT_START_EXIT_STATUSES = [ 126, 127 ].freeze
    COULD_NOT_START_CODE = "command_not_started".freeze
    UNKNOWN_ERROR_CODE = "provider_failure".freeze

    # calls: the argument hashes the probe tool recorded; expected: the
    # arguments the prompt required.
    def self.call(outcome:, calls:, expected:) = new(outcome:, calls:, expected:).call

    def initialize(outcome:, calls:, expected:)
      @outcome = outcome
      @calls = Array(calls)
      @expected = expected
    end

    def call
      return verdict("passed") if matched?
      return verdict("timeout") if @outcome.timed_out
      return verdict("start_failed", start_failed_code) if could_not_start?
      return verdict("provider_error", error_code) unless @outcome.success
      return verdict("tool_not_called") if @calls.empty?

      verdict("wrong_arguments")
    end

    private

    def verdict(result, code = nil) = Verdict.new(result:, code:)

    def matched? = @calls.any? { |arguments| arguments == @expected }

    def could_not_start?
      START_FAILED_OUTCOMES.include?(@outcome.outcome) ||
        COULD_NOT_START_EXIT_STATUSES.include?(@outcome.exit_status)
    end

    def start_failed_code
      START_FAILED_OUTCOMES.include?(@outcome.outcome) ? @outcome.outcome : COULD_NOT_START_CODE
    end

    # The Problem code the provider's outcome maps to everywhere else in
    # Syrus; an outcome with no declared mapping keeps its own value.
    def error_code
      Steps::Base::AGENT_RESULT_PROBLEM_CODES[@outcome.outcome] || @outcome.outcome.presence || UNKNOWN_ERROR_CODE
    end
  end
end
