require "rails_helper"

RSpec.describe "API: /api/v1/admin/plugins", type: :request do
  let(:admin) { Factories.user(admin: true) }
  let(:admin_token) { admin.generate_api_token! }

  def auth = { "Authorization" => "Bearer #{admin_token}" }
  def parse_body = JSON.parse(response.body)

  after { Syrus::PluginRegistry.reset! }

  it "401s without a token" do
    get "/api/v1/admin/plugins"

    expect(response).to have_http_status(:unauthorized)
  end

  it "returns registered plugins" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: "api-plugin",
      version: "2.0.0",
      provides: { agent_provider: AdminPluginsSpec::AvailableProvider }
    )

    get "/api/v1/admin/plugins", headers: auth

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("plugins").sole).to include("name" => "api-plugin", "version" => "2.0.0")
  end

  it "exposes manifest-only capability declarations on plugin detail" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::Plugin::Family.reset!
    Syrus::Plugin::Family.define(:api_family) do
      shape :facet
      capability :items, composition: :collect, absent: [], tier: :stable, context: "ApiContext"
    end
    declaration = Syrus::Plugin::FamilyDeclaration.build(
      family: :api_family, provider: "UnloadedApiPlugin::Provider", implements: %i[items]
    )
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "api-family-plugin", version: "1", family_provides: [ declaration ])

    get "/api/v1/admin/plugins", headers: auth

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("plugins").sole.fetch("capabilities")).to contain_exactly(
      "family" => "api_family", "capability" => "items", "provider" => "UnloadedApiPlugin::Provider",
      "key" => nil, "tier" => "stable", "priority" => 100
    )
    expect(Object.const_defined?(:UnloadedApiPlugin)).to be(false)
  ensure
    Syrus::PluginRegistry.reset!
    Syrus::Plugin::Family.restore_built_ins!
  end

  it "falls back to the SPQR eagle icon when the manifest has no icon_url" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "api-iconless-plugin", version: "1.0.0")

    get "/api/v1/admin/plugins", headers: auth

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("plugins").sole).to include("icon_url" => "/plugin-icons/spqr_eagle.svg")
  end

  it "filters plugins by a full text search query" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: "api-search-target-plugin",
      display_name: "Weather Radar",
      version: "1.0.0",
      description: "Watches storms roll in.",
      provides: { agent_provider: AdminPluginsSpec::AvailableProvider }
    )
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: "api-search-other-plugin",
      display_name: "Ticket Sync",
      version: "1.0.0",
      description: "Keeps issues in sync."
    )

    get "/api/v1/admin/plugins", params: { q: "storms" }, headers: auth

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("plugins").map { |p| p["name"] }).to eq([ "api-search-target-plugin" ])
  end

  it "toggles installed plugins through the token admin API" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: "api-toggle-plugin",
      version: "2.0.0",
      provides: { agent_provider: AdminPluginsSpec::AvailableProvider }
    )

    post "/api/v1/admin/plugins/api-toggle-plugin/disable", headers: auth

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "ok" => true,
      "plugin" => { "name" => "api-toggle-plugin", "enabled" => false }
    )
  end

  it "cascades enabling a plugin's dependencies through the token admin API" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "api-ruby-plugin", version: "1.0.0")
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "api-rails-plugin", version: "1.0.0", depends_on: [ "api-ruby-plugin" ])
    PluginRecord.find_by!(name: "api-ruby-plugin").update!(enabled: false)
    PluginRecord.find_by!(name: "api-rails-plugin").update!(enabled: false)

    post "/api/v1/admin/plugins/api-rails-plugin/enable", headers: auth

    expect(response).to have_http_status(:ok)
    expect(PluginRecord.find_by!(name: "api-ruby-plugin").enabled).to be(true)
    expect(PluginRecord.find_by!(name: "api-rails-plugin").enabled).to be(true)
  end

  it "blocks experimental dependency cascades through the token admin API" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(disableable: true, requires_syrus: nil, name: "api-experimental-dependency", version: "1.0.0", experimental: true, default_enabled: false)
    Syrus::PluginRegistry.register(disableable: true, experimental: false, requires_syrus: nil, name: "api-stable-plugin", version: "1.0.0", default_enabled: false, depends_on: [ "api-experimental-dependency" ])

    post "/api/v1/admin/plugins/api-stable-plugin/enable", headers: auth

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("beta_mode_not_enabled")
    expect(parse_body.fetch("blocked_experimental_plugins")).to eq([
      { "name" => "api-experimental-dependency", "display_name" => "Api Experimental Dependency" }
    ])
    expect(PluginRecord.find_by!(name: "api-stable-plugin").enabled).to be(false)
    expect(PluginRecord.find_by!(name: "api-experimental-dependency").enabled).to be(false)
  end

  it "warns instead of disabling when other enabled plugins depend on the target" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "api-ruby-dep-plugin", version: "1.0.0")
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "api-rails-dep-plugin", version: "1.0.0", depends_on: [ "api-ruby-dep-plugin" ])

    post "/api/v1/admin/plugins/api-ruby-dep-plugin/disable", headers: auth

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["requires_confirmation"]).to be(true)
    expect(body["dependents"]).to eq([ "api-rails-dep-plugin" ])
    expect(PluginRecord.find_by!(name: "api-ruby-dep-plugin").enabled).to be(true)
    expect(PluginRecord.find_by!(name: "api-rails-dep-plugin").enabled).to be(true)
  end

  it "cascades disabling a plugin's dependents once confirmed" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "api-ruby-confirm-plugin", version: "1.0.0")
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "api-rails-confirm-plugin", version: "1.0.0", depends_on: [ "api-ruby-confirm-plugin" ])

    post "/api/v1/admin/plugins/api-ruby-confirm-plugin/disable",
         params: { confirm_cascade: true }, headers: auth

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "ok" => true,
      "plugin" => { "name" => "api-ruby-confirm-plugin", "enabled" => false }
    )
    expect(PluginRecord.find_by!(name: "api-ruby-confirm-plugin").enabled).to be(false)
    expect(PluginRecord.find_by!(name: "api-rails-confirm-plugin").enabled).to be(false)
  end

  it "rejects disabling a plugin through the token admin API while it is in use" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: "api-used-plugin",
      version: "2.0.0",
      provides: { agent_provider: AdminPluginsSpec::AvailableProvider }
    )
    admin.update!(agent_provider: "available")

    post "/api/v1/admin/plugins/api-used-plugin/disable", headers: auth

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error", "code")).to eq("plugin_in_use")
  end

  it "401s GET config without a token" do
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: "api-config-plugin",
      version: "1.0.0",
      provides: { agent_provider: AdminPluginsSpec::AvailableProvider },
      config_schema: [ { key: "hostname", label: "Hostname", type: :string } ]
    )

    get "/api/v1/admin/plugins/api-config-plugin/config"

    expect(response).to have_http_status(:unauthorized)
  end

  it "returns config_schema and current config via bearer token" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: "api-schema-plugin",
      version: "1.0.0",
      provides: { agent_provider: AdminPluginsSpec::AvailableProvider },
      config_schema: [
        { key: "hostname", label: "Hostname", type: :string },
        { key: "auth_key", label: "Auth Key", type: :secret_env, env_var: "TS_TEST_AUTHKEY" }
      ]
    )

    get "/api/v1/admin/plugins/api-schema-plugin/config", headers: auth

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["config_schema"]).to contain_exactly(
      include("key" => "hostname", "type" => "string"),
      include("key" => "auth_key", "type" => "secret_env")
    )
    expect(body["config"]["auth_key"]).to eq("present" => false)
    expect(body["config"]["hostname"]).to be_nil
  end

  it "persists non-secret config values via PATCH and ignores secret keys" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: "api-writable-plugin",
      version: "1.0.0",
      provides: { agent_provider: AdminPluginsSpec::AvailableProvider },
      config_schema: [
        { key: "hostname", label: "Hostname", type: :string },
        { key: "auth_key", label: "Auth Key", type: :secret_env, env_var: "TS_TEST_AUTHKEY" }
      ]
    )

    patch "/api/v1/admin/plugins/api-writable-plugin/config",
          headers: auth,
          params: { config: { hostname: "myhost", auth_key: "should-not-be-stored" } }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["config"]["hostname"]).to eq("myhost")
    record = PluginRecord.find_by!(name: "api-writable-plugin")
    expect(record.config.to_h["settings"]).to eq("hostname" => "myhost")
    expect(record.config.to_h["settings"]).not_to have_key("auth_key")
  end

  it "validates PATCH config with per-field 422 errors and audits the api source" do
    admin_token
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: "api-audit-plugin", version: "1.0.0",
      provides: { agent_provider: AdminPluginsSpec::AvailableProvider },
      config_schema: [ { key: "workers", label: "Workers", type: :integer } ])

    patch "/api/v1/admin/plugins/api-audit-plugin/config", params: { config: { workers: "x" } }.to_json,
          headers: auth.merge("Content-Type" => "application/json")
    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "issues")).to include("workers")
    expect(PluginConfigAuditEvent.count).to eq(0)

    patch "/api/v1/admin/plugins/api-audit-plugin/config", params: { config: { workers: 3 } }.to_json,
          headers: auth.merge("Content-Type" => "application/json")
    expect(response).to have_http_status(:ok)
    expect(PluginConfigAuditEvent.last).to have_attributes(source: "api", actor_user_id: admin.id, new_values: { "workers" => 3 })
  end
end
