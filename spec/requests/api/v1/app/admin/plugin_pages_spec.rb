require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/plugin_pages", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:non_admin) do
    admin
    Factories.user(admin: false)
  end

  def parse_body = JSON.parse(response.body)

  after { Syrus::PluginRegistry.reset! }

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/admin/plugin_pages"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "403s with a JSON error for non-admin users" do
    sign_in_as(non_admin)

    get "/api/v1/app/admin/plugin_pages"

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "projects only the retention registry identity and capability for every table" do
    sign_in_as(admin)
    get "/api/v1/app/admin/plugin_pages"
    tables = parse_body.dig("settings", "tables")
    expect(tables).to match_array(RetentionPolicyRegistry.definitions.map do |row|
      { "key" => row.key.to_s, "table_name" => row.table_name.to_s, "archivable" => row.archivable }
    end)
    expect(tables.pluck("key")).to eq(tables.pluck("key").uniq)
  end

  it "returns admin pages from enabled plugins" do
    sign_in_as(admin)
    Syrus::PluginRegistry.reset!
    page_provider = Class.new do
      include Syrus::Plugin::AdminPage

      def self.admin_pages
        [
          {
            id: "dev.performance",
            label: "Performance",
            label_key: "dev:nav_performance",
            path: "/admin/performance",
            paths: [ "/admin/performance", "/admin/performance/:id/edit" ],
            authorize_path: ->(path) { path != "/admin/performance/2/edit" },
            component: "dev/AdminPerformance",
            order: 50,
            group_id: "observability",
            settings: [
              { id: "limit", label_key: "admin:settings.max_job_failures_label", value: "sensitive" },
              { id: "nested", path: "/admin/performance/1/edit", label_key: "admin:settings.max_job_failures_label" },
              { id: "denied", path: "/admin/performance/2/edit", label_key: "admin:settings.max_job_failures_label" },
              { id: "other", path: "/admin/users", label_key: "admin:settings.max_job_failures_label" },
              { id: "unsafe", path: "/admin/performance/../edit", label_key: "admin:settings.max_job_failures_label" },
              { id: "bad#fragment", label_key: "admin:settings.max_job_failures_label" }
            ]
          },
          {
            id: "dev.private", label: "Private", path: "/admin/private", authorize_path: ->(_) { false }
          }
        ]
      end
    end
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "page-plugin",
      version: "0.1.0", provides: { admin_page: page_provider }, config_schema: [
        { key: "limit", type: :integer, label: "Worker limit", default: 12345 },
        { key: "private_key", type: :secret_env, env_var: "EXAMPLE_SECRET" }
      ])

    get "/api/v1/app/admin/plugin_pages"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("settings", "plugins")).to include(include("name" => "page-plugin",
      "fields" => [ { "key" => "limit", "label" => "Worker limit" } ]))
    expect(parse_body.dig("pages", 0, "settings")).to contain_exactly(
      { "id" => "limit", "label" => a_kind_of(String) },
      { "id" => "nested", "label" => a_kind_of(String), "path" => "/admin/performance/1/edit" }
    )
    expect(parse_body.fetch("pages")).to contain_exactly(
      include(
        "id" => "dev.performance",
        "label" => "Performance",
        "label_key" => "dev:nav_performance",
        "path" => "/admin/performance",
        "paths" => [ "/admin/performance", "/admin/performance/:id/edit" ],
        "component" => "dev/AdminPerformance",
        "order" => 50,
        "group_id" => "observability"
      )
    )
  end

  it "returns syrus_dev admin page metadata from the plugin contract", requires_plugin: "syrus_dev" do
    sign_in_as(admin)
    PluginRecord.find_by!(name: "syrus_dev").update!(enabled: true)
    allow(OperationalLogging).to receive(:enabled_for_instance?).and_return(true)

    get "/api/v1/app/admin/plugin_pages"

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("pages")).to include(
      include(
        "id" => "syrus_dev.performance",
        "label_key" => "syrus_dev:nav_performance",
        "path" => "/admin/performance",
        "paths" => [ "/admin/performance" ],
        "component" => "syrus_dev/AdminPerformance",
        "group_id" => "observability"
      ),
      include(
        "id" => "syrus_dev.design_system",
        "label_key" => "syrus_dev:nav_design_system",
        "path" => "/admin/design_system",
        "paths" => [ "/admin/design_system" ],
        "component" => "syrus_dev/AdminDesignSystem",
        "group_id" => "system"
      )
    )
  end

  it "returns the admin-wide Agent Activity page metadata from the plugin contract", requires_plugin: "agent_activity" do
    sign_in_as(admin)

    get "/api/v1/app/admin/plugin_pages"

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("pages")).to include(
      include(
        "id" => "agent_activity.admin",
        "label_key" => "agent_activity:nav_admin_agent_activity",
        "path" => "/admin/agent_activity",
        "paths" => include("/admin/agent_activity"),
        "component" => "agent_activity/AdminAgentActivity",
        "group_id" => "operations"
      )
    )
  end

  it "omits the syrus_dev operational logs page while operational log indexing is disabled", requires_plugin: "syrus_dev" do
    sign_in_as(admin)
    PluginRecord.find_by!(name: "syrus_dev").update!(enabled: true)
    allow(OperationalLogging).to receive(:enabled_for_instance?).and_return(false)

    get "/api/v1/app/admin/plugin_pages"

    expect(response).to have_http_status(:ok)
    page_ids = parse_body.fetch("pages").map { |page| page.fetch("id") }
    expect(page_ids).to include("syrus_dev.performance")
    expect(page_ids).not_to include("syrus_dev.operational_logs")
  end

  it "omits admin pages from disabled plugins" do
    sign_in_as(admin)
    Syrus::PluginRegistry.reset!
    page_provider = Class.new do
      include Syrus::Plugin::AdminPage
      def self.admin_pages = [ { id: "hidden", label: "Hidden", path: "/admin/hidden" } ]
    end
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "page-plugin",
      version: "0.1.0", provides: { admin_page: page_provider }, config_schema: [
        { key: "limit", type: :integer, label: "Worker limit", default: 12345 },
        { key: "private_key", type: :secret_env, env_var: "EXAMPLE_SECRET" }
      ])
    PluginRecord.find_by!(name: "page-plugin").update!(enabled: false)

    get "/api/v1/app/admin/plugin_pages"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("v" => 1, "pages" => [])
    expect(parse_body.dig("settings", "plugins")).to include(include("name" => "page-plugin", "fields" => []))
  end
end
