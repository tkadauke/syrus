module SyrusDev
  extend Syrus::Host::PluginApi

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "syrus_dev" do
    provides "data_invariants:rule_pack" => "SyrusDev"
    requires_syrus nil
    experimental true
    display_name "Syrus Dev"
    description "Syrus development diagnostics and internal tooling."
    long_description "Syrus Dev contains tooling that is useful when developing Syrus itself: performance diagnostics, operational logs, admin observability pages, and workflow MCP helpers that expose Syrus runtime data to Syrus-development jobs.\n\nKeep this plugin disabled on ordinary installations unless operators explicitly want Syrus-internal diagnostics. It is not a general admin plugin; it exists to make Syrus better at building and debugging Syrus."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/syrus_dev.svg"
    author "Thomas Kadauke"
    category "tooling"
    default_enabled false
    disableable true

    suggests_enabling "Syrus repositories can use internal diagnostics, performance data, and operational log search while developing Syrus itself." do |signals|
      signals.syrus_repositories
    end

    hosts :permission_reset_actors
    provides admin_pages: "SyrusDev::AdminPages",
             action_provider: "SyrusDev::RecoveryActions",
             system_alert_provider: "SyrusDev::InvariantAlertProvider"
    toolkit workflow_tools: "SyrusDev::WorkflowToolSet", chat_tools: "SyrusDev::ChatToolSet", permissions: "SyrusDev::PermissionProvider"
    route :get, "/api/v1/app/admin/performance", to: "api/v1/app/admin/performance#show"
    route :get, "/api/v1/app/admin/performance/events", to: "api/v1/app/admin/performance#events"
    route :post, "/api/v1/app/admin/performance/explain", to: "api/v1/app/admin/performance#explain"
    route :get, "/api/v1/app/admin/operational_logs", to: "api/v1/app/admin/operational_logs#index"
    route :get, "/api/v1/app/admin/invariant_violations", to: "api/v1/app/admin/invariant_violations#index"
    route :post, "/api/v1/app/admin/tool_card_jobs", to: "api/v1/app/admin/tool_card_jobs#create"
    route :get, "/api/v1/app/admin/permission_factory_resets/targets", to: "api/v1/app/admin/permission_factory_resets#targets"
    route :post, "/api/v1/app/admin/permission_factory_resets/preview", to: "api/v1/app/admin/permission_factory_resets#preview"
    route :post, "/api/v1/app/admin/permission_factory_resets", to: "api/v1/app/admin/permission_factory_resets#create"
    route :get, "/api/v1/admin/performance", to: "api/v1/admin/performance#show"
    route :get, "/api/v1/admin/performance/events", to: "api/v1/admin/performance#events"
    route :post, "/api/v1/admin/performance/explain", to: "api/v1/admin/performance#explain"
    route :get, "/api/v1/admin/operational_logs", to: "api/v1/admin/operational_logs#index"
    route :get, "/admin/performance", to: "spa#show"
    route :get, "/admin/permission_model", to: "spa#show"
    route :get, "/admin/operational_logs", to: "spa#show"
    route :get, "/admin/invariants", to: "spa#show"
    route :get, "/admin/design_system", to: "spa#show"
    route :get, "/admin/tool_cards", to: "spa#show"
    route :get, "/admin/artifact_renderers", to: "spa#show"
    route :get, "/admin/spa_loader", to: "spa#show"
    frontend routes: {
          "syrus_dev/AdminPerformance" => "app/frontend/routes/AdminPerformance.tsx",
          "syrus_dev/AdminPermissionModel" => "app/frontend/routes/AdminPermissionModel.tsx",
          "syrus_dev/AdminOperationalLogs" => "app/frontend/routes/AdminOperationalLogs.tsx",
          "syrus_dev/AdminInvariants" => "app/frontend/routes/AdminInvariants.tsx",
          "syrus_dev/AdminDesignSystem" => "app/frontend/routes/AdminDesignSystem.tsx",
          "syrus_dev/AdminToolCards" => "app/frontend/routes/AdminToolCards.tsx",
          "syrus_dev/AdminArtifactRenderers" => "app/frontend/routes/AdminArtifactRenderers.tsx",
          "syrus_dev/AdminSpaLoader" => "app/frontend/routes/AdminSpaLoader.tsx"
        },
        i18n: [ "app/frontend/i18n/locales/*/syrus_dev.json" ]
  end
end
