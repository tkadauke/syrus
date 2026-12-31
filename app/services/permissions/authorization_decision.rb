module Permissions
  # Actor-neutral authorization decision engine. Optional domain behavior is
  # resolved through registered adapters; the transaction, invocation, and
  # continuation machinery remains available when those plugins are absent.
  class AuthorizationDecision
    Result = Data.define(:request, :execution_enqueued, :additional_resolved)

    def initialize(request:, item:, user:)
      @request = request
      @item = item
      @user = user
    end

    def call(decision:, smart: nil)
      raise ArgumentError, "not an authorization request" unless request.authorization_request?
      raise ActiveRecord::RecordNotFound, "authorization request belongs to another user" unless request.user == user
      raise ArgumentError, "authorization item belongs to another request" unless item.chat_pending_action_id == request.id

      decision = decision.to_s
      raise ArgumentError, "decision must be approved or denied" unless decision.in?(%w[approved denied])

      raise ArgumentError, "a rule can only accompany an approval" if smart && decision != "approved"
      permission_request = request.action == PermissionRequest::ACTION
      if permission_request && decision == "approved" && smart.nil?
        raise ArgumentError, I18n.t("api.permission_requests.smart_decision.duration_required")
      end

      rule = nil
      ready = request.with_lock do
        unless request.pending? && item.reload(lock: true).actionable?
          raise SmartDecision::AlreadyDecided, I18n.t("api.permission_requests.smart_decision.stale") if smart

          return Result.new(request:, execution_enqueued: false, additional_resolved: 0)
        end

        if decision == "denied"
          item.decide!(decision, principal: user)
          request.authorization_items.pending.where.not(id: item.id).find_each do |pending|
            pending.mark_non_actionable!("Another authorization prerequisite was denied")
          end
          request.reject_with_authorization_denial!
          audit(:coworker_permission_request_denied)
          if request.checkpoint_state.present?
            ActiveRecord.after_all_transactions_commit do
              AuthorizationContinuations::Coordinator.call(
                request:, outcome: "denied", denial_reason: "The operator denied this operation"
              )
            end
          end
          return Result.new(request:, execution_enqueued: false, additional_resolved: 0)
        end

        # The rule (or lease) and the approval share this transaction: a stale
        # preview, ceiling or failed invocation rolls back both.
        rule = SmartDecision.new(request:, item:, user:).apply_rule!(duration: smart.fetch(:duration), digest: smart[:digest], prefix: smart[:prefix],
          breadth: smart[:breadth]) if smart
        item.decide!(decision, principal: user, duration: smart ? smart.fetch(:duration) : "invocation", resulting_authority: rule)
        if permission_request
          # Nothing is waiting to run: the approval is the rule or lease itself.
          request.update!(state: "confirmed")
          audit(:coworker_permission_granted, authority: SmartDecision.authority_reference(item), duration: smart.fetch(:duration))
          false
        else
          issue_invocation!(item, authority: rule) if item.kind == "operation"
          request.reload(lock: true).ready_for_authorized_invocation?
        end
      end
      enqueued = ready && request.enqueue_confirmation!(user: user)
      resolved = rule ? PermanentAuthorityReconciler.call(rule:, source_request: request) : []
      Result.new(request:, execution_enqueued: enqueued, additional_resolved: resolved.size)
    end

    private

    attr_reader :request, :item, :user

    def audit(event, **details)
      return unless request.action == PermissionRequest::ACTION && coworker_request? && request.subject

      CoworkerAudit.record!(event, owner: user, coworker: request.subject, authorization_request_id: request.id,
        capability: item.capability, operation: item.operation, **details)
    end

    def issue_invocation!(operation, authority: nil)
      descriptor = permission_descriptor
      unless RequestResource.current?(request, operation, descriptor)
        raise RequestResource::Changed, I18n.t("api.permission_requests.smart_decision.stale")
      end

      arguments = request.payload.fetch("arguments")
      selector_type, selector_id = subject_selector
      authority ||= Management.new(user).grant_authority!(
        duration: :invocation, descriptor:, actor: user,
        subject_selector_type: selector_type, subject_selector_id: selector_id,
        subject_repository: request.repository, role: request.runtime_role,
        resource_scope: operation.resource_scope, arguments:,
        context: evaluation_context, source: request
      )
      AuthorizedInvocation.issue!(
        pending_action_item: operation, authority:, tool_name: request.payload.fetch("tool_name"),
        execution_authority: evaluation_context, audit_payload: { pending_action_id: request.id }
      )
    end

    def permission_descriptor
      adapter = AuthorizationAdapters.resolve(request.action)
      return adapter.permission_descriptor(request) if adapter

      return actor_permission_descriptor unless coworker_request?

      catalog_entry = Mcp::CoworkerToolCatalog.resolve(request.payload.fetch("tool_name"), chat_session: request.chat_session)
      raise ArgumentError, "tool is not available to coworkers" unless catalog_entry

      if catalog_entry.tool
        McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool == catalog_entry.tool }&.descriptor
      else
        CapabilityDescriptorAdapter.for_plugin_definition(catalog_entry.definition)
      end || raise(ArgumentError, "tool has no permission descriptor")
    end

    def actor_permission_descriptor
      run = (Run.find_by(id: request.payload["run_id"]) if request.payload["run_id"].present?)
      Mcp::ActorToolResolver.resolve(
        tool_name: request.payload.fetch("tool_name"),
        chat_session: (request.chat_session unless run), run:
      )&.descriptor || raise(ArgumentError, "tool is no longer available to this actor")
    end

    def coworker_request?
      request.runtime_role.in?([ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ])
    end

    def evaluation_context
      selector_type, selector_id = subject_selector
      {
        role: request.runtime_role,
        agent_id: (request.subject_id if selector_type == "agent"),
        subject_selector_type: selector_type,
        subject_selector_id: selector_id,
        subject_repository_id: request.repository_id,
        chat_session_id: RequestLifetime.chat_id(request),
        job_id: RequestLifetime.job_id(request)
      }.compact
    end

    def subject_selector
      adapter = AuthorizationAdapters.resolve(request.action)
      return adapter.subject_selector(request) if adapter

      return [ "agent", request.subject_id.to_s ] if coworker_request?

      matching = PermissionRule::SUBJECT_SELECTORS.find { |_type, metadata| metadata[:role] == request.runtime_role }
      return [ matching.first, nil ] if matching

      [ "workflow_role", request.runtime_role ]
    end
  end
end
