module AlertmanagerInvestigations
  extend Syrus::Host::PluginApi

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "alertmanager_investigations" do
    provides "data_invariants:rule_pack" => "AlertmanagerInvestigations"
    requires_syrus nil
    display_name "Alertmanager Investigations"
    description "Polls Alertmanager firing alerts and files read-only investigation Jobs for alerts with git-backed runbooks."
    long_description "Alertmanager Investigations polls the Alertmanager API for firing alerts. " \
      "Alerts are escalated only when their runbook annotation matches an operator allowlist and " \
      "resolves to an opted-in file on the repository's default branch. The plugin " \
      "deduplicates by Alertmanager fingerprint and blocks concurrent investigations for the same host."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/alertmanager_investigations.svg"
    author "Thomas Kadauke"
    category "observability"
    experimental true
    default_enabled false
    disableable true
    tick_interval 1.minute

    config_schema [
      {
        key: "base_url",
        label: "Alertmanager URL",
        type: :string,
        required: false,
        description: "Base URL for Alertmanager. Falls back to ALERTMANAGER_URL."
      },
      {
        key: "bearer_token",
        label: "Bearer token",
        type: :secret_env,
        env_var: "ALERTMANAGER_BEARER_TOKEN",
        required: false,
        description: "Optional bearer token for Alertmanager."
      },
      {
        key: "rate_limit_minutes",
        label: "Fingerprint window",
        type: :integer,
        default: 30,
        required: false,
        description: "Minutes before the same alert fingerprint may file another investigation."
      },
      {
        key: "host_label",
        label: "Host label",
        type: :string,
        default: "instance",
        required: false,
        description: "Primary alert label used to prevent concurrent investigations for the same host."
      },
      {
        key: "max_jobs_per_tick",
        label: "Jobs per poll",
        type: :integer,
        default: 5,
        required: false,
        description: "Maximum investigation Jobs created during one Alertmanager poll."
      },
      {
        key: "max_open_jobs_per_repository",
        label: "Open Jobs per repository",
        type: :integer,
        default: 10,
        required: false,
        description: "Maximum open Alertmanager investigation Jobs for one repository."
      },
      {
        key: "allowed_runbooks",
        label: "Allowed runbooks",
        type: :string,
        required: true,
        description: "Newline-separated OWNER/REPO:path/prefix entries. Only opted-in runbooks on each repository's default branch are accepted."
      }
    ]

    lifecycle callback_providers: "AlertmanagerInvestigations::Callbacks"
  end
end
