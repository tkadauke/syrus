module Steps
  # Generic host step for plugin-supplied review-note generation.
  # Core owns the workflow slot and agent invocation; plugins own the prompt,
  # MCP tool set, persistence, and later review-tab rendering.
  # Providers that request this step must expose their required submission
  # tools in the same run MCP context, and the agent must call them even for an
  # empty result.
  class PostImplementationReview < Base
    include ReviewGate
    TURN_BUDGET = 25

    def call
      workspace.setup
      active_providers = providers
      if active_providers.empty?
        if workflow.artifact("post_implementation_review_retry").present?
          raise CannotProceed, "no enabled provider is available to retry post-implementation review"
        end

        log("[post_implementation_review] no enabled providers requested review notes - skipping")
        return
      end

      run.update!(prompt: prompt_for(active_providers)) if run.prompt.blank?
      tools = required_mcp_tools_for(active_providers)
      workflow.set_artifact!("post_implementation_review_context", {
        "provider_classes" => active_providers.map { |provider| provider.respond_to?(:name) ? provider.name : provider.class.name }.compact_blank,
        "required_mcp_tools" => tools,
        "run_id" => run.id,
        "step_id" => step.id
      })
      log("invoking agent for post_implementation_review step (#{workflow.slug})")

      run_agent(
        prompt: run.prompt,
        max_turns: TURN_BUDGET,
        required_mcp_tools: tools.presence,
        enforce_required_mcp_tools: tools.present?
      )

      resolve_retried_warning!
    end

    private

    def resolve_retried_warning!
      warning_id = workflow.artifact("post_implementation_review_retry").to_h["warning_id"]
      return if warning_id.blank?

      warning = job.workflow_warnings.find_by(id: warning_id, kind: "post_implementation_review_failed")
      return unless warning&.pending?

      warning.update!(
        state: "dismissed",
        evidence: warning.evidence.to_h.merge(
          "resolution" => "retry_succeeded",
          "resolved_at" => Time.current.iso8601,
          "retry_workflow_id" => workflow.id,
          "retry_run_id" => run.id
        )
      )
    end

    def providers
      Syrus::Plugin::ReviewContributions.contributions(:post_implementation_review_providers).select do |provider|
        result = Syrus::PluginInvocation.call(
          extension_point: :post_implementation_review_provider, provider:, operation: :review_needed?, on_decline: false
        ) { provider.review_needed?(job: job, trigger_kind: workflow.trigger_kind) }
        Syrus::PluginInvocation.value(result)
      end
    end

    def prompt_for(active_providers)
      sections = active_providers.flat_map do |provider|
        result = Syrus::PluginInvocation.call(
          extension_point: :post_implementation_review_provider, provider:, operation: :prompt_sections, on_decline: []
        ) { provider.prompt_sections(job: job, workflow: workflow, run: run) }
        Array(Syrus::PluginInvocation.value(result))
      end.map(&:to_s).reject(&:blank?)

      if sections.empty?
        <<~PROMPT.strip
          Review the final implementation diff and call the required plugin MCP tool(s) with any review notes.
          If there are no notable ranges, submit an empty result through the plugin tool instead of changing files.
        PROMPT
      else
        sections.join("\n\n")
      end
    end

    def required_mcp_tools_for(active_providers)
      active_providers.flat_map do |provider|
        Array(provider.required_mcp_tools(job: job, workflow: workflow, run: run))
      rescue StandardError => e
        log("[post_implementation_review] #{provider}.required_mcp_tools failed: #{e.class}: #{e.message}")
        []
      end.map(&:to_s).reject(&:blank?).uniq
    end

    def parent_session_id
      return nil if agent_resume_disabled?

      explicit_parent_session_id || implementation_session_id || super
    end

    def implementation_session_id
      latest_succeeded_run_for(%w[implement respond])&.provider_session&.session_id
    end
  end
end
