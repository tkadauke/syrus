module Incidents
  class Subscription < Syrus::Host::Record
    self.table_name = "incident_subscriptions"
    belongs_to :incident
  end
end
