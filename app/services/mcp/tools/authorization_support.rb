module Mcp::Tools
  # Resource scoping convention for chat MCP tools:
  # - Jobs: scope through Job.visible_to(current_user), further restricted by context.allowed_job_ids when set.
  # - Epics: scope through Epic.accessible_to(current_user).
  # - Workflows and Runs: join through jobs visible to current_user; further restricted
  #   by allowed_workflow_ids / allowed_run_ids.
  # - ChatSessions: scoped through current_user.accessible_chat_sessions, further
  #   restricted by allowed_chat_session_ids. Admin only changes whether a
  #   soft-deleted session the caller participates in is included.
  #
  # allowed_*_ids are nil by default (no additional restriction beyond the
  # resource's base authorization scope).
  # They are populated by the McpToolContext when the surface restricts resource access —
  # for example, the future AGENT_INSIGHT role limits reads to a declared set of jobs.
  module AuthorizationSupport
    class AuthorizationError < StandardError; end

    # Ownership/visibility failures stay opaque: the refusal never says whether
    # the record exists or why it cannot be read.
    class NotAccessible < AuthorizationError; end

    module ToolDispatch
      def call(*args, server_context: nil, **kwargs, &block)
        call_context = server_context&.dup
        Mcp::Tools::AuthorizationSupport.with_server_context(call_context) do
          gate = Mcp::Tools::AuthorizationSupport.authorization_gate(self, call_context, kwargs)
          return gate if gate

          super(*args, server_context: call_context, **kwargs, &block)
        end
      rescue Mcp::Tools::AuthorizationSupport::AuthorizationError => error
        error.is_a?(Mcp::Tools::AuthorizationSupport::NotAccessible) ? Mcp::Tools.not_authorized : Mcp::Tools.not_authorized(reason: error.message)
      end
    end

    class << self
      # The three pre-call checks. Every registered tool now carries this
      # layer (NY9), including tools called with a context they cannot use;
      # building the context then raises before the tool runs. Fail closed
      # with the same tool error the tool itself would return, rather than
      # letting the exception escape -- an authorization error still maps to
      # not_authorized in ToolDispatch#call.
      def authorization_gate(tool, server_context, arguments)
        # A tool may refuse a target outside the caller's own access before
        # any approval is requested: the operator should never be asked to
        # approve a call that can only fail as not_authorized.
        tool.preflight_authorization!(arguments) if tool.respond_to?(:preflight_authorization!)
        pending_scheduled_authorization(tool, server_context, arguments) ||
          pending_coworker_approval(tool, server_context, arguments) ||
          pending_actor_approval(tool, server_context, arguments)
      rescue AuthorizationError
        raise
      rescue Permissions::RulesUnavailable
        Mcp::Tools.permission_rules_unavailable
      rescue ActiveRecord::ActiveRecordError
        Mcp::Tools.permission_rules_unavailable
      rescue StandardError => e
        Mcp::Tools.exception_response(e)
      end

      def current_server_context
        Thread.current[:mcp_tools_authorization_server_context]
      end

      def current_mcp_context
        Thread.current[:mcp_tools_tool_context]
      end

      def with_server_context(server_context)
        previous_ctx     = current_server_context
        previous_mcp_ctx = current_mcp_context
        Thread.current[:mcp_tools_authorization_server_context] = server_context
        Thread.current[:mcp_tools_tool_context] = nil  # cleared; built lazily on first access
        yield
      ensure
        Thread.current[:mcp_tools_authorization_server_context] = previous_ctx
        Thread.current[:mcp_tools_tool_context] = previous_mcp_ctx
      end

      def pending_coworker_approval(tool, server_context, arguments)
        context = McpToolContext.from_server_context(server_context)
        return unless context.role.in?([ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ])

        tool_name = McpToolRegistry.tool_name_for(tool)
        execution_arguments = arguments
        if context.agent_actor&.respond_to?(:permission_arguments_for)
          arguments = context.agent_actor.permission_arguments_for(tool_name, arguments)
        end
        server_context.delete(:coworker_job_autonomy_refusal)
        server_context.delete(:coworker_job_autonomy_shadow)
        descriptor = Mcp::CoworkerToolCatalog.resolve(tool, chat_session: context.chat_session)
        raise AuthorizationError, "tool is not available to coworkers" unless descriptor
        return if context.agent_actor&.authorizes_own_chat_read?(tool_name, arguments)
        # A confirmed replay (PendingActions::AuthorizedToolCall) carries the
        # invocation the operator approved; autonomy already decided to ask,
        # and asking again turned the confirmation into a no-op that opened
        # another request (F165). The claim itself is verified below.
        unless server_context[:authorized_invocation_id].present?
          if autonomous_coworker_job_action?(tool, context, server_context, arguments)
            enforce_coworker_policy_without_generic_request(context:, server_context:, descriptor:, arguments:)
            return
          end
          if server_context[:coworker_job_autonomy_shadow]
            return create_coworker_pending_action(context:, server_context:, descriptor:, arguments:,
              execution_arguments:, always_pending: true)
          end
          if server_context[:coworker_job_autonomy_refusal].present?
            return create_coworker_pending_action(context:, server_context:, descriptor:, arguments:,
              execution_arguments:, always_pending: true)
          end
        end
        if descriptor.ungated
          audit_essential!(context, coworker_capability_descriptor(descriptor), arguments)
          return
        end
        if approval_effect_backed?(descriptor)
          enforce_coworker_policy_without_generic_request(context:, server_context:, descriptor:, arguments:)
          return
        end
        return if claimed_invocation_authorizes?(descriptor, context, server_context, arguments)

        protected_path = protected_coworker_workspace_path?(context, descriptor, arguments)
        create_coworker_pending_action(context:, server_context:, descriptor:,
          arguments:, execution_arguments:, always_pending: protected_path)
      end

      def autonomous_coworker_job_action?(tool, context, server_context, arguments)
        actor = context.agent_actor
        return false unless actor&.respond_to?(:job_autonomy)

        tool_name = McpToolRegistry.tool_name_for(tool)
        job_id = arguments[:job_id]
        job = Job.visible_to(context.user).find_by(id: job_id) if job_id.present?
        return false if job_id.present? && !job
        # A tool that names its target repository (propose_job's repo:) is
        # authorized against that repository, not the chat's: a rule scoped to
        # one repository let the coworker file into another (F164).
        repository = job&.repository || if arguments.key?(:repo) && context.chat_session
          ProposalToolSupport.resolve_repository(context.chat_session, arguments[:repo])
                                        else
          context.chat_session&.repository
                                        end
        return false unless repository

        decision = actor.job_autonomy.authorize(tool_name:, repository:, job:)
        if decision.shadow?
          server_context[:coworker_job_autonomy_shadow] = {
            "tool_name" => tool_name, "rule_id" => decision.rule.id, "coworker_id" => actor.id,
            "job_id" => job&.id, "repository_id" => repository.id,
            "predicted_decision" => decision.predicted_decision,
            "evidence" => decision.evidence, "guardrail_outcomes" => decision.guardrail_outcomes
          }.compact.freeze
          server_context[:coworker_job_autonomy_refusal] = decision.reason if decision.reason.present?
          return false
        end
        unless decision.allowed?
          if decision.rule.present? && decision.reason.present?
            server_context[:coworker_job_autonomy_refusal] = decision.reason
          end
          return false
        end

        server_context[:coworker_job_autonomy] = {
          "tool_name" => tool_name, "rule_id" => decision.rule.id,
          "coworker_id" => actor.id, "job_id" => job&.id, "repository_id" => repository.id,
          "evidence" => decision.evidence, "guardrail_outcomes" => decision.guardrail_outcomes
        }.compact.freeze
        true
      end

      def coworker_job_autonomy_context(server_context)
        server_context[:coworker_job_autonomy]
      end

      def complete_autonomous_pending_action!(pending_action, server_context, job:)
        authorization = coworker_job_autonomy_context(server_context)
        return false unless authorization

        pending_action.confirm!(user: server_context.fetch(:chat_session).user)
        actor = McpToolContext.from_server_context(server_context).agent_actor
        actor.record_job_autonomy!(authorization:, job:) if actor&.respond_to?(:record_job_autonomy!)
        true
      end

      def pending_actor_approval(tool, server_context, arguments)
        context = McpToolContext.from_server_context(server_context)
        return if context.role.in?([ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ])

        # The chat descriptor describes chat authority; run-surface tools resolve
        # through their own enforcement and must not be judged by it.
        return unless context.chat?

        # A plugin-provided chat tool has no core registry entry: the sidecar
        # builds it from a tool-set definition and hangs the descriptor on the
        # tool itself. Resolving only through the registry made this gate
        # `return` for every one of those tools -- and return *open*, while the
        # coworker gate beside it refused the same call outright for want of a
        # descriptor. A coworker chat and an operator chat differ in whose
        # rules apply, never in whether a tool is gated at all, so resolve a
        # descriptor the same way for both and let its policy decide what to
        # ask -- which for a number of read-only plugin tools is still `ask`,
        # because that is what they registered, and a regular chat was simply
        # never enforcing it.
        entry = McpToolRegistry.entry_for(tool)
        descriptor = entry&.descriptor || declared_capability_descriptor(tool)
        return unless descriptor
        if descriptor.essential? || entry&.ungated
          audit_essential!(context, descriptor, arguments)
          return
        end
        # Local command/file effects have their own canonical evaluator and
        # resumable local_tool_call boundary inside the tool. Do not create a
        # second generic request in front of that same decision.
        return if context.role == AgentRole::CHAT_LOCAL && Permissions::LocalModeActions.covers?(McpToolRegistry.tool_name_for(tool))
        # A tool whose result is itself a PendingAction already stops at the
        # established operator-confirmation boundary. Wrapping that tool call
        # in another authorization request hides its preflight and creates a
        # redundant approval before the real action can even be reviewed. A
        # rule's deny (the user's own, or a non-delegable ceiling) still
        # refuses here instead of producing a card the user could confirm
        # (formal/SyrusModel/AskNeverApproves.lean,
        # chat_pending_action_ignores_deny). A deny with no deciding rule -- an
        # unresolvable resource, a role default -- stays the tool's to explain.
        if pending_action_tool?(tool)
          decision = Permissions::AuthorizationRequest.new(context:, descriptor:, arguments:).decision
          raise AuthorizationError, "permission policy denies this operation" if decision.deny? && decision.decisive_rule
          return
        end
        if claimed_actor_invocation_authorizes?(descriptor, context, server_context, arguments, tool)
          mark_actor_invocation_authorized!(server_context, descriptor, arguments, tool)
          return
        end

        result = Permissions::AuthorizationRequest.new(
          context:, descriptor:, arguments:, purpose: "Invoke #{McpToolRegistry.tool_name_for(tool)}",
          action: "authorized_tool_call",
          payload: {
            "tool_name" => McpToolRegistry.tool_name_for(tool), "arguments" => arguments.stringify_keys,
            "tool_set_bundle" => descriptor.tool_set_bundle,
            "run_id" => context.run&.id, "origin_message_id" => server_context[:current_message]&.id,
            "approval_policy" => context.interactive ? "inline" : "queue", "approval_inbox" => true,
            "actor" => approval_actor(context.agent_actor || context.user)
          }.compact
        ).call
        if result.reused_result
          return MCP::Tool::Response.new([ { type: "text", text: result.reused_result } ])
        end
        if result.request.nil?
          mark_actor_invocation_authorized!(server_context, descriptor, arguments, tool)
          return
        end

        request = result.request
        request.checkpoint_authorization!(payload: {
          tool_name: McpToolRegistry.tool_name_for(tool), arguments: arguments,
          invocation_fingerprint: request.authorization_items.first.invocation_fingerprint
        })
        server_context[:current_message]&.update_columns(pending_action_id: request.id)
        Mcp::Tools.success(
          pending_action_id: request.id,
          authorization_status: "waiting", requested_durations: request.authorization_items.first.requested_durations,
          tool_set_bundle: descriptor.tool_set_bundle,
          message: I18n.t("server.permissions.coworker_request_waiting")
        )
      end

      # The sidecar attaches this to every tool it builds from a plugin
      # tool-set definition; core tools carry their descriptor on the registry
      # entry instead. Either way the gate wants the same object.
      def declared_capability_descriptor(tool)
        return unless tool.respond_to?(:capability_descriptor)

        tool.capability_descriptor
      end

      def protected_coworker_workspace_path?(context, descriptor, arguments)
        return false unless descriptor.capability == "workspace.files"

        rules = context.agent_actor&.permission_rules&.rules || PermissionRule.none
        protected_paths = rules.where(capability: [ "workspace.files", "workspace.files@v1" ]).flat_map do |rule|
          Array(rule.constraints["confirm_paths"])
        end.filter_map do |path|
          normalized_coworker_workspace_path(path)
        end
        requested_paths = [ arguments[:path], arguments[:source], arguments[:destination] ].compact.filter_map do |path|
          normalized_coworker_workspace_path(path)
        end
        (protected_paths & requested_paths).any?
      end

      def enforce_coworker_policy_without_generic_request(context:, server_context:, descriptor:, arguments:)
        capability_descriptor = if descriptor.tool
          McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool == descriptor.tool }&.descriptor
        else
          Permissions::CapabilityDescriptorAdapter.for_plugin_definition(descriptor.definition)
        end
        raise AuthorizationError, "tool has no permission descriptor" unless capability_descriptor

        result = Permissions::CoworkerAuthorizationRequest.new(
          context:, descriptor: capability_descriptor, arguments:,
          purpose: "Invoke #{descriptor.tool_name}", request_on_ask: false
        ).call
        return unless result.decision.allow?

        server_context[:permission_authorization] = {
          "tool_name" => descriptor.tool_name,
          "invocation_fingerprint" => Permissions::InvocationFingerprint.call(
            descriptor: capability_descriptor, arguments:
          )
        }.freeze
      end

      def normalized_coworker_workspace_path(path)
        candidate = Pathname.new(path.to_s)
        return if candidate.absolute?

        clean = candidate.cleanpath
        return if clean.to_s == ".." || clean.each_filename.first.in?([ "..", ".git" ])

        clean.to_s
      rescue ArgumentError
        nil
      end

      # approval_effect skips the generic ask because the tool's only mutation
      # is creating the owner's confirmation card. A core tool's flag comes
      # from McpToolRegistry. A plugin definition's flag is a bare claim, so it
      # is honoured only when the plugin registers the pending action the tool
      # creates, under the tool's name ("Plugin-contributed capabilities cannot
      # bypass the evaluator"). The card must be the tool's own plugin's: a tool
      # named after core's or another plugin's card would otherwise skip the
      # ask with no card of its own.
      def approval_effect_backed?(descriptor)
        return false unless descriptor.approval_effect
        return true if descriptor.tool
        return false unless PendingActions.registered?(descriptor.tool_name)

        owner = descriptor.provider && Syrus::PluginRegistry.plugin_name_for(descriptor.provider)
        owner.present? && PendingActions.owning_plugin(descriptor.tool_name) == owner.to_s
      end

      def pending_coworker_plugin_approval(tool_name, capability, server_context, arguments, always_pending: false, action: "coworker_tool_call")
        context = McpToolContext.from_server_context(server_context)
        return unless context.role.in?([ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ])

        descriptor = Mcp::CoworkerToolCatalog.resolve(tool_name, chat_session: context.chat_session)
        raise AuthorizationError, "tool is not available to coworkers" unless descriptor&.capability.to_s == capability.to_s
        return if claimed_invocation_authorizes?(descriptor, context, server_context, arguments)

        create_coworker_pending_action(context:, server_context:, descriptor:, arguments:, always_pending:, action:)
      end

      def create_coworker_pending_action(context:, server_context:, descriptor:, arguments:, execution_arguments: arguments,
        always_pending: false, action: "coworker_tool_call")
        capability_descriptor = if descriptor.tool
          McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool == descriptor.tool }&.descriptor
        else
          Permissions::CapabilityDescriptorAdapter.for_plugin_definition(descriptor.definition)
        end
        raise AuthorizationError, "tool has no permission descriptor" unless capability_descriptor

        result = Permissions::CoworkerAuthorizationRequest.new(
          context:, descriptor: capability_descriptor, arguments:,
          purpose: "Invoke #{descriptor.tool_name}",
          force_request: always_pending,
          action: action,
          payload: {
            "tool_name" => descriptor.tool_name,
            "arguments" => execution_arguments.stringify_keys,
            "run_id" => context.run&.id,
            "origin_message_id" => server_context[:current_message]&.id,
            "approval_policy" => "queue",
            "approval_inbox" => true,
            "autonomy_refusal_reason" => server_context[:coworker_job_autonomy_refusal],
            "actor" => approval_actor(context.agent_actor)
          }.compact
        ).call
        if result.reused_result
          return MCP::Tool::Response.new([ { type: "text", text: result.reused_result } ])
        end
        return unless result.request

        action = result.request
        shadow = server_context.delete(:coworker_job_autonomy_shadow)
        context.agent_actor.record_job_autonomy_shadow!(authorization: shadow, pending_action: action) if
          shadow && context.agent_actor&.respond_to?(:record_job_autonomy_shadow!)
        server_context[:current_message]&.update_columns(pending_action_id: action.id)
        Mcp::Tools.success(
          pending_action_id: action.id,
          approval_policy: "queue",
          message: I18n.t("server.permissions.coworker_request_waiting")
        )
      end

      # Essential operations still go through the permission system: the
      # evaluator classifies the call, notes any rule it overrides, and the
      # decision is audited. Nothing here can create a request, consult a
      # lease or refuse the call.
      def audit_essential!(context, descriptor, arguments)
        return unless descriptor&.essential? && context.user

        Permissions::Management.new(context.user).authorize(
          descriptor:, role: context.role, resource_scope: descriptor.resource_scope_for(arguments), arguments:,
          context: { role: context.role, user_id: context.user.id, agent_actor: context.agent_actor,
            chat_session_id: context.chat_session&.id, job_id: context.job&.id, run_id: context.run&.id }.compact
        )
      rescue StandardError => error
        Rails.logger.warn("[AuthorizationSupport] essential audit failed: #{error.class}: #{error.message}")
        nil
      end

      def coworker_capability_descriptor(descriptor)
        if descriptor.tool
          McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool == descriptor.tool }&.descriptor
        elsif descriptor.definition
          Permissions::CapabilityDescriptorAdapter.for_plugin_definition(descriptor.definition)
        end
      end

      def pending_scheduled_authorization(tool, server_context, arguments)
        context = McpToolContext.from_server_context(server_context)
        # Claim already revalidated the issuing authority under lock. Verify
        # the exact Run and call here without spending a second lease use.
        if context.run? && context.job&.cron? && server_context[:authorized_invocation_id].present?
          descriptor = Mcp::ActorToolResolver.workflow_descriptor(tool)
          raise AuthorizationError, "scheduled invocation has no descriptor" unless descriptor
          if claimed_actor_invocation_authorizes?(descriptor, context, server_context, arguments, tool)
            mark_actor_invocation_authorized!(server_context, descriptor, arguments, tool)
            return
          end
        end
        result = Permissions::ScheduledAuthorization.route(tool:, context:, arguments:)
        return unless result

        Mcp::Tools.success(
          pending_action_id: result.request&.id,
          authorization_status: result.status,
          gated_operation_skipped: !result.created?,
          message: I18n.t("server.permissions.scheduled_authorization.#{result.created? ? 'waiting' : 'skipped'}")
        )
      end

      def approval_actor(actor)
        return unless actor

        {
          "name" => actor.respond_to?(:name) ? actor.name : nil,
          "handle" => actor.respond_to?(:handle) ? actor.handle : nil,
          "avatar_url" => actor.respond_to?(:avatar_url) ? actor.avatar_url : nil,
          "avatar_key" => actor.respond_to?(:avatar_key) ? actor.avatar_key : nil,
          "accent_hex" => actor.respond_to?(:accent_hex) ? actor.accent_hex : nil
        }.compact
      end

      def claimed_invocation_authorizes?(descriptor, context, server_context, arguments)
        invocation_id = server_context[:authorized_invocation_id]
        return false if invocation_id.blank?

        invocation = AuthorizedInvocation.find_by(id: invocation_id)
        raise AuthorizationError, "authorized invocation is unavailable" unless invocation&.claimed?
        raise AuthorizationError, "authorized invocation claim does not match" unless
          invocation.claim_key == server_context[:authorized_invocation_claim_key] &&
          invocation.claimed_by == context.agent_actor && invocation.tool_name == descriptor.tool_name

        capability_descriptor = if descriptor.tool
          McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool == descriptor.tool }&.descriptor
        else
          Permissions::CapabilityDescriptorAdapter.for_plugin_definition(descriptor.definition)
        end
        fingerprint = Permissions::InvocationFingerprint.call(descriptor: capability_descriptor, arguments:)
        ActiveSupport::SecurityUtils.secure_compare(invocation.invocation_fingerprint, fingerprint) ||
          raise(AuthorizationError, "authorized invocation fingerprint does not match")
      end

      def claimed_actor_invocation_authorizes?(descriptor, context, server_context, arguments, tool)
        invocation_id = server_context[:authorized_invocation_id]
        return false if invocation_id.blank?

        invocation = AuthorizedInvocation.find_by(id: invocation_id)
        claimant = context.agent_actor || context.user
        raise AuthorizationError, "authorized invocation is unavailable" unless invocation&.claimed?
        if context.run? && invocation.pending_action_item.chat_pending_action.origin != context.run
          raise AuthorizationError, "authorized invocation belongs to another run"
        end
        raise AuthorizationError, "authorized invocation claim does not match" unless
          invocation.claim_key == server_context[:authorized_invocation_claim_key] &&
          invocation.claimed_by == claimant && invocation.tool_name == McpToolRegistry.tool_name_for(tool)

        fingerprint = Permissions::InvocationFingerprint.call(descriptor:, arguments:)
        ActiveSupport::SecurityUtils.secure_compare(invocation.invocation_fingerprint, fingerprint) ||
          raise(AuthorizationError, "authorized invocation fingerprint does not match")
      end

      def mark_actor_invocation_authorized!(server_context, descriptor, arguments, tool)
        server_context[:permission_authorization] = {
          "tool_name" => McpToolRegistry.tool_name_for(tool),
          "invocation_fingerprint" => Permissions::InvocationFingerprint.call(descriptor:, arguments:)
        }.freeze
      end

      def pending_action_tool?(tool)
        # This request creates the confirmation card under the action's name.
        return PendingActions.registered?("workflow_outcome_override") if tool == Mcp::Tools::RequestWorkflowOutcomeOverrideTool

        PendingActions.registered?(McpToolRegistry.tool_name_for(tool))
      end
    end

    def admin?
      current_user.admin? && !mcp_context&.role.in?([ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ])
    end

    def current_user = mcp_context&.user || chat_session.user

    def chat_session = server_context.fetch(:chat_session)

    def server_context
      Mcp::Tools::AuthorizationSupport.current_server_context || raise(KeyError, "server_context is required")
    end

    def accessible_jobs_scope
      scope = admin? ? Job.visible_to(current_user, scope: Job.all) : Job.visible_to(current_user)
      mcp_context&.allowed_job_ids ? scope.where(id: mcp_context.allowed_job_ids) : scope
    end

    def find_job!(id, includes: nil)
      scope = accessible_jobs_scope
      scope = scope.includes(includes) if includes
      scope.find_by!(id: id)
    rescue ActiveRecord::RecordNotFound
      raise NotAccessible, "job not found or not accessible"
    end

    def find_epic!(id, includes: nil)
      scope = admin? ? Epic.all : Epic.accessible_to(current_user)
      scope = scope.includes(includes) if includes
      scope.find_by!(id: id)
    rescue ActiveRecord::RecordNotFound
      raise NotAccessible, "epic not found or not accessible"
    end

    def find_workflow!(id, includes: nil)
      scope = admin? ? Workflow.all : Workflow.joins(:job).where(jobs: { id: Job.visible_to(current_user).select(:id) })
      scope = scope.where(id: mcp_context.allowed_workflow_ids) if mcp_context&.allowed_workflow_ids
      scope = scope.includes(includes) if includes
      scope.find_by!(id: id)
    rescue ActiveRecord::RecordNotFound
      raise NotAccessible, "workflow not found or not accessible"
    end

    def find_run!(id)
      scope = admin? ? Run.all : Run.joins(step: { workflow: :job }).where(jobs: { id: Job.visible_to(current_user).select(:id) })
      scope = scope.where(id: mcp_context.allowed_run_ids) if mcp_context&.allowed_run_ids
      scope.find_by!(id: id)
    rescue ActiveRecord::RecordNotFound
      raise NotAccessible, "run not found or not accessible"
    end

    def find_chat_session!(id, include_authorized_coworker_chats: false)
      scope = accessible_chat_sessions_scope(include_authorized_coworker_chats:)
      scope.find_by!(id: id)
    rescue ActiveRecord::RecordNotFound
      raise NotAccessible, "chat session not found or not accessible"
    end

    def accessible_chat_sessions_scope(include_authorized_coworker_chats: false)
      scope = current_user.accessible_chat_sessions
      scope = scope.active unless admin?
      if mcp_context&.allowed_chat_session_ids
        scope = scope.where(id: mcp_context.allowed_chat_session_ids) unless include_authorized_coworker_chats
      end
      scope
    end

    def authorize_resource!(resource, action: :read)
      return resource if admin?

      owner = resource.try(:user) || resource.try(:repository)&.user
      raise NotAccessible, "not authorized" unless owner == current_user

      resource
    end

    private

    # Lazily-built McpToolContext for the current dispatch. Cleared at the start of
    # each with_server_context block so a fresh context is built per tool call.
    def mcp_context
      Thread.current[:mcp_tools_tool_context] ||= begin
        ctx = Mcp::Tools::AuthorizationSupport.current_server_context
        ctx ? McpToolContext.from_server_context(ctx) : nil
      end
    end
  end
end
