module Monitors
  class SidebarPages
    include Syrus::Host::SidebarPage

    def self.sidebar_pages
      return [] unless Monitors.enabled?
      return [] unless Syrus::Host::Current.user

      [
        {
          id: "monitors.index",
          label: "Monitors",
          label_key: "monitors:nav_monitors",
          path: "/monitors",
          # The run inspector lives under the same page component, which
          # branches on the route params.
          paths: [ "/monitors", "/monitors/runs/:id" ],
          component: "monitors/Monitors",
          icon: "activity",
          order: 36
        }
      ]
    end
  end
end
