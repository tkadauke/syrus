module Monitors
  extend Syrus::Host::PluginApi

  syrus_plugin "monitors" do
    requires_syrus nil
    experimental true
    display_name "Monitors"
    description "Deterministic end-to-end monitors: targets, versioned check definitions and the rule service that validates and approves changes."
    long_description "Monitors runs short deterministic checks against deployed apps and starts an agent only when a confirmed failure needs investigating. This first part of the plugin provides the records (targets, monitors, immutable versions and shared script modules) and the rule service, the single entry point that validates a definition, resolves credentials and variables, creates versions, diffs them and holds any change that loosens a check until an operator approves it. A scheduler starts each monitor on its interval, a monitor can be run by hand, and a definition must pass a dry run against its target before it is saved."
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
