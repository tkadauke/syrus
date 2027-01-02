module DataInvariants
  extend Syrus::Host::PluginApi

  PATHS = %w[/data_invariants /data_invariants/targets /data_invariants/targets/:target_id
    /data_invariants/rules /data_invariants/rules/:rule_id /data_invariants/rules/:rule_id/versions/:version_id
    /data_invariants/checks /data_invariants/checks/:check_id
    /data_invariants/violations /data_invariants/violations/:violation_id].freeze

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "data_invariants" do
    hosts :rule_pack
    provides work_policy: "DataInvariants::MonitorBridge", provisional: %i[invariant_reports]
    provides "data_invariants:rule_pack" => "DataInvariants"
    requires_syrus nil
    experimental true
    display_name "Data Invariants"
    description "Versioned SQL rules for detecting inconsistent data in Syrus and external databases."
    long_description "Data Invariants stores database targets and SQL rules. Each returned row represents a violation. Authorized operators can inspect check history, test queries and publish immutable versions from the sidebar. Separate grants control reading, editing, testing, activation, execution, cursor changes and connection management. External adapters support read-only checks. Enabled rules run on a schedule or by manual request. Job filing requires an explicit rule policy."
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

    surface filter_subjects: { invariant_violation: { model: "DataInvariants::Violation", chips: {
      "search" => "DataInvariants::ViolationFilter::Search",
      "status" => "DataInvariants::ViolationFilter::Status"
    } } }
    provides sidebar_pages: "DataInvariants::SidebarPages"
    provides navigation_provider: "DataInvariants::RuleNavigation"
    provides action_provider: "DataInvariants::InvariantActions"
    frontend routes: { "data_invariants/Rules" => "app/frontend/routes/Rules.tsx" },
      i18n: [ "app/frontend/i18n/locales/*/data_invariants.json" ]
    DataInvariants::PATHS.each do |path|
      route :get, path, to: "spa#sidebar"
      route :get, "/admin#{path}", to: "spa#sidebar"
    end
    route :get, "/api/v1/app/admin/data_invariants/rules", to: "api/v1/app/admin/data_invariants#rules"
    route :post, "/api/v1/app/admin/data_invariants/rules/:id/activate", to: "api/v1/app/admin/data_invariants#activate"
    route :post, "/api/v1/app/admin/data_invariants/rules/:id/disable", to: "api/v1/app/admin/data_invariants#disable"
    route :post, "/api/v1/admin/data_invariants/rules/:id/activate", to: "api/v1/admin/data_invariants#activate"
    route :post, "/api/v1/admin/data_invariants/rules/:id/disable", to: "api/v1/admin/data_invariants#disable"

    route :get, "/api/v1/app/data_invariants", to: "api/v1/app/data_invariants#index"
    route :get, "/api/v1/app/data_invariants/targets", to: "api/v1/app/data_invariants#targets"
    route :get, "/api/v1/app/data_invariants/targets/:target_id", to: "api/v1/app/data_invariants#target"
    route :get, "/api/v1/app/data_invariants/rules", to: "api/v1/app/data_invariants#rules"
    route :get, "/api/v1/app/data_invariants/rules/:rule_id", to: "api/v1/app/data_invariants#rule"
    route :get, "/api/v1/app/data_invariants/rules/:rule_id/versions/:version_id", to: "api/v1/app/data_invariants#version"
    route :get, "/api/v1/app/data_invariants/violations", to: "api/v1/app/data_invariants#violations"
    route :get, "/api/v1/app/data_invariants/violations/:violation_id", to: "api/v1/app/data_invariants#violation"
    route :post, "/api/v1/app/data_invariants/violations/:violation_id/disposition", to: "api/v1/app/data_invariants#disposition"
    route :post, "/api/v1/app/data_invariants/violations/:violation_id/recheck", to: "api/v1/app/data_invariants#recheck"
    route :get, "/api/v1/app/data_invariants/checks", to: "api/v1/app/data_invariants#checks"
    route :get, "/api/v1/app/data_invariants/checks/:check_id", to: "api/v1/app/data_invariants#check"
    route :post, "/api/v1/app/data_invariants/checks/:check_id/cancel", to: "api/v1/app/data_invariants#cancel_check"
    route :post, "/api/v1/app/data_invariants/targets", to: "api/v1/app/data_invariants#create_target"
    route :post, "/api/v1/app/data_invariants/targets/:target_id", to: "api/v1/app/data_invariants#update_target"
    route :post, "/api/v1/app/data_invariants/targets/:target_id/rules", to: "api/v1/app/data_invariants#create_rule"
    route :post, "/api/v1/app/data_invariants/targets/:target_id/test", to: "api/v1/app/data_invariants#preview"
    route :post, "/api/v1/app/data_invariants/rules/:rule_id/versions", to: "api/v1/app/data_invariants#publish"
    route :post, "/api/v1/app/data_invariants/rules/:rule_id/test", to: "api/v1/app/data_invariants#test"
    route :post, "/api/v1/app/data_invariants/rules/:rule_id/activate", to: "api/v1/app/data_invariants#activate"
    route :post, "/api/v1/app/data_invariants/rules/:rule_id/disable", to: "api/v1/app/data_invariants#disable"
    route :post, "/api/v1/app/data_invariants/rules/:rule_id/checks", to: "api/v1/app/data_invariants#run"
    route :post, "/api/v1/app/data_invariants/rules/:rule_id/schedule", to: "api/v1/app/data_invariants#schedule"
    route :post, "/api/v1/app/data_invariants/rules/:rule_id/file_job", to: "api/v1/app/data_invariants#file_job"
    route :post, "/api/v1/app/data_invariants/rules/:rule_id/job_policy", to: "api/v1/app/data_invariants#job_policy"
    toolkit chat_tools: "DataInvariants::ChatToolSet", permissions: "DataInvariants::PermissionProvider"
    route :get, "/api/v1/admin/data_invariants/targets", to: "api/v1/admin/data_invariants#targets"
    route :get, "/api/v1/admin/data_invariants/rules", to: "api/v1/admin/data_invariants#rules"
    route :post, "/api/v1/admin/data_invariants/rules/:id/checks", to: "api/v1/admin/data_invariants#create_check"
    route :get, "/api/v1/admin/data_invariants/checks/:id", to: "api/v1/admin/data_invariants#check"
    route :post, "/api/v1/admin/data_invariants/checks/:id/cancel", to: "api/v1/admin/data_invariants#cancel_check"
  end
end
