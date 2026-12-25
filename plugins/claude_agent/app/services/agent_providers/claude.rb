require "tempfile"

module AgentProviders
  class Claude < Syrus::Host::AgentProviderBase
    include Syrus::Host::AgentProvider

    SESSION_ID_PATTERN = /\A[A-Za-z0-9_-]+\z/
    DEFAULT_MODEL = "claude-sonnet-4-6".freeze

    def self.provider_key = "claude"
    # Every agentic step on this provider spawns the `claude` CLI.
    def self.worker_environment_check = %w[claude --version]
    def self.display_name = "Claude Code"
    def self.available?   = true

    def self.provider = "claude"
    def self.default_model = DEFAULT_MODEL
    def self.credential_attributes = %i[claude_oauth_token]

    def self.configured_for_user?(user)
      user.claude_oauth_token.present?
    end

    def self.configured_for_account?(account, user:) = account.credential(:claude_oauth_token).present?

    def self.mcp_tool_name(tool_name, server_name:)
      "mcp__#{server_name}__#{tool_name}"
    end

    # Rough categorical capability metadata for a future routing-rule
    # system -- not exact pricing/token data. Mirrors the identifiers
    # ClaudeInvocation accepts via `--model`.
    def self.available_models
      [
        Syrus::Host::AgentProvider::ModelInfo.new(
          id: "claude-opus-4-7", display_name: "Claude Opus 4.7",
          context_window: :large, cost_tier: :high
        ),
        Syrus::Host::AgentProvider::ModelInfo.new(
          id: "claude-sonnet-4-6", display_name: "Claude Sonnet 4.6",
          context_window: :large, cost_tier: :medium
        ),
        Syrus::Host::AgentProvider::ModelInfo.new(
          id: "claude-haiku-4-5-20251001", display_name: "Claude Haiku 4.5",
          context_window: :standard, cost_tier: :low
        )
      ]
    end

    def self.evidence_reset_at(evidence)
      snapshot = evidence&.details&.dig("snapshot") || {}
      minutes = [
        snapshot["session_reset_minutes"],
        snapshot["weekly_reset_minutes"]
      ].compact.min
      return if minutes.blank?

      evidence.observed_at + Float(minutes).minutes + Syrus::Host::ProviderQuotaReset::RETRY_BUFFER
    rescue ArgumentError, TypeError
      nil
    end

    def self.usage_windows(snapshot, observed_at:, now:)
      [
        [ "five_hour", "5h", snapshot["session_pct"], snapshot["session_reset_minutes"] ],
        [ "weekly", "weekly", snapshot["weekly_pct"], snapshot["weekly_reset_minutes"] ]
      ].each_with_object({}) do |(key, label, used_percent, reset_minutes), memo|
        next if used_percent.blank?

        memo[key] = {
          label: label,
          remaining_percent: (100.0 - used_percent.to_f).clamp(0.0, 100.0).round(1),
          used_percent: used_percent,
          reset_at: reset_time_from_minutes(reset_minutes, observed_at: observed_at, now: now)
        }.compact
      end
    end

    def self.reset_time_from_minutes(minutes, observed_at:, now:)
      return if minutes.blank?

      ((observed_at || now) + Float(minutes).minutes).iso8601
    rescue ArgumentError, TypeError
      nil
    end

    def self.refresh_stale_usage!(user:, provider_account: nil, now: Time.current)
      provider_account ||= user.default_provider_account(provider_key)
      token = provider_account&.credential(:claude_oauth_token) || user.claude_oauth_token
      return unless token.present?
      return unless ClaudeUsageProbe.stale?(user, provider_account: provider_account, now: now)

      options = { user: user }
      options[:provider_account] = provider_account if provider_account
      ClaudeUsageProbe.refresh_for(**options)
    end

    def self.refresh_usage!(user:, provider_account: nil, force: false)
      token = provider_account&.credential(:claude_oauth_token) || user.claude_oauth_token
      return unless token.present?

      options = { user: user, force: force }
      options[:provider_account] = provider_account if provider_account
      ClaudeUsageProbe.refresh_for(**options)
    end

    def session_capture(result)
      capture = super
      return nil unless capture
      return capture if capture.transcript_jsonl.present?
      session_id = normalized_session_id(result.session_id)
      return missing_session_capture(result) unless session_id

      path = Syrus::Host::ProviderSession.canonical_path_for(
        home: ENV.fetch("HOME"),
        cwd: workspace.path,
        session_id: session_id
      )

      if File.exist?(path)
        SessionCapture.new(
          provider: provider,
          session_id: result.session_id,
          transcript_jsonl: File.read(path),
          missing_message: nil
        )
      else
        SessionCapture.new(
          provider: provider,
          session_id: result.session_id,
          transcript_jsonl: nil,
          missing_message: "[agent_session] no JSONL at #{path} - session continuation won't be available for this Run"
        )
      end
    end

    private

    def normalized_session_id(session_id)
      normalized = session_id.to_s
      return unless normalized.match?(SESSION_ID_PATTERN)

      normalized
    end

    def missing_session_capture(result)
      SessionCapture.new(
        provider: provider,
        session_id: result.session_id,
        transcript_jsonl: nil,
        missing_message: "[agent_session] invalid Claude session id - session continuation won't be available for this Run"
      )
    end

    def invoke(workspace_path:, prompt:, log_sink:, timeout:, max_turns:, mcp:, resume_session_id:,
              required_mcp_tools: nil, disallowed_tools: nil, model: nil, effort_level: nil, workload_policy: nil)
      on_session_id = ->(sid) { @run.update_columns(live_session_id: sid) rescue nil }
      if mcp
        decision = mcp_transport_decision
        log_mcp_transport_decision!(decision) if decision

        with_mcp_config(decision) do |mcp_config_path|
          invoke_claude(workspace_path: workspace_path,
                        prompt: prompt,
                        log_sink: log_sink,
                        timeout: timeout,
                        max_turns: max_turns,
                        mcp_config: mcp_config_path,
                        resume_session_id: resume_session_id,
                        required_mcp_tools: required_mcp_tools,
                        disallowed_tools: disallowed_tools,
                        model: model,
                        effort_level: effort_level,
                        on_session_id: on_session_id, workload_policy: workload_policy)
        end
      else
        invoke_claude(workspace_path: workspace_path,
                      prompt: prompt,
                      log_sink: log_sink,
                      timeout: timeout,
                      max_turns: max_turns,
                      mcp_config: nil,
                      resume_session_id: resume_session_id,
                      required_mcp_tools: required_mcp_tools,
                      disallowed_tools: disallowed_tools,
                      model: model,
                      effort_level: effort_level,
                      on_session_id: on_session_id, workload_policy: workload_policy)
      end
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
      Tempfile.create([ "syrus-one-shot-mcp", ".json" ]) do |config|
        config.write(JSON.generate(mcpServers: mcp_servers))
        config.flush
        ClaudeInvocation.new(
          workspace_path,
          prompt: prompt,
          oauth_token: provider_account&.credential(:claude_oauth_token) || user.claude_oauth_token,
          log_sink: log_sink,
          runner: runner,
          timeout: timeout,
          max_turns: max_turns,
          mcp_config: (config.path if mcp_servers.present?)
        ).run
      end
    ensure
      ClaudeUsageProbe.refresh_for(user: user) if user.claude_oauth_token.present?
    end

    def invoke_claude(workspace_path:, prompt:, log_sink:, timeout:, max_turns:, mcp_config:, resume_session_id:,
                      required_mcp_tools: nil, disallowed_tools: nil, model: nil, effort_level: nil,
                      on_session_id: ->(_) { }, workload_policy: nil)
      invocation_user = job.user.reload
      ClaudeInvocation.new(
        workspace_path,
        prompt: prompt,
        oauth_token: credential(:claude_oauth_token, user: invocation_user),
        log_sink: log_sink,
        runner: Syrus::Host::RunJob.agent_runner,
        timeout: timeout,
        max_turns: max_turns,
        mcp_config: mcp_config,
        resume_session_id: resume_session_id,
        required_mcp_tools: required_mcp_tools,
        disallowed_tools: disallowed_tools,
        model: model,
        effort_level: effort_level,
        env: cli_invocation_env,
        on_session_id: on_session_id,
        workload_policy: workload_policy
      ).run
    ensure
      ClaudeUsageProbe.refresh_for(user: invocation_user) if invocation_user&.claude_oauth_token.present?
    end

    # Per-Run mcp.json tempfile so claude knows how to reach our
    # sidecar. `alwaysLoad: true` (claude-code v2.1.121+) skips
    # tool-search deferral and keeps `mcp__syrus__submit_summary`
    # in the agent's active tool list at all times, including on
    # `--resume`d sessions, where claude was otherwise routing MCP
    # tools through the deferred catalog and the resumed agent
    # couldn't find them. Server key MUST match the binary basename
    # (`syrus-mcp-sidecar`) because claude-code derives resumed MCP
    # tool prefixes from the binary basename -- kept as the config key
    # for the persistent/http entry too, for the same reason (see
    # ClaudeInvocation#required_mcp_tools_update, which looks up this
    # exact name in claude's init event regardless of transport).
    def with_mcp_config(decision = nil)
      if decision&.persistent?
        with_persistent_mcp_config(decision) { |path| yield path }
      else
        with_stdio_mcp_config { |path| yield path }
      end
    end

    def with_stdio_mcp_config
      Tempfile.create([ "syrus-mcp-#{@run.id}-", ".json" ]) do |f|
        env = sidecar_env
        f.write({
          mcpServers: {
            "syrus-mcp-sidecar" => {
              type: "stdio",
              command: sidecar_command,
              args: sidecar_args,
              env: env,
              alwaysLoad: true
            }
          }
        }.to_json)
        f.flush
        log_mcp_config!(path: f.path, env: env)
        yield f.path
      end
    end

    # Points claude at PersistentMcpDaemon's HTTP transport instead of
    # spawning a stdio subprocess. The signed McpInvocationContext token
    # travels as a header (not `_meta` -- claude builds the JSON-RPC body
    # itself, so there's no config surface to set `_meta` directly); the
    # daemon bridges the header into `_meta` on its side (see
    # PersistentMcpDaemon#inject_invocation_context).
    def with_persistent_mcp_config(decision)
      Tempfile.create([ "syrus-mcp-#{@run.id}-", ".json" ]) do |f|
        url = persistent_mcp_url(decision)
        token = mint_invocation_context_token(decision)
        f.write({
          mcpServers: {
            "syrus-mcp-sidecar" => {
              type: "http",
              url: url,
              headers: { Syrus::Host::PersistentMcpDaemon::INVOCATION_CONTEXT_HEADER => token },
              alwaysLoad: true
            }
          }
        }.to_json)
        f.flush
        log_persistent_mcp_config!(path: f.path, url: url)
        yield f.path
      end
    end

    def persistent_mcp_url(decision)
      path = decision.mcp_path.presence || Syrus::Host::PersistentMcpDaemon::MCP_PATH
      "http://#{Syrus::Host::PersistentMcpDaemon.host}:#{Syrus::Host::PersistentMcpDaemon.port}#{path}"
    end

    def log_mcp_config!(path:, env:)
      Syrus::Host::JobLog.append!(
        run: @run,
        kind: "system",
        chunk: "[mcp_config] server=syrus-mcp-sidecar command=#{sidecar_command} args=#{sidecar_args.join(' ')} alwaysLoad=true path=#{path} stderr=#{Syrus::Host::McpSidecarLog.path_for(@run.id)} env_keys=#{env.keys.sort.join(',')}"
      )
    rescue StandardError => e
      Rails.logger.warn("[AgentProviders::Claude] failed to log MCP config for Run ##{@run.id}: #{e.class}: #{e.message}")
    end

    def log_persistent_mcp_config!(path:, url:)
      Syrus::Host::JobLog.append!(
        run: @run,
        kind: "system",
        chunk: "[mcp_config] server=syrus-mcp-sidecar transport=persistent url=#{url} alwaysLoad=true path=#{path}"
      )
    rescue StandardError => e
      Rails.logger.warn("[AgentProviders::Claude] failed to log persistent MCP config for Run ##{@run.id}: #{e.class}: #{e.message}")
    end
  end
end
