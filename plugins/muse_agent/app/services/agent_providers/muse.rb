module AgentProviders
  class Muse < Syrus::Host::AgentProviderBase
    include Syrus::Host::AgentProvider

    def self.provider_key = "muse"
    def self.display_name = "Muse Code"
    def self.available? = true

    def self.provider = "muse"
    def self.credential_attributes = %i[muse_api_key]
    def self.default_model = MuseInvocation.configured_model

    def self.configured_for_user?(user)
      user.muse_api_key.present?
    end

    def self.configured_for_account?(account, user:) = account.credential(:muse_api_key).present?

    def self.mcp_tool_name(tool_name, server_name:)
      normalized_server = server_name.to_s.gsub(/[^A-Za-z0-9_]/, "_")
      "mcp__#{normalized_server}__#{tool_name}"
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
      MuseInvocation.new(
        workspace_path,
        prompt: prompt,
        api_key: provider_account&.credential(:muse_api_key) || user.muse_api_key,
        log_sink: log_sink,
        runner: runner,
        timeout: timeout,
        max_model_steps: max_turns,
        model: default_model,
        muse_home: File.join(Syrus::Host::WorkflowWorkspace.data_root, "agent_homes", scope, user.id.to_s, "muse"),
        mcp_server: mcp_servers
      ).run
    end

    private

    def invoke(workspace_path:, prompt:, log_sink:, timeout:, max_turns:, mcp:, resume_session_id:, required_mcp_tools: nil,
               model: nil, workload_policy: nil, **_ignored)
      model = self.class.resolve_model(model)
      log_mcp_transport_decision!(effective_stdio_mcp_transport_decision) if mcp

      result = run_invocation(
        workspace_path: workspace_path,
        prompt: prompt,
        log_sink: log_sink,
        timeout: timeout,
        max_turns: max_turns,
        mcp: mcp,
        resume_session_id: resume_session_id,
        required_mcp_tools: required_mcp_tools,
        model: model,
        workload_policy: workload_policy
      )

      if resume_session_id.present? && context_exhausted_failure?(result)
        log_sink.call(
          "The previous Muse workflow session exhausted its context window, so Syrus is retrying this step with a fresh session.",
          kind: "system"
        )
        result = run_invocation(
          workspace_path: workspace_path,
          prompt: prompt,
          log_sink: log_sink,
          timeout: timeout,
          max_turns: max_turns,
          mcp: mcp,
          resume_session_id: nil,
          required_mcp_tools: required_mcp_tools,
          model: model,
          workload_policy: workload_policy
        )
      end

      result
    end

    def run_invocation(workspace_path:, prompt:, log_sink:, timeout:, max_turns:, mcp:, resume_session_id:,
                       required_mcp_tools:, model:, workload_policy:)
      MuseInvocation.new(
        workspace_path,
        prompt: prompt,
        api_key: credential(:muse_api_key, user: job.user.reload),
        log_sink: log_sink,
        runner: Syrus::Host::RunJob.agent_runner,
        timeout: timeout,
        session_id: resume_session_id,
        max_model_steps: max_turns,
        model: model,
        muse_home: Syrus::Host::WorkflowWorkspace.agent_home_for(workflow, provider),
        mcp_server: (mcp ? mcp_server : nil),
        required_mcp_tools: required_mcp_tools,
        env: cli_invocation_env,
        workload_policy: workload_policy
      ).run
    end

    def context_exhausted_failure?(result)
      return false unless result&.is_error

      result.outcome == MuseInvocation::CONTEXT_EXHAUSTED_OUTCOME
    end

    def mcp_server
      {
        "syrus-mcp-sidecar" => stdio_mcp_server_config
      }
    end
  end
end
