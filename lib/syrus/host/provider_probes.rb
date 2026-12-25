module Syrus
  module Host
    # How an agent provider plugin offers a probe: a real start of its agent
    # with a tiny fixed prompt and a required MCP tool call. Core builds the
    # Request and classifies the Outcome; the plugin only runs its own start
    # path and reports what that start returned as structured values.
    module ProviderProbes
      # What core asks a provider to run. `mcp_servers` is the same hash shape
      # `invoke_one_shot` takes; it exposes the one tool the prompt names.
      Request = Data.define(:prompt, :mcp_servers, :timeout, :max_turns)

      # The structured end state of one provider start: no output text.
      # `outcome` is the provider's typed outcome code (for example
      # `process_start_failed` or a ProviderAuthFailure::OUTCOME); `success`
      # is the invocation's own success verdict.
      Outcome = Data.define(:success, :timed_out, :outcome, :exit_status, :process_outcome)

      # Outcome a provider reports when it refuses to start because the
      # requesting user has no credentials for it.
      NOT_CONFIGURED_OUTCOME = "provider_not_configured".freeze

      class << self
        # Builds an Outcome from an agent invocation result (the value every
        # provider's invoke_one_shot returns).
        def outcome_from(result)
          Outcome.new(
            success: result.success? ? true : false,
            timed_out: (result.timed_out || result.silent_timed_out) ? true : false,
            outcome: result.outcome.presence,
            exit_status: result.exit_status,
            process_outcome: result.process_outcome.presence
          )
        end

        # Whether the provider has credentials for this user (or the given
        # account), so a probe of an unconfigured provider reports it as such
        # instead of starting a CLI that cannot sign in.
        def configured?(provider_class, user:, provider_account: nil)
          return provider_class.configured_for_user?(user) unless provider_account

          provider_class.configured_for_account?(provider_account, user: user)
        end

        # Runs a provider's one-shot start path for a probe request. Providers
        # call this from their `probe` hook with their own `invoke_one_shot`.
        def run_one_shot(provider_class, request, scope: "provider-probe", **options)
          return not_configured_outcome unless configured?(provider_class, user: options.fetch(:user), provider_account: options[:provider_account])

          result = provider_class.invoke_one_shot(
            scope: scope, prompt: request.prompt, timeout: request.timeout, max_turns: request.max_turns,
            mcp_servers: request.mcp_servers, **options
          )
          outcome_from(result)
        end

        def not_configured_outcome
          Outcome.new(success: false, timed_out: false, outcome: NOT_CONFIGURED_OUTCOME, exit_status: nil, process_outcome: nil)
        end
      end
    end
  end
end
