module Monitors
  # The incidents panel of a monitor page. Incident records arrive with
  # confirmation and incidents; until then the panel has nothing to list, so
  # this returns the empty shape the panel renders as its empty state.
  class MonitorIncidents
    def initialize(monitor)
      @monitor = monitor
    end

    def call = { available: false, open: [], past: [] }
  end
end
