module Monitors
  # The Monitors entry in the main navigation. It is a top-level page, not an
  # admin page, so it is offered to every signed-in user while the plugin is
  # enabled.
  class SidebarPages
    include Syrus::Host::SidebarPage

    COMPONENT = "monitors/MonitorsPage".freeze

    def self.sidebar_pages
      return [] unless Monitors.enabled?

      [
        {
          id: "monitors.index",
          label: "Monitors",
          label_key: "monitors:nav_monitors",
          path: "/monitors",
          paths: [ "/monitors", "/monitors/runs/:id", "/monitors/new", "/monitors/incidents", "/monitors/targets", "/monitors/modules", "/monitors/:id/edit", "/monitors/:id" ],
          component: COMPONENT,
          icon: "activity",
          section: "primary",
          order: 36
        }
      ]
    end
  end
end
