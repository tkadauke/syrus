module Monitors
  extend Syrus::Host::PluginApi

  syrus_plugin "monitors" do
    requires_syrus nil
    experimental true
    display_name "Monitors"
    description "Deterministic end-to-end monitors: targets, versioned check definitions and the rule service that validates and approves changes."
    long_description "Monitors runs short deterministic checks against deployed apps and starts an agent only when a confirmed failure needs investigating. This first part of the plugin provides the records (targets, monitors, immutable versions and shared script modules) and the rule service, the single entry point that validates a definition, resolves credentials and variables, creates versions, diffs them and holds any change that loosens a check until an operator approves it."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/monitors.svg"
    author "Thomas Kadauke"
    category "tooling"
    default_enabled false
    disableable true
    depends_on [ "credential_store" ]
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
          description: "Days to keep step results. Applied when run retention is added."
        },
        {
          key: "artifact_retention_days",
          label: "Artifact retention",
          type: :integer,
          default: 14,
          required: false,
          description: "Days to keep screenshots, request and response bodies and logs. Applied when run retention is added."
        }
      ]
  end
end
