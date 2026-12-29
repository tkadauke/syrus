module Incidents
  class DecisionRequest < ImmutableRecord
    self.table_name = "incident_decision_requests"

    belongs_to :incident, optional: true
    has_one :requester, -> { where(terminal: false) }, class_name: "DecisionEvent"
    has_one :decision, -> { where(terminal: true) }, class_name: "DecisionEvent"

    validates :action, :revision, :rationale, :evidence, :idempotency_key, presence: true
    validates :idempotency_key, length: { maximum: 128 }

    scope :pending, -> { where.missing(:decision) }

    def policy
      DecisionPolicy.for(action).new(incident, proposal)
    end
  end
end
