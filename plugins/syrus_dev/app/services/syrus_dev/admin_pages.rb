module SyrusDev
  class AdminPages
    include Syrus::Host::AdminPage

    def self.admin_pages
      pages = [
        {
          id: "syrus_dev.spa_loader",
          label: "SPA Loader",
          label_key: "syrus_dev:nav_spa_loader",
          path: "/admin/spa_loader",
          paths: [ "/admin/spa_loader" ],
          component: "syrus_dev/AdminSpaLoader",
          group_id: "observability",
          order: 42
        },
        {
          id: "syrus_dev.performance",
          label: "Performance",
          label_key: "syrus_dev:nav_performance",
          path: "/admin/performance",
          paths: [ "/admin/performance" ],
          component: "syrus_dev/AdminPerformance",
          group_id: "observability",
          order: 40
        },
        {
          id: "syrus_dev.operational_logs",
          label: "Operational Logs",
          label_key: "syrus_dev:nav_operational_logs",
          path: "/admin/operational_logs",
          paths: [ "/admin/operational_logs" ],
          component: "syrus_dev/AdminOperationalLogs",
          group_id: "observability",
          order: 45
        },
        {
          id: "syrus_dev.invariants",
          label: "Invariants",
          label_key: "syrus_dev:nav_invariants",
          path: "/admin/invariants",
          paths: [ "/admin/invariants" ],
          component: "syrus_dev/AdminInvariants",
          group_id: "observability",
          order: 46
        },
        {
          id: "syrus_dev.permission_model",
          label: "Permission Model",
          label_key: "syrus_dev:nav_permission_model",
          path: "/admin/permission_model",
          paths: [ "/admin/permission_model" ],
          component: "syrus_dev/AdminPermissionModel",
          group_id: "system",
          order: 89
        },
        {
          id: "syrus_dev.design_system",
          label: "Design System",
          label_key: "syrus_dev:nav_design_system",
          path: "/admin/design_system",
          paths: [ "/admin/design_system" ],
          component: "syrus_dev/AdminDesignSystem",
          group_id: "system",
          order: 90
        },
        {
          id: "syrus_dev.tool_cards",
          label: "Tool Cards",
          label_key: "syrus_dev:nav_tool_cards",
          path: "/admin/tool_cards",
          paths: [ "/admin/tool_cards" ],
          component: "syrus_dev/AdminToolCards",
          group_id: "system",
          order: 91
        },
        {
          id: "syrus_dev.artifact_renderers",
          label: "Artifact Renderers",
          label_key: "syrus_dev:nav_artifact_renderers",
          path: "/admin/artifact_renderers",
          paths: [ "/admin/artifact_renderers" ],
          component: "syrus_dev/AdminArtifactRenderers",
          group_id: "system",
          order: 92
        }
      ]

      pages.reject! { |page| page[:id] == "syrus_dev.operational_logs" } unless Syrus::Host::OperationalLogging.enabled_for_instance?
      pages
    end
  end
end
