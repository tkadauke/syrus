module Incidents
  class DecisionEvent < ImmutableRecord
    self.table_name = "incident_decision_events"

    belongs_to :decision_request
    after_create_commit do
      SearchIndex.refresh(decision_request.incident_id) if %w[accepted recorded attached].include?(outcome)
    end
    after_create { Notice.decision(self) }
    validates :user_id, presence: true
    validates :outcome, inclusion: { in: %w[accepted attached recorded denied withdrawn superseded] }, if: :terminal?
    validates :outcome, inclusion: { in: %w[requested] }, unless: :terminal?
    validates :actor_kind, inclusion: { in: %w[human agent api_token] }
    validate :agent_origin
    validates :actor_kind, inclusion: { in: %w[human] }, if: -> { %w[accepted denied].include?(outcome) }
    validates :actor_kind, inclusion: { in: %w[human api_token] }, if: -> { outcome == "attached" }
    validates :reason, presence: true, if: -> { outcome == "denied" }

    def self.latest_transitions(ids)
      transitions = where(result_incident_id: ids, outcome: %w[accepted recorded])
        .group(:result_incident_id).maximum(:id)
      where(id: transitions.values).preload(:decision_request).index_by(&:result_incident_id)
    end

    def agent_origin
      return unless actor_kind == "agent"

      errors.add(:base, :invalid) unless run_id.present? ^ chat_session_id.present?
    end

    def withdrawable_by?(user)
      %w[human api_token].include?(actor_kind) && user_id == user.id
    end

    def attribution
      slice(:actor_kind, :user_id, :run_id, :coworker_id, :created_at, :outcome, :result_incident_id)
        .merge(reason: SharedText.redact(reason))
    end
  end
end
