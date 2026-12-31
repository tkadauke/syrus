module Monitors
  # The Monitors page in the application's primary navigation.
  class SidebarPages
    include Syrus::Host::SidebarPage

    COMPONENT = "monitors/MonitorsPage".freeze

    def self.sidebar_pages
      return [] unless Monitors.enabled?
      return [] unless Syrus::Host::Current.user

      [
        {
          id: "monitors.index",
          label: "Monitors",
          label_key: "monitors:nav_monitors",
          path: "/monitors",
          paths: [ "/monitors", "/monitors/runs/:id", "/monitors/new", "/monitors/failures", "/monitors/incidents", "/admin/monitors/incidents", "/admin/monitors/runs/:id", "/monitors/targets", "/monitors/targets/:id", "/monitors/modules", "/monitors/modules/:id", "/monitors/:id/edit", "/monitors/:id" ],
          component: COMPONENT,
          icon: "activity",
          order: 36
        }
      ]
    end
  end
end
