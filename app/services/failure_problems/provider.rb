module FailureProblems
  # Problems an agent provider declares from its own state, with no text to
  # read. A provider raises AgentProviders::ConfigurationError with a
  # `problem_code:` it chose where the failure happened (a lock it could not
  # take, a credential it found missing); this module is the closed set of
  # codes that may be declared that way, so a provider plugin names a code
  # without reaching into the Problem vocabulary.
  module Provider
    extend FailureProblems::SourceParser
    module_function

    DECLARATIONS = { "codex_login_refresh_busy" => :login_refresh_busy }.freeze
    LEGACY_AUTH_PATTERN = /Failed to refresh token:.*token_expired/i
    LEGACY_PROMPT_TOO_LONG_PATTERN = /ran out of room in the model's context window/i
    LEGACY_TRANSIENT_PATTERN = /service unavailable/i

    # The Problem a provider's declared code stands for, or nil for a code this
    # module does not list.
    def for_code(code, evidence = {})
      method = DECLARATIONS[code.to_s]
      public_send(method, evidence) if method
    end

    # The provider's login-refresh lock was held by another run for the whole
    # wait. The login itself is not at fault.
    def login_refresh_busy(evidence = {})
      FailureProblems.declare(:codex_login_refresh_busy, evidence)
    end

    # Compatibility for Runs recorded before provider adapters persisted their
    # typed outcome. New Runs are decided by agent_outcome; this source parser
    # is the only place the old provider prose is interpreted.
    def legacy_for_run(run)
      return FailureProblems.declare(:provider_auth_expired, {}, provenance: :text_fallback) if
        run.run_diagnostic&.error_message.to_s.match?(LEGACY_AUTH_PATTERN)

      system_text = run.job_logs.where(kind: "system").reorder(sequence: :desc).limit(200).pluck(:chunk).join("\n")
      return FailureProblems.declare(:provider_prompt_too_long, {}, provenance: :text_fallback) if
        system_text.match?(LEGACY_PROMPT_TOO_LONG_PATTERN)
      return FailureProblems.declare(:provider_transient, {}, provenance: :text_fallback) if
        run.run_diagnostic&.error_message.to_s.match?(LEGACY_TRANSIENT_PATTERN)

      nil
    end
  end
end
