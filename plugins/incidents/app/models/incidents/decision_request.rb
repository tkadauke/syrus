module Incidents
  class DecisionRequest < ImmutableRecord
    self.table_name = "incident_decision_requests"

    belongs_to :incident, optional: true
    has_one :requester, -> { where(terminal: false) }, class_name: "DecisionEvent"
    has_one :decision, -> { where(terminal: true) }, class_name: "DecisionEvent"

    validates :action, :revision, :rationale, :evidence, :idempotency_key, presence: true
    validates :idempotency_key, length: { maximum: 128 }

    scope :with_readable_target, ->(repositories) {
      target = "json_extract(incident_decision_requests.proposal, '$.repository_id')"
      canonical = "json_extract(incident_decision_requests.proposal, '$.canonical_id')"
      visible = IncidentRepository.where(repository_id: repositories.select(:id)).select(:incident_id)
      where("#{target} IS NULL OR #{target} IN (?)", repositories.select(:id))
        .where("#{canonical} IS NULL OR #{canonical} IN (?)", visible)
    }

    scope :pending, -> { where.missing(:decision) }

    # Operator edits create an immutable replacement in the filing transaction.
    # Only show that replacement when the viewer can see its entire audience.
    def filed_revision(user, scope: nil)
      return self unless decision&.outcome == "superseded"

      replacement = DecisionRequest.find_by(replaces_id: id)
      return self unless %w[accepted attached].include?(replacement&.decision&.outcome)
      return self if scope && (replacement.policy.repository_ids - scope).any?

      replacement.policy.visible?(user) ? replacement : self
    end

    def policy
      DecisionPolicy.for(action).new(incident, SharedText.fields(proposal))
    end
  end
end
