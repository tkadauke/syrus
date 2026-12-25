module AgentProviders
  class Codex < Syrus::Host::AgentProviderBase
    include Syrus::Host::AgentProvider

    def self.provider_key = "codex"
    # Every agentic step on this provider spawns the `codex` CLI.
    def self.worker_environment_check = %w[codex --version]
    def self.display_name = "Codex"
    def self.available?   = true

    def self.provider = "codex"
    def self.default_model = CodexInvocation.configured_model
    def self.credential_attributes = %i[codex_api_key codex_auth_json codex_auth_mode]

    def self.configured_for_user?(user)
      attr = {
        "api_key" => :codex_api_key,
        "chatgpt_login" => :codex_auth_json
      }[user.codex_auth_mode]
      attr ? user.public_send(attr).present? : false
    end

    def self.configured_for_account?(account, user:)
      mode = account.credential(:codex_auth_mode)
      credential = { "api_key" => :codex_api_key, "chatgpt_login" => :codex_auth_json }[mode]
      credential && account.credential(credential).present?
    end

    def self.mcp_tool_name(tool_name, server_name:)
      "#{server_name}.#{tool_name}"
    end

    # Rough categorical capability metadata for a future routing-rule
    # system -- not exact pricing/token data. Mirrors the identifiers
    # CodexInvocation accepts via `model =` in config.toml.
    def self.available_models
      [
        Syrus::Host::AgentProvider::ModelInfo.new(
          id: "gpt-5.6-sol", display_name: "GPT-5.6 Sol",
          context_window: :large, cost_tier: :high
        ),
        Syrus::Host::AgentProvider::ModelInfo.new(
          id: "gpt-5.5", display_name: "GPT-5.5",
          context_window: :large, cost_tier: :high
        ),
        Syrus::Host::AgentProvider::ModelInfo.new(
          id: "gpt-5.2-codex", display_name: "GPT-5.2 Codex",
          context_window: :large, cost_tier: :medium
        ),
        Syrus::Host::AgentProvider::ModelInfo.new(
          id: "gpt-5.1-codex-mini", display_name: "GPT-5.1 Codex Mini",
          context_window: :standard, cost_tier: :low
        )
      ]
    end

    def self.evidence_reset_at(evidence)
      snapshot = evidence&.details&.dig("snapshot") || {}
      windows = [
        snapshot["primary"],
        snapshot["secondary"],
        snapshot.dig("spend_control", "individual_limit"),
        *Array(snapshot["additional_rate_limits"]).flat_map { |entry| [ entry["primary"], entry["secondary"] ] }
      ].compact
      reset_values = windows.filter_map { |window| window["reset_at"].presence }
      return if reset_values.blank?

      Time.zone.parse(reset_values.min) + Syrus::Host::ProviderQuotaReset::RETRY_BUFFER
    rescue ArgumentError, TypeError
      nil
    end

    def self.false_positive_evidence?(evidence)
      Syrus::Host::ProviderAvailabilityEvidence.false_positive_codex_usage_limit?(
        evidence.details&.dig("message"),
        model: evidence.model
      )
    end

    def self.suppress_usage_limit_run?(run, model:, observed_at:)
      Syrus::Host::ProviderAvailabilityEvidence.suppressed_by_positive_after?(
        user: run.user,
        provider: provider_key,
        account_id: run.provider_account&.public_id || Syrus::Host::CodexAccountScope.for_user(run.user),
        model: model,
        observed_at: observed_at
      )
    end

    def self.ignore_model_for_positive_evidence?(model)
      Syrus::Host::ProviderUsageLimit.suspicious_model?(model)
    end

    def self.usage_signal_account_id(user)
      user.default_provider_account(provider_key)&.public_id || Syrus::Host::CodexAccountScope.for_user(user)
    end

    def self.usage_snapshot(user:, evidence:)
      user.codex_usage_snapshot || {}
    end

    def self.usage_status(user:, evidence:)
      user.codex_usage_status.presence || evidence&.status
    end

    def self.usage_observed_at(user:, evidence:)
      user.codex_usage_observed_at&.iso8601 || evidence&.observed_at&.iso8601
    end

    def self.availability_evidence_observed_at(user:, latest_evidence:)
      latest_evidence&.observed_at || user.codex_usage_observed_at
    end

    def self.refresh_stale_usage!(user:, provider_account: nil, now: Time.current)
      mode = provider_account&.credential(:codex_auth_mode) || user.codex_auth_mode
      return unless mode == "chatgpt_login"
      probe_options = { now: now }
      probe_options[:provider_account] = provider_account if provider_account
      return unless CodexUsageProbe.stale?(user, **probe_options)

      refresh_options = { user: user }
      refresh_options[:provider_account] = provider_account if provider_account
      CodexUsageProbe.refresh_for(**refresh_options)
    end

    def self.refresh_usage!(user:, provider_account: nil, force: false)
      options = { user: user, force: force }
      options[:provider_account] = provider_account if provider_account
      CodexUsageProbe.refresh_for(**options)
    end

    # The provider's probe (Syrus::Host::ProviderProbes): its real one-shot
    # start with the probe's tiny prompt and MCP server.
    def self.probe(request, workspace_path:, user:, runner:, log_sink:, provider_account: nil)
      Syrus::Host::ProviderProbes.run_one_shot(
        self, request, workspace_path: workspace_path, user: user, runner: runner,
                       log_sink: log_sink, provider_account: provider_account
      )
    end

    def self.invoke_one_shot(workspace_path:, user:, runner:, scope:, prompt:, log_sink:, timeout:, max_turns:, mcp_servers: nil, provider_account: nil)
      codex_home = File.join(Syrus::Host::WorkflowWorkspace.data_root, "agent_homes", scope, user.id.to_s, "codex")
      codex_auth = CodexAuth.new(user: user, provider_account: provider_account, codex_home: codex_home)
      auth = CodexAuth.with_refresh_lock(user: user, provider_account: provider_account) { codex_auth.prepare! }
      begin
        CodexInvocation.new(
          workspace_path,
          prompt: prompt,
          api_key: auth.api_key,
          log_sink: log_sink,
          runner: runner,
          timeout: timeout,
          codex_home: codex_home,
          mcp_servers:
        ).run
      ensure
        codex_auth.persist_updated_auth_json
        CodexUsageProbe.refresh_for(user: user) if user.codex_auth_mode == "chatgpt_login"
      end
    end

    private

    def invoke(workspace_path:, prompt:, log_sink:, timeout:, mcp:, resume_session_id:,
              model: nil, effort_level: nil, workload_policy: nil, **_ignored)
      log_mcp_transport_decision!(effective_stdio_mcp_transport_decision) if mcp

      invoke_with_auth(
        workspace_path: workspace_path,
        prompt: prompt,
        log_sink: log_sink,
        timeout: timeout,
        mcp: mcp,
        resume_session_id: resume_session_id,
        model: model,
        effort_level: effort_level,
        workload_policy: workload_policy
      )
    end

    def invoke_with_auth(workspace_path:, prompt:, log_sink:, timeout:, mcp:, resume_session_id:,
                         model: nil, effort_level: nil, workload_policy: nil)
      codex_home = Syrus::Host::WorkflowWorkspace.agent_home_for(workflow, provider)
      codex_auth = CodexAuth.new(user: job.user, provider_account: provider_account, codex_home: codex_home)
      auth = if provider_account
        CodexAuth.with_refresh_lock(user: job.user, provider_account: provider_account) { codex_auth.prepare! }
      else
        CodexAuth.with_refresh_lock(user: job.user) { codex_auth.prepare! }
      end

      begin
        CodexInvocation.new(
          workspace_path,
          prompt: prompt,
          api_key: auth.api_key,
          log_sink: log_sink,
          runner: Syrus::Host::RunJob.agent_runner,
          timeout: timeout,
          codex_home: codex_home,
          mcp_server: (mcp ? mcp_server : nil),
          resume_session_id: resume_session_id,
          resume_transcript_jsonl: resume_transcript_jsonl(resume_session_id),
          model: model,
          effort_level: effort_level,
          env: cli_invocation_env,
          workload_policy: workload_policy
        ).run
      ensure
        codex_auth.persist_updated_auth_json
        CodexUsageProbe.refresh_for(user: job.user) if job.user.codex_auth_mode == "chatgpt_login"
      end
    end

    def mcp_server
      stdio_mcp_server_config
    end

    def resume_transcript_jsonl(session_id)
      Syrus::Host::AgentSessionStore.transcript_for(provider: provider, session_id: session_id, job: job)
    end
  end
end
