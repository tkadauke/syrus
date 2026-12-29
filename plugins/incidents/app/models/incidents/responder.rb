module Incidents
  class Responder < Syrus::Host::Record
    self.table_name = "incident_responders"
    belongs_to :incident
    validates :user_id, presence: true
  end
end
