module Admin
  class CapabilitySurfaceRegistry
    SurfaceDecision = Data.define(:surface, :status, :reason, :sources) do
      def exposed? = status == "exposed"

      def to_h
        {
          surface: surface,
          status: status,
          reason: reason,
          sources: sources
        }
      end
    end

    Capability = Data.define(:key, :sources, :decisions) do
      def decision_for(surface)
        decisions.fetch(surface.to_sym)
      end

      def to_h
        {
          key: key,
          sources: sources,
          surfaces: decisions.transform_values(&:to_h)
        }
      end
    end

    SURFACES = %i[user_api admin_api cli mcp].freeze

    USER_API_PENDING_ACTION_REASON = "PendingAction execution is intentionally not exposed through the user API.".freeze
    CLI_PENDING_ACTION_REASON = "PendingAction execution has no direct CLI invocation contract yet.".freeze
    ADMIN_API_PENDING_ACTION_REASON = "This PendingAction requires chat context and cannot be invoked through the generic admin API endpoint.".freeze
    MCP_PENDING_ACTION_REASON = "This PendingAction has no static McpToolRegistry exposure yet; any dynamic or future MCP exposure must be registered explicitly.".freeze
    WORKFLOW_MCP_REASON = "Workflow-agent capability only; no user API, admin API, or CLI invocation contract is registered.".freeze
    COWORKER_MCP_REASON = "Coworker-chat capability only; no user API, admin API, or CLI invocation contract is registered.".freeze
    MCP_TOOL_CAPABILITY_ALIASES = {
      "admin_maintenance_tasks" => "admin_maintenance_task",
      "spawn_chats" => "spawn_chat",
      "accept_insight" => "accept_insights",
      "dismiss_insight" => "dismiss_insights",
      "retire_insight" => "retire_insights",
      "request_workflow_outcome_override" => "workflow_outcome_override"
    }.freeze

    STATIC_CAPABILITIES = {
      unland_job: {
        sources: {
          user_api: [
            { source: "user_api", name: "GET /api/v1/app/jobs/:id/unland" },
            { source: "user_api", name: "POST /api/v1/app/jobs/:id/unland" }
          ]
        },
        decisions: {
          admin_api: { status: "not_exposed", reason: "The admin API exposure is supplied by its registered PendingAction." },
          cli: { status: "not_exposed", reason: "No CLI command is registered for Job unlanding." },
          mcp: { status: "not_exposed", reason: "The MCP exposure is supplied by its registered tool." }
        }
      },
      unland_epic: {
        sources: {
          user_api: [
            { source: "user_api", name: "GET /api/v1/app/epics/:id/unland" },
            { source: "user_api", name: "POST /api/v1/app/epics/:id/unland" }
          ]
        },
        decisions: {
          admin_api: { status: "not_exposed", reason: "The admin API exposure is supplied by its registered PendingAction." },
          cli: { status: "not_exposed", reason: "No CLI command is registered for Epic unlanding." },
          mcp: { status: "not_exposed", reason: "The MCP exposure is supplied by its registered tool." }
        }
      },
      override_job_planned_execution: {
        sources: {
          user_api: [
            { source: "user_api", name: "POST /api/v1/app/jobs/:job_id/override_planned_execution" }
          ]
        },
        decisions: {
          admin_api: { status: "not_exposed", reason: "The admin API exposure is supplied by its registered PendingAction." },
          cli: { status: "not_exposed", reason: "No CLI command is registered for placement overrides." },
          mcp: { status: "not_exposed", reason: "The MCP exposure is supplied by its registered tool." }
        }
      },
      personal_api_token: {
        sources: {
          user_api: [
            { source: "user_api", name: "POST /api/v1/app/desktop/api_token" },
            { source: "user_api", name: "POST /api/v1/app/credentials/api_tokens" },
            { source: "user_api", name: "POST /api/v1/app/credentials/api_tokens/:id/rotate" },
            { source: "user_api", name: "DELETE /api/v1/app/credentials/api_tokens/:id" },
            { source: "user_api", name: "POST /api/v1/app/credentials/rotate_api_token" },
            { source: "user_api", name: "DELETE /api/v1/app/credentials/revoke_api_token" }
          ],
          cli: [
            { source: "cli", name: "Authorization: Bearer <api_token>" }
          ]
        },
        decisions: {
          admin_api: { status: "not_exposed", reason: "Personal API token lifecycle belongs to the user API, not the instance-admin API." },
          mcp: { status: "not_exposed", reason: "MCP uses scoped invocation credentials instead of durable personal API tokens." }
        }
      },
      workflow_outcome_override: {
        sources: {
          user_api: [
            { source: "user_api", name: "GET /api/v1/app/jobs/:job_id/workflow_outcome_overrides" },
            { source: "user_api", name: "POST /api/v1/app/jobs/:job_id/workflow_outcome_overrides" }
          ]
        },
        decisions: {
          admin_api: { status: "not_exposed", reason: "The admin API exposure is supplied by its registered PendingAction." },
          cli: { status: "not_exposed", reason: "No CLI command is registered for workflow outcome overrides." },
          mcp: { status: "not_exposed", reason: "The MCP exposure is supplied by its registered request tool." }
        }
      }
    }.freeze

    PENDING_ACTION_CAPABILITIES = %w[
      admin_cleanup_workspace
      admin_clear_github_cache
      admin_kill_process
      admin_mysql_kill_query
      admin_maintenance_task
      admin_pause_polling
      admin_pause_runs
      admin_pause_user_scheduling
      admin_reap_stale_runs
      admin_refresh_installations
      admin_retry_step
      admin_unpause_polling
      admin_unpause_runs
      admin_unpause_user_scheduling
      accept_insights
      adopt_current_pr_head
      answer_agent_question
      apply_permission_preset
      approve_job
      archive_epic
      authorized_tool_call
      base_refresh_retry_job
      cancel_job
      cancel_authorization_request
      cancel_stale_work
      check_job_mergeability
      clear_provider_circuit
      close_job
      close_job_successfully
      complete_implement_step
      coworker_permission_request
      coworker_permission_revocation
      coworker_tool_call
      create_coworker
      create_permission_lease
      create_repo_document
      delegate_issue
      delete_design_doc
      delete_repo_document
      deny_permission
      dismiss_insights
      emergency_land
      escalate_coworker_grants
      fire_scheduled_task_now
      force_fail_job
      force_landing_recheck
      force_rebase
      detach_job
      force_state_transition
      grant_permission
      hold_job
      hold_job_relaunches
      eject_train_member
      rebuild_merge_train
      local_tool_call
      manual_agentic_run
      mark_ci_repair_noop
      monitor_acknowledge
      monitor_create
      monitor_investigate
      monitor_pause
      monitor_resume
      monitor_run_now
      monitor_update
      mutate_provider_routing_rules
      override_landing_blocker_once
      override_job_planned_execution
      pause_landing_queue
      poll_job_feedback
      rebase_job
      reconcile_job_state
      reenqueue_work
      repair_queue_affinity
      reset_job
      reopen_epic_and_attach_job
      reopen_job
      repair_provider_circuit_evidence
      replace_pr_branch_with_workflow_output
      revoke_permission
      revoke_permission_lease
      retire_insights
      retire_terminal_work_unit
      rerun_ci_repair
      restack_epic
      resume_landing_queue
      retry_from_current_pr_branch
      retry_job
      run_visual_review
      run_visual_diff
      schedule_recurring
      spawn_chat
      spawn_coworker_chat
      spawn_syrus_chat
      submit_chat_feedback
      submit_coding_changes
      unapprove_job
      wake_landing_queue
      wake_provider_admission
      workflow_outcome_override
    ].freeze

    WORKFLOW_MCP_CAPABILITIES = %w[
      ask_user_question
      patch_workflow
      propose_job
      report_cannot_proceed
      run_target_prepare
      submit_adversarial_review
      submit_security_review
      submit_artifact
      submit_job_metadata
      submit_report
      submit_summary
      submit_test_plan
      submit_visual_artifact
      submit_visual_review
    ].freeze

    COWORKER_MCP_CAPABILITIES = %w[
      chat.message_owner
      chats.read_shared
      code.read
      coworker.message
      ops.read_logs
      syrus.jobs
      syrus.propose_job
      syrus.read_jobs
    ].freeze

    # Admin-only coworker environment lifecycle actions. They are reachable on
    # the admin API through the generic PendingAction endpoint, and the
    # coworkers plugin invokes them from its own admin-gated environment actions
    # route; core registers no user API, CLI, or MCP contract for them.
    COWORKER_ENVIRONMENT_ACTION_CAPABILITIES = %w[
      approve_coworker_environment_publication
      deny_coworker_environment_publication
      rebuild_coworker_environment
      reconcile_coworker_environment
      reset_coworker_environment
      reverify_coworker_environment
      revoke_coworker_environment
      rollback_coworker_environment
      terminate_coworker_environment_executions
    ].freeze
    COWORKER_ENVIRONMENT_ACTION_DECISIONS = {
      user_api: { status: "not_exposed", reason: "No core user API endpoint; the coworkers plugin invokes this admin-only PendingAction from its own environment actions route." },
      cli: { status: "not_exposed", reason: "No CLI command is registered for coworker environment lifecycle actions." },
      mcp: { status: "not_exposed", reason: "Coworker environment lifecycle actions are operator decisions with no MCP tool exposure." }
    }.freeze

    EXPLICIT_SURFACE_DECISIONS = begin
      decisions = {}

      PENDING_ACTION_CAPABILITIES.each do |key|
        decisions[key] = {
          user_api: { status: "not_exposed", reason: USER_API_PENDING_ACTION_REASON },
          admin_api: { status: "not_exposed", reason: ADMIN_API_PENDING_ACTION_REASON },
          cli: { status: "not_exposed", reason: CLI_PENDING_ACTION_REASON },
          mcp: { status: "not_exposed", reason: MCP_PENDING_ACTION_REASON }
        }
      end

      WORKFLOW_MCP_CAPABILITIES.each do |key|
        decisions[key] ||= {}
        %i[user_api admin_api cli].each do |surface|
          decisions[key][surface] = { status: "not_exposed", reason: WORKFLOW_MCP_REASON }
        end
      end

      COWORKER_MCP_CAPABILITIES.each do |key|
        decisions[key] ||= {}
        %i[user_api admin_api cli].each do |surface|
          decisions[key][surface] = { status: "not_exposed", reason: COWORKER_MCP_REASON }
        end
      end

      COWORKER_ENVIRONMENT_ACTION_CAPABILITIES.each do |key|
        decisions[key] ||= {}
        decisions[key].merge!(COWORKER_ENVIRONMENT_ACTION_DECISIONS)
      end

      STATIC_CAPABILITIES.each do |key, definition|
        decisions[key.to_s] ||= {}
        decisions[key.to_s].merge!(definition.fetch(:decisions, {}))
      end

      decisions.transform_values(&:freeze).freeze
    end

    class << self
      def capabilities(**kwargs)
        new(**kwargs).capabilities
      end

      def coverage_gaps(**kwargs)
        new(**kwargs).coverage_gaps
      end

      def descriptor_gaps(**kwargs)
        new(**kwargs).descriptor_gaps
      end

      def descriptor_coverage
        Permissions::CapabilityRegistryValidator.for_application.coverage
      end

      def permission_profiles
        Permissions::PermissionProfiles.all.map(&:to_h)
      end

      def tool_set_bundles
        Permissions::ToolSetBundles.all.map(&:to_h)
      end

      def validate_descriptors!
        Permissions::CapabilityRegistryValidator.for_application.validate!
      end
    end

    def initialize(mcp_entries: McpToolRegistry.entries, pending_action_classes: nil, explicit_decisions: EXPLICIT_SURFACE_DECISIONS)
      @mcp_entries = mcp_entries
      @pending_action_classes = pending_action_classes
      @explicit_decisions = static_explicit_decisions.deep_merge(explicit_decisions.deep_symbolize_keys)
    end

    def capabilities
      capability_keys.map do |key|
        Capability.new(
          key: key,
          sources: sources_for(key),
          decisions: decisions_for(key)
        )
      end
    end

    def coverage_gaps
      capabilities.flat_map do |capability|
        SURFACES.filter_map do |surface|
          decision = capability.decisions[surface]
          next if decision && decision.reason.present?

          {
            capability: capability.key,
            surface: surface,
            sources: capability.sources
          }
        end
      end
    end

    def descriptor_gaps
      mcp_entries.filter_map do |entry|
        descriptor = entry.respond_to?(:descriptor) ? entry.descriptor : nil
        next if descriptor

        { tool_name: entry.tool_name, surface: entry.surface, missing: %i[descriptor effects defaults role_decisions] }
      end
    end

    private

    attr_reader :mcp_entries, :pending_action_classes, :explicit_decisions

    def capability_keys
      (static_capability_sources.keys + mcp_capability_sources.keys + pending_action_sources.keys).uniq.sort
    end

    def sources_for(key)
      (
        static_capability_sources.fetch(key, {}).values.flatten +
          mcp_capability_sources.fetch(key, []) +
          pending_action_sources.fetch(key, [])
      ).sort_by { |source| [ source.fetch(:source), source.fetch(:name) ] }
    end

    def decisions_for(key)
      SURFACES.index_with do |surface|
        exposed = exposed_sources_for(key, surface)
        if exposed.any?
          SurfaceDecision.new(surface: surface, status: "exposed", reason: "Registered by #{exposed.map { |source| source.fetch(:source) }.uniq.to_sentence}.", sources: exposed)
        elsif (decision = explicit_decisions.dig(key.to_sym, surface))
          SurfaceDecision.new(surface: surface, status: decision.fetch(:status).to_s, reason: decision.fetch(:reason).to_s, sources: [])
        end
      end
    end

    def exposed_sources_for(key, surface)
      return static_capability_sources.dig(key, surface) || [] if static_capability_sources.key?(key) && static_capability_sources.dig(key, surface).present?
      return mcp_capability_sources.fetch(key, []) if surface == :mcp
      return admin_api_pending_action_sources_for(key) if surface == :admin_api

      []
    end

    def static_capability_sources
      @static_capability_sources ||= STATIC_CAPABILITIES.transform_values do |definition|
        definition.fetch(:sources, {}).transform_keys(&:to_sym).transform_values do |sources|
          sources.map(&:symbolize_keys)
        end
      end.transform_keys(&:to_s)
    end

    def static_explicit_decisions
      STATIC_CAPABILITIES.transform_values { |definition| definition.fetch(:decisions, {}) }
        .transform_keys(&:to_sym)
        .deep_symbolize_keys
    end

    def admin_api_pending_action_sources_for(key)
      sources = pending_action_sources.fetch(key, [])
      return [] if sources.empty? || api_blocked_pending_action?(key, sources)

      sources.map do |source|
        source.merge(
          source: "admin_api",
          name: "/api/v1/admin/pending_actions/invoke",
          action_key: key
        )
      end
    end

    def api_blocked_pending_action?(key, sources)
      sources.any? { |source| !source.fetch(:api_invokable) }
    end

    def mcp_capability_sources
      @mcp_capability_sources ||= mcp_entries.each_with_object({}) do |entry, index|
        mcp_capability_keys_for(entry).each do |key|
          index[key] ||= []
          index[key] << {
            source: "mcp",
            name: entry.tool_name,
            surface: entry.surface,
            mutation: entry.mutation,
            admin_only: entry.admin_only,
            descriptor: entry.respond_to?(:descriptor) ? entry.descriptor&.to_h : nil
          }
        end
      end
    end

    def mcp_capability_keys_for(entry)
      [
        (entry.capability unless mirrored_coworker_entry?(entry)),
        pending_action_capability_for(entry.tool_name)
      ].compact.map(&:to_s).uniq
    end

    def mirrored_coworker_entry?(entry)
      entry.surface == :coworker && mcp_entries.any? do |candidate|
        candidate.surface == :chat && candidate.tool_name == entry.tool_name
      end
    end

    def pending_action_capability_for(tool_name)
      key = tool_name.to_s
      aliased_key = MCP_TOOL_CAPABILITY_ALIASES[key]
      return aliased_key if aliased_key && pending_action_sources.key?(aliased_key)
      return key if pending_action_sources.key?(key)

      nil
    end

    def pending_action_sources
      @pending_action_sources ||= resolved_pending_action_classes.each_with_object({}) do |klass, index|
        key = klass.action_key.to_s
        index[key] ||= []
        index[key] << {
          source: "pending_action",
          name: klass.name,
          admin_only: klass.admin_only?,
          requires_chat_session: klass.requires_chat_session?,
          api_invokable: klass.api_invokable?,
          api_invocation_blocked_reason: klass.api_invocation_blocked_reason
        }
      end
    end

    def resolved_pending_action_classes
      return pending_action_classes if pending_action_classes

      load_pending_action_classes
      PendingActions::REGISTRY.values
    end

    def load_pending_action_classes
      pending_action_paths.each do |path|
        require_dependency path
      end
    end

    def pending_action_paths
      Rails.root.glob("app/services/pending_actions/*.rb")
        .concat(Syrus::PluginRoots.default.plugin_directories.flat_map { |dir| dir.glob("app/services/pending_actions/*.rb") })
        .reject { |path| path.basename.to_s == "base.rb" }
        .sort
    end
  end
end
