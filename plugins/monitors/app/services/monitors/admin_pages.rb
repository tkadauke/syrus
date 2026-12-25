module Monitors
  # The Monitors page, in the admin sidebar for administrators.
  class AdminPages
    include Syrus::Host::AdminPage

    COMPONENT = "monitors/MonitorsPage".freeze

    def self.admin_pages
      return [] unless Monitors.enabled?
      return [] unless Syrus::Host::Current.user&.admin?

      [
        {
          id: "monitors.index",
          label: "Monitors",
          label_key: "monitors:nav_monitors",
          path: "/admin/monitors",
          paths: [ "/admin/monitors", "/admin/monitors/runs/:id", "/admin/monitors/new", "/admin/monitors/incidents", "/admin/monitors/targets", "/admin/monitors/modules", "/admin/monitors/:id/edit", "/admin/monitors/:id" ],
          component: COMPONENT,
          group_id: "operations",
          order: 36
        }
      ]
    end
  end
end
