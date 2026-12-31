module Permissions
  # Resolves pending requests that a remembered rule or lease now
  # authorizes. Candidate narrowing is deliberately conservative; the policy
  # evaluator remains the source of truth for actual coverage.
  class PermanentAuthorityReconciler
    def self.call(...) = new(...).call

    def initialize(rule:, source_request:)
      @rule = rule
      @source_request = source_request
    end

    def call
      return [] unless eligible_rule?

      matching_candidates.filter_map { |candidate| reconcile(candidate) }
    end

    def estimate = matching_candidates.count

    private

    # Discard unrelated requests with batched reads. This pass never grants
    # authority. Recheck the remaining candidates under their own row locks.
    def matching_candidates
      return enum_for(__method__) unless block_given?

      rules = policy_rules
      candidate_scope.preload(:origin, :subject, :user, authorization_items: :prerequisites).find_in_batches do |batch|
        RequestLifetime.preload_jobs(batch)
        projections = RequestResource.projections(batch)
        batch.each do |candidate|
          yield candidate if covered_items(candidate, candidate.authorization_items, rules:, projections:).any?
        end
      end
    end

    def lease? = rule.is_a?(PermissionLease)
    def duration = lease? ? rule.duration_kind : "permanent"

    attr_reader :rule, :source_request

    def eligible_rule?
      return false unless rule.persisted? && rule.revoked_at.nil? && rule.owner_user_id == source_request.user_id

      lease? ? duration.in?(%w[chat_session job]) : rule.policy == "allow"
    end

    def candidate_scope
      ChatPendingAction.where(
        request_kind: "authorization_request", state: "pending",
        user_id: source_request.user_id, subject_type: source_request.subject_type,
        subject_id: source_request.subject_id, runtime_role: source_request.runtime_role,
        repository_id: source_request.repository_id
      ).where.not(id: source_request.id)
    end

    def reconcile(candidate)
      ready = candidate.with_lock do
        next false unless candidate.pending? && candidate.actionable?
        items = candidate.authorization_items.order(:id).lock.to_a
        rule.lock!
        next false unless eligible_rule?

        covered = covered_items(candidate, items)
        next false if covered.empty?

        covered.each do |item|
          rule.consume! if lease? && candidate.action != PermissionRequest::ACTION
          item.decide!("approved", principal: source_request.user, duration:,
            reason: "Authorized by a remembered permission", resulting_authority: rule)
          issue_invocation!(candidate, item) unless candidate.action == PermissionRequest::ACTION
        end

        if candidate.action == PermissionRequest::ACTION
          candidate.update!(state: "confirmed", confirmed_at: Time.current)
          covered.each { |item| audit_permission_grant(candidate, item) }
          :granted
        else
          candidate.reload(lock: true).ready_for_authorized_invocation?
        end
      end

      candidate if ready == :granted || (ready && candidate.enqueue_confirmation!(user: source_request.user))
    rescue Catalog::UnknownCapability, ActiveRecord::RecordNotFound, ArgumentError => error
      Rails.logger.info("[PermanentAuthorityReconciler] skipped request=#{candidate.id} error=#{error.class}: #{error.message}")
      nil
    end

    def covered_items(candidate, items, rules: nil, projections: {})
      return [] if AuthorizationRequest.individual_review?(candidate)
      return [] unless candidate.actionable? && RequestLifetime.active?(candidate)
      return [] unless candidate.action == PermissionRequest::ACTION || candidate.payload["tool_name"].present?
      return [] if items.any? { |item| item.kind != "operation" || (!item.approved? && !item.actionable?) }

      pending = items.select(&:actionable?)
      return [] if lease? && rule.max_uses && rule.used_count + pending.size > rule.max_uses
      audit = rules.nil?
      rules ||= policy_rules
      return [] unless pending.all? { |item| item.prerequisites.all?(&:approved?) && covered?(candidate, item, rules:, audit:, projections:) }

      pending
    rescue Catalog::UnknownCapability, ArgumentError
      []
    end

    def policy_rules
      rules = Management.new(source_request.user).rules.map(&:to_policy_rule)
      rules << rule.to_policy_rule if rule.new_record? && !lease?
      rules
    end

    def covered?(candidate, item, rules:, audit:, projections:)
      descriptor = Catalog.find!(
        capability: item.versioned_capability,
        operation: item.versioned_operation, from: @descriptors ||= Catalog.descriptors
      )
      return false unless descriptor.requestable_roles.include?(candidate.runtime_role)
      if candidate.action == PermissionRequest::ACTION
        return false unless SmartDecision.new(request: candidate, item:, user: source_request.user).allows_duration?(duration)
      end

      # Evaluate only this lease alongside standing policy. Probing an unrelated
      # invocation lease must never spend it, even on a partially covered set.
      management = Management.new(source_request.user)
      context = evaluation_context(candidate)
      decision = management.explain(descriptor:, role: candidate.runtime_role, resource_scope: item.resource_scope,
        arguments: item.normalized_arguments, context:, rules:, leases: lease? ? [ rule ] : [])
      if audit
        DecisionAudit.record(decision:, actor: source_request.user, context:, fingerprint: item.invocation_fingerprint)
      end
      decision.allow? && decision.decisive_rule&.id == rule.to_policy_rule.id &&
        RequestResource.current?(candidate, item, descriptor, projections:)
    end

    def issue_invocation!(candidate, item)
      AuthorizedInvocation.issue!(
        pending_action_item: item, authority: rule,
        tool_name: candidate.payload.fetch("tool_name"),
        execution_authority: evaluation_context(candidate),
        audit_payload: {
          pending_action_id: candidate.id,
          reconciled_from_pending_action_id: source_request.id,
          **(lease? ? { permission_lease_id: rule.id } : { permission_rule_id: rule.id })
        }
      )
    end

    def audit_permission_grant(candidate, item)
      return unless candidate.runtime_role.in?([ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ]) && candidate.subject

      CoworkerAudit.record!(:coworker_permission_granted,
        owner: source_request.user, coworker: candidate.subject, authorization_request_id: candidate.id,
        capability: item.capability, operation: item.operation,
        authority: SmartDecision.authority_reference(item), duration:)
    end

    def evaluation_context(candidate)
      subject = RuleDraft.request_subject(candidate)
      {
        role: candidate.runtime_role,
        agent_id: (candidate.subject_id if subject["subject_selector_type"] == "agent"),
        subject_selector_type: subject["subject_selector_type"],
        subject_selector_id: subject["subject_selector_id"],
        subject_repository_id: candidate.repository_id,
        chat_session_id: RequestLifetime.chat_id(candidate),
        job_id: RequestLifetime.job_id(candidate)
      }.compact
    end
  end
end
