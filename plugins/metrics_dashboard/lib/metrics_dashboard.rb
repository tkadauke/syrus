require "metrics_dashboard/tab"

module MetricsDashboard
  extend Syrus::Host::PluginApi

  # How often a sample lands: `tick_interval` below, since the plugin tick
  # scheduler fires 1-minute ticks every minute. (It used to fire them every
  # other minute, a scheduler bug, which made the measured period ~89s and is
  # why the buckets were once wider.) DashboardPayload holds every bucket to at
  # least twice this, so jitter never leaves one empty.
  SAMPLE_INTERVAL = 60.seconds

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "metrics_dashboard" do
    provides "data_invariants:rule_pack" => "MetricsDashboard"
    requires_syrus nil
    experimental true
    display_name "Metrics Dashboard"
    description "Charts Syrus's own metrics -- queue health, throughput, feature usage -- without needing Prometheus."
    long_description "Metrics Dashboard records the metrics Syrus already exposes on /metrics and charts them in the app, so a single-host install gets operational history with no extra infrastructure to run.\n\nIt reads the same data an external Prometheus would scrape, which means the built-in charts and a Grafana dashboard cannot disagree. It is deliberately not a query builder: it answers a fixed set of questions -- is the queue keeping up, what is landing, which features are used -- and an install that outgrows it can point real Prometheus at the same endpoint and turn this off.\n\nRecording stops when the plugin is disabled."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/metrics_dashboard.svg"
    author "Thomas Kadauke"
    category "observability"
    default_enabled false
    disableable true

    # Other plugins contribute their own dashboard tab through this point
    # (see lib/metrics_dashboard/tab.rb) without metrics_dashboard ever
    # naming them -- the same reverse-registration shape as core's ui_slot,
    # but hosted here rather than in core's own EXTENSION_POINTS/
    # INTERFACE_FOR, because the consumer (this plugin, off by default) is
    # itself optional. See docs/engineering/conventions/plugins/authoring.md's "Hosting a point
    # for other plugins".
    hosts [ :tab ]

    lifecycle callback_providers: "MetricsDashboard::Callbacks"
    data_policy retention_policies: "MetricsDashboard::RetentionPolicy"
    provides sidebar_pages: "MetricsDashboard::SidebarPages"

    # PluginTickSchedulerJob only ticks enabled, healthy plugins, so recording
    # stops when the plugin is disabled without any flag of our own to keep in
    # sync. A disabled plugin that kept writing rollup rows would be a plugin
    # you cannot actually turn off.
    tick_interval 1.minute

    route :get, "/api/v1/app/admin/metrics_dashboard", to: "api/v1/app/admin/metrics_dashboard#show"
    route :get, "/api/v1/admin/metrics_dashboard/samples", to: "api/v1/admin/metrics_dashboard_samples#index"

    frontend routes: {
          "metrics_dashboard/MetricsDashboard" => "app/frontend/routes/MetricsDashboard.tsx"
        },
        i18n: [ "app/frontend/i18n/locales/*/metrics_dashboard.json" ]

    # The rows need no teardown declared here: metrics_dashboard_samples carries
    # the plugin's name, so Syrus::PluginPurge finds and drops the table when the
    # plugin is uninstalled.
  end
end
