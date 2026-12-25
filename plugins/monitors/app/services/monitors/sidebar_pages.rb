module Monitors
  # The incidents page, in the main sidebar for any authenticated user.
  class SidebarPages
    include Syrus::Host::SidebarPage

    COMPONENT = "monitors/MonitorIncidentsPage".freeze

    def self.sidebar_pages
      return [] unless Monitors.enabled?
      return [] unless Syrus::Host::Current.user

      [
        {
          id: "monitors.incidents",
          label: "Monitor Incidents",
          label_key: "monitors:nav_incidents",
          path: "/monitors/incidents",
          paths: [ "/monitors/incidents" ],
          component: COMPONENT,
          order: 37
        }
      ]
    end
  end
end
