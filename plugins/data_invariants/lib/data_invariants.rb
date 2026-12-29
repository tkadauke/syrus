module DataInvariants
  extend Syrus::Host::PluginApi

  syrus_plugin "data_invariants" do
    requires_syrus nil
    experimental true
    display_name "Data Invariants"
    description "Versioned SQL rules for detecting inconsistent data in Syrus and external databases."
    long_description "Data Invariants stores database targets and SQL rules. Each returned row represents a violation. Administrators can inspect rule settings and targets without exposing SQL or credentials. External adapters support read-only checks. Enabled rules run on a schedule or by manual request. Checks do not file Jobs."
    homepage "https://github.com/tkadauke/syrus"
    author "Thomas Kadauke"
    category "observability"
    icon_url "/plugin-icons/data_invariants.svg"
    default_enabled false
    disableable true
    depends_on [ "credential_store" ]
    optionally_depends_on [ "mysql_db_browser" ]
    credential_types [
      { name: "data_invariants.postgresql", label: "Data Invariants PostgreSQL", description: "PostgreSQL read-only login for Data Invariants." }
    ]

    metrics do
      gauge :checks_due, comment: "Queued checks ready to run"
      gauge :checks_running, comment: "Checks holding a target slot"
      gauge :checks_failed, comment: "Failed or unavailable checks in the past five minutes"
      gauge :scan_lag_seconds, comment: "Seconds overdue for the oldest queued check"
      gauge :cursor_age_seconds, comment: "Age of the oldest active version's last completed cursor in seconds"
      gauge :violations_open, comment: "Unresolved violation episodes"
      gauge :violations_recurring, comment: "Open violations with a prior resolved episode"
      gauge :pages, comment: "Page attempts on checks updated in the past five minutes"
      gauge :rows, comment: "Rows read by checks updated in the past five minutes"
      gauge :bytes, comment: "JSON bytes read by checks updated in the past five minutes"
      gauge :query_ms, comment: "Query milliseconds on checks updated in the past five minutes"
      gauge :deferrals, comment: "Deferrals and queue pressure skips on checks updated in the past five minutes"
      sampler MetricsSampler
    end

    tick_interval 1.minute
    home_queue :plugin_data_invariants_maintenance
    lifecycle callback_providers: "DataInvariants::Callbacks"

    provides admin_pages: "DataInvariants::AdminPages"
    frontend routes: { "data_invariants/AdminRules" => "app/frontend/routes/AdminRules.tsx" },
      i18n: [ "app/frontend/i18n/locales/*/data_invariants.json" ]
    route :get, "/admin/data_invariants", to: "spa#show"
    route :get, "/api/v1/app/admin/data_invariants/rules", to: "api/v1/app/admin/data_invariants#rules"
    route :post, "/api/v1/app/admin/data_invariants/rules/:id/activate", to: "api/v1/app/admin/data_invariants#activate"
    route :post, "/api/v1/app/admin/data_invariants/rules/:id/disable", to: "api/v1/app/admin/data_invariants#disable"
    route :post, "/api/v1/admin/data_invariants/rules/:id/activate", to: "api/v1/admin/data_invariants#activate"
    route :post, "/api/v1/admin/data_invariants/rules/:id/disable", to: "api/v1/admin/data_invariants#disable"

    toolkit chat_tools: "DataInvariants::ChatToolSet", permissions: "DataInvariants::PermissionProvider"
    route :get, "/api/v1/admin/data_invariants/targets", to: "api/v1/admin/data_invariants#targets"
    route :get, "/api/v1/admin/data_invariants/rules", to: "api/v1/admin/data_invariants#rules"
    route :post, "/api/v1/admin/data_invariants/rules/:id/checks", to: "api/v1/admin/data_invariants#create_check"
    route :get, "/api/v1/admin/data_invariants/checks/:id", to: "api/v1/admin/data_invariants#check"
    route :post, "/api/v1/admin/data_invariants/checks/:id/cancel", to: "api/v1/admin/data_invariants#cancel_check"
  end
end
