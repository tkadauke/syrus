module Incidents
  class ParticipationEvent < ImmutableRecord
    self.table_name = "incident_participation_events"
    belongs_to :incident
    after_create do
      if %w[join leave handover].include?(operation)
        Notice.create!(incident: incident, actor_id: user_id, topic: operation == "handover" ? "handover" : "team",
          milestone: operation == "handover")
      end
    end
  end
end
