module Monitors
  extend Syrus::Host::PluginApi

  FILTER_CHIPS = {
    "name"         => "Filters::Chips::Monitors::Name",
    "state"        => "Filters::Chips::Monitors::State",
    "alert_policy" => "Filters::Chips::Monitors::AlertPolicy"
  }.freeze

  syrus_plugin "monitors" do
    requires_syrus nil
    experimental true
    display_name "Monitors"
    description "Deterministic end-to-end monitors: targets, versioned check definitions and the rule service that validates and approves changes."
    long_description "Monitors runs short deterministic checks against deployed apps and starts an agent only when a confirmed failure needs investigating. This first part of the plugin provides the records (targets, monitors, immutable versions and shared script modules) and the rule service, the single entry point that validates a definition, resolves credentials and variables, creates versions, diffs them and holds any change that loosens a check until an operator approves it. A scheduler starts each monitor on its interval, a monitor can be run by hand, and a definition must pass a dry run against its target before it is saved. The Monitors page lists every monitor with its state, 30-day pass rate and duration sparkline, shows the runs executing now with live step progress, and opens any run in an inspector with each step's outcome, evidence and timings."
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
    lifecycle callback_providers: "Monitors::Callbacks"
    provides sidebar_pages: "Monitors::SidebarPages"
    surface filter_subjects: { monitor: { model: "Monitors::Monitor", chips: FILTER_CHIPS } }

    route :get, "/api/v1/app/monitors", to: "api/v1/app/monitors#index"
    route :get, "/api/v1/app/monitors/in_flight", to: "api/v1/app/monitors#in_flight"
    route :get, "/api/v1/app/monitors/runs/:id", to: "api/v1/app/monitors#show_run"
    route :post, "/api/v1/app/monitors/runs/:id/run_again", to: "api/v1/app/monitors#run_again"
    route :get, "/api/v1/app/monitors/artifacts/:id/content", to: "api/v1/app/monitors#artifact_content"

    frontend routes: { "monitors/Monitors" => "app/frontend/routes/Monitors.tsx" },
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
