module Monitors
  # Keep the existing primary sidebar entry. Admin search opens the editor directly.
  class AdminPages
    include Syrus::Host::AdminPage

    COMPONENT = "monitors/MonitorsPage".freeze

    EDITABLE = %w[interval_label schedule_after_deploy fact_alert_policy fact_product_regression editor_channels].freeze

    def self.editor_settings
      fields = (%w[editor_name fact_target] + EDITABLE).map do |key|
        { id: "monitor-new-#{key}", label_key: "monitors:#{key}", context_key: "monitors:new_monitor", path: "/admin/monitors/new" }
      end
      Monitor.order(:id).ids.each do |id|
        EDITABLE.each do |key|
          fields << { id: "monitor-#{id}-#{key}", label_key: "monitors:#{key}", context: "##{id}", path: "/admin/monitors/#{id}/edit" }
        end
      end
      fields
    end

    def self.admin_pages
      return [] unless Monitors.enabled?
      return [] unless Syrus::Host::Current.user&.admin?

      [
        {
          id: "monitors.index",
          label: "Monitors",
          label_key: "monitors:nav_monitors",
          path: "/admin/monitors",
          paths: [ "/admin/monitors", "/admin/monitors/runs/:id", "/admin/monitors/new", "/admin/monitors/targets", "/admin/monitors/modules", "/admin/monitors/templates", "/admin/monitors/:id/edit", "/admin/monitors/:id" ],
          search_only: true,
          settings: method(:editor_settings),
          component: COMPONENT,
          group_id: "operations",
          order: 36
        }
      ]
    end
  end
end
