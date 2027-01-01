module Incidents
  # A transactional outbox of references only. Resolve the audience, including
  # edits that remove mentions, when the next tick drains this incident.
  class Notice < Syrus::Host::Record
    self.table_name = "incident_notices"
    belongs_to :incident
    belongs_to :mention, optional: true
    belongs_to :decision_request, optional: true
    belongs_to :follow_up, optional: true

    def self.decision(event)
      request = event.decision_request
      id = request.incident_id || event.result_incident_id
      return unless id
      return if %w[draft_review attach_evidence].include?(request.action) || event.outcome == "superseded"
      return if !event.terminal? && request.policy.record_immediately?(event.actor_kind)

      material = request.action != "update" || request.proposal.key?("impact") || request.proposal.key?("level")
      return unless material

      topic = event.terminal? ? "decision" : "approval"
      create!(incident_id: id, decision_request: request, actor_id: event.user_id,
        topic: topic, milestone: %w[accepted recorded].include?(event.outcome))
    end
  end
end
