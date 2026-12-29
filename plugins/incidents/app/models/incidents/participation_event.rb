module Incidents
  class ParticipationEvent < ImmutableRecord
    self.table_name = "incident_participation_events"
    belongs_to :incident
  end
end
