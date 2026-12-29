module Incidents
  class CoworkerResponder < Syrus::Host::Record
    self.table_name = "incident_coworker_responders"
    belongs_to :incident
  end
end
