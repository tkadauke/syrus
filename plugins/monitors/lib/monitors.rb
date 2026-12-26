module Monitors
  extend Syrus::Host::PluginApi

  FILTER_CHIPS = {
    "name" => "Filters::Chips::Monitors::Name",
    "state" => "Filters::Chips::Monitors::State",
    "alert_policy" => "Filters::Chips::Monitors::AlertPolicy"
  }.freeze

  syrus_plugin "monitors" do
    requires_syrus nil
    experimental true
    display_name "Monitors"
    description "Deterministic end-to-end monitors: targets, versioned check definitions and the rule service that validates and approves changes."
    long_description "Monitors runs short deterministic checks against deployed apps and starts an agent only when a confirmed failure needs investigating. This first part of the plugin provides the records (targets, monitors, immutable versions and shared script modules) and the rule service, the single entry point that validates a definition, resolves credentials and variables, creates versions, diffs them and holds any change that loosens a check until an operator approves it. A scheduler starts each monitor on its interval, a monitor can be run by hand, and a definition must pass a dry run against its target before it is saved. A failed run is repeated twice before it counts: a passing repeat is a flake, a confirmed failure opens one incident per failing step and outcome code, and an incident closes itself after two passing runs in a row."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/monitors.svg"
    author "Thomas Kadauke"
    category "tooling"
    default_enabled false
    disableable true
    depends_on [ "credential_store" ]
    # The scheduler: starts due runs and re-enables expired disables once a
    # minute, and enforces retention on the same tick. Declared here and not in
    # the host's recurring.yml so removing the plugin removes the schedule.
    tick_interval 1.minute
    home_queue :control_plane
    lifecycle callback_providers: "Monitors::Callbacks", domain_subscribers: "Monitors::Investigations::Subscribers"
    toolkit workflow_tools: "Monitors::WorkflowToolSet", chat_tools: "Monitors::ChatToolSet", permissions: "Monitors::PermissionProvider"
    provides admin_pages: "Monitors::AdminPages",
             sidebar_pages: "Monitors::SidebarPages",
             system_alert_provider: "Monitors::IncidentAlertProvider"
    worker_capability_probe dimension: "runtime", token: "browser", probe: "Monitors::BrowserProbe"
    surface filter_subjects: { monitors: { model: "Monitors::Monitor", chips: FILTER_CHIPS } }

    # Intentionally public: the dead-man checker must still read this when
    # normal Syrus authentication or application work is unhealthy.
    route :get, "/api/v1/monitors/heartbeat", to: "api/v1/public/monitor_heartbeat#show"
    route :get, "/api/v1/app/admin/monitors", to: "api/v1/app/admin/monitors#index"
    route :get, "/api/v1/app/admin/monitors/in_flight", to: "api/v1/app/admin/monitors#in_flight"
    route :get, "/api/v1/app/admin/monitors/options", to: "api/v1/app/admin/monitor_edits#options"
    route :post, "/api/v1/app/admin/monitors/dry_run", to: "api/v1/app/admin/monitor_edits#dry_run"
    route :get, "/api/v1/app/monitors/incidents", to: "api/v1/app/monitors/monitor_incidents#index"
    route :post, "/api/v1/app/monitors/:monitor_id/incidents/:id/acknowledge", to: "api/v1/app/monitors/monitor_incidents#acknowledge"
    route :get, "/api/v1/app/admin/monitors/targets", to: "api/v1/app/admin/monitor_targets#index"
    route :post, "/api/v1/app/admin/monitors/targets", to: "api/v1/app/admin/monitor_targets#create"
    route :patch, "/api/v1/app/admin/monitors/targets/:id", to: "api/v1/app/admin/monitor_targets#update"
    # Operator API, token only: a deploy pipeline announces a deploy here.
    route :post, "/api/v1/admin/monitors/targets/:id/deploys", to: "api/v1/admin/monitor_deploys#create"
    route :get, "/api/v1/app/admin/monitors/modules", to: "api/v1/app/admin/monitor_modules#index"
    route :post, "/api/v1/app/admin/monitors/modules", to: "api/v1/app/admin/monitor_modules#create"
    route :patch, "/api/v1/app/admin/monitors/modules/:id", to: "api/v1/app/admin/monitor_modules#update"
    route :get, "/api/v1/app/admin/monitors/templates", to: "api/v1/app/admin/monitor_templates#index"
    route :post, "/api/v1/app/admin/monitors/templates", to: "api/v1/app/admin/monitor_templates#create"
    route :patch, "/api/v1/app/admin/monitors/templates/:id", to: "api/v1/app/admin/monitor_templates#update"
    route :get, "/api/v1/app/admin/monitors/:id", to: "api/v1/app/admin/monitors#show"
    route :get, "/api/v1/app/admin/monitors/:id/history", to: "api/v1/app/admin/monitors#history"
    route :get, "/api/v1/app/admin/monitors/:id/versions", to: "api/v1/app/admin/monitors#versions"
    route :get, "/api/v1/app/admin/monitors/:id/diff", to: "api/v1/app/admin/monitors#diff"
    route :post, "/api/v1/app/admin/monitors", to: "api/v1/app/admin/monitor_edits#create"
    route :get, "/api/v1/app/admin/monitors/:id/definition", to: "api/v1/app/admin/monitor_edits#show"
    route :patch, "/api/v1/app/admin/monitors/:id", to: "api/v1/app/admin/monitor_edits#update"
    route :post, "/api/v1/app/admin/monitors/:id/run_now", to: "api/v1/app/admin/monitor_edits#run_now"
    route :post, "/api/v1/app/admin/monitors/:id/disable", to: "api/v1/app/admin/monitor_edits#disable"
    route :post, "/api/v1/app/admin/monitors/:id/enable", to: "api/v1/app/admin/monitor_edits#enable"
    route :post, "/api/v1/app/admin/monitors/:id/steps/:step_id/disable", to: "api/v1/app/admin/monitor_edits#disable_step"
    route :post, "/api/v1/app/admin/monitors/:id/steps/:step_id/enable", to: "api/v1/app/admin/monitor_edits#enable_step"
    route :post, "/api/v1/app/admin/monitors/:monitor_id/incidents/:id/acknowledge", to: "api/v1/app/admin/monitor_incidents#acknowledge"
    route :post, "/api/v1/app/admin/monitors/:monitor_id/incidents/:id/investigate", to: "api/v1/app/admin/monitor_incidents#investigate"
    route :post, "/api/v1/app/admin/monitors/:monitor_id/incidents/:id/investigation/accept", to: "api/v1/app/admin/monitor_incidents#accept_proposal"
    route :post, "/api/v1/app/admin/monitors/:monitor_id/incidents/:id/investigation/reject", to: "api/v1/app/admin/monitor_incidents#reject_proposal"
    route :post, "/api/v1/app/admin/monitors/:id/versions/:number/approve", to: "api/v1/app/admin/monitor_versions#approve"
    route :post, "/api/v1/app/admin/monitors/:id/versions/:number/reject", to: "api/v1/app/admin/monitor_versions#reject"
    route :get, "/api/v1/app/admin/monitors/runs/:id", to: "api/v1/app/admin/monitor_runs#show"
    route :post, "/api/v1/app/admin/monitors/runs/:id/run_again", to: "api/v1/app/admin/monitor_runs#run_again"
    route :get, "/api/v1/app/admin/monitors/runs/:run_id/artifacts/:id", to: "api/v1/app/admin/monitor_runs#artifact"
    # The admin pages are single-page-app shells: declaring the browser paths
    # lets the plugin route resolver serve them.
    route :get, "/admin/monitors", to: "spa#show"
    route :get, "/admin/monitors/runs/:id", to: "spa#show"
    route :get, "/admin/monitors/new", to: "spa#show"
    route :get, "/admin/monitors/targets", to: "spa#show"
    route :get, "/admin/monitors/modules", to: "spa#show"
    route :get, "/admin/monitors/templates", to: "spa#show"
    route :get, "/admin/monitors/:id/edit", to: "spa#show"
    route :get, "/admin/monitors/:id", to: "spa#show"
    route :get, "/monitors/incidents", to: "spa#show"

    frontend routes: {
               "monitors/MonitorsPage" => "app/frontend/routes/MonitorsPage.tsx",
               "monitors/MonitorIncidentsPage" => "app/frontend/routes/MonitorIncidentsPage.tsx"
             },
             i18n: [ "app/frontend/i18n/locales/*/monitors.json" ]
    config_schema [
        {
          key: "runner_pool_size",
          label: "Runner pool size",
          type: :integer,
          default: 2,
          required: false,
          description: "How many monitor runs one worker executes at the same time. Each run is one Node process."
        },
        {
          key: "step_result_retention_days",
          label: "Step result retention",
          type: :integer,
          default: 90,
          required: false,
          description: "Days to keep step results. Older results are purged by a recurring job."
        },
        {
          key: "artifact_retention_days",
          label: "Artifact retention",
          type: :integer,
          default: 14,
          required: false,
          description: "Days to keep screenshots, request and response bodies and logs. Older artifacts are purged by a recurring job."
        }
      ]
  end
end
