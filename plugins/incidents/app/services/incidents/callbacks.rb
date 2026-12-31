module Incidents
  class Callbacks
    include Syrus::Host::Callbacks

    def self.on_enable = SearchIndex.rebuild!

    def self.on_tick
      NotificationJob.perform_later if Incidents.enabled?
    end
  end
end
