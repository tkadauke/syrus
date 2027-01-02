module Permissions
  class RequestPresenter
    def initialize(request, current_user: nil, summary: false, descriptors: nil)
      @request = request
      @current_user = current_user
      @summary = summary
      @descriptors = descriptors
    end

    def as_json
      {
        id: request.id, action_revision: request.updated_at.iso8601(6), state: request.state,
        grant_only: request.action == PermissionRequest::ACTION,
        executable: request.payload["tool_name"].present?,
        actionable: request.user_id == @current_user&.id && request.actionable? && request.pending?,
        purpose: request.purpose, requested_by: request.requested_by,
        runtime_role: request.runtime_role, created_at: request.created_at,
        checkpoint_state: request.checkpoint_state,
        non_actionable_reason: request.non_actionable_reason,
        origin: reference(request.origin), subject: reference(request.subject),
        repository: reference(request.repository),
        presentation: presentation.as_json,
        items: request.authorization_items.map { |item| item_json(item) }
      }
    end

    private

    attr_reader :request

    def presentation = @presentation ||= RequestPresentation.new(request, current_user: @current_user, descriptors: @descriptors)

    def item_json(item)
      {
        presentation: presentation.item_json(item),
        id: item.id, kind: item.kind, state: item.state,
        capability: item.capability, operation: item.operation,
        resource_type: item.resource_type,
        resource_scope: ToolPayloadRedactor.redact(item.resource_scope),
        effects: item.effects, risk: item.risk, purpose: item.purpose,
        requested_durations: item.requested_durations,
        selected_duration: item.selected_duration,
        decision_reason: item.decision_reason, decided_at: item.decided_at,
        prerequisite_ids: item.prerequisites.map(&:id),
        resulting_authority: SmartDecision.authority_reference(item)
      }.tap do |json|
        unless @summary
          json.merge!(arguments: ToolPayloadRedactor.redact(item.normalized_arguments),
            policy_chain: item.policy_chain, decisive_rule: item.decisive_rule,
            smart_option: smart_decision(item).option,
            smart_options: smart_decision(item).options)
        end
      end
    end

    def smart_decision(item)
      @smart_decisions ||= {}
      @smart_decisions[item.id] ||= SmartDecision.new(request:, item:, user: @current_user)
    end

    def reference(record) = self.class.reference(record)

    def self.reference(record)
      return nil unless record

      label = if record.respond_to?(:slug) && record.slug.present?
        record.slug
      elsif record.respond_to?(:name) && record.name.present?
        record.name
      elsif record.respond_to?(:title) && record.title.present?
        record.title
      else
        "#{record.class.base_class.model_name.human} ##{record.id}"
      end
      { type: record.class.base_class.name, id: record.id, label: }
    end
  end
end
