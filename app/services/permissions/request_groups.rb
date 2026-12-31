module Permissions
  # Presentation only. The request fingerprint still identifies one invocation.
  class RequestGroups
    READ_EFFECTS = %w[local_read network_read confidential_read].freeze

    attr_reader :descriptors

    def group(requests)
      RequestLifetime.preload_jobs(requests)
      @projections = RequestResource.projections(requests)
      requests.group_by { |request| read_key(request) || request.id }.values
    end

    def snapshot(members)
      rows = members.sort_by(&:id).map do |member|
        item = member.authorization_items.sole
        [ member.id, member.updated_at.iso8601(6), member.origin_type, member.origin_id, member.chat_session_id,
          item.id, item.updated_at.iso8601(6), item.invocation_fingerprint, item.normalized_arguments ]
      end
      OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, CanonicalJson.value([ read_key(members.first), rows ]).to_json)
    end

    def reviewed?(requests, token)
      requests.many? && group(requests).one? && ActiveSupport::SecurityUtils.secure_compare(snapshot(requests), token.to_s)
    end

    private

    def read_key(request)
      return unless request.pending? && request.actionable? && request.subject_id && request.origin_id && request.runtime_role.present?
      return unless request.action.in?(%w[authorized_tool_call coworker_tool_call]) && request.payload["tool_name"].present?
      return unless request.authorization_items.size == 1 && RequestLifetime.active?(request)
      return if AuthorizationRequest.individual_review?(request)
      return if request.runtime_role.in?([ AgentRole::COWORKER_CHAT, AgentRole::COWORKER ]) &&
        RuleDraft.request_subject(request)["subject_selector_type"] != "agent"

      item = request.authorization_items.first
      return unless item.actionable? && item.kind == "operation" && item.prerequisites.empty?
      return unless item.invocation_fingerprint.present? && item.requested_durations.include?("invocation") && item.classifier_confidence == "certain"
      return unless item.effects.any? && (item.effects - READ_EFFECTS).empty? && item.risk.in?(%w[low medium])
      return if item.resource_scope.values.any? { |value| value.to_s.start_with?("unresolved:") }

      descriptor = Catalog.find!(capability: item.versioned_capability,
        operation: item.versioned_operation, from: @descriptors ||= Catalog.descriptors)
      return unless descriptor.requestable_roles.include?(request.runtime_role) && descriptor.resource_scope.type.to_s == item.resource_type
      return unless RequestResource.current?(request, item, descriptor, projections: @projections || {})
      return if descriptor.resource_scope.normalize(item.resource_scope, context: { user: request.user }).fail_closed?

      classification = InvocationClassifier.call(descriptor:, arguments: item.normalized_arguments)
      return unless classification.confidence == :certain && classification.operation == descriptor.operation &&
        classification.effects.map(&:to_s).sort == item.effects.sort && classification.risk.to_s == item.risk

      constraints = item.normalized_arguments.slice(*descriptor.constraint_fields.keys)
      return unless constraints.all? { |key, value| RuleDraft.constraint_value_valid?(descriptor.constraint_fields[key], value) }

      [ request.user_id, request.subject_type, request.subject_id, request.runtime_role, request.repository_id,
        request.action, request.requested_by, request.payload.values_at("tool_name", "approval_policy", "tool_set_bundle", "requested_duration"),
        descriptor.capability, descriptor.operation, item.resource_type, item.resource_scope, constraints,
        item.effects.sort, item.risk, item.requested_durations.sort, item.decisive_rule, item.policy_chain ]
    rescue Catalog::UnknownCapability
      nil
    end
  end
end
