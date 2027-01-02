require "rails_helper"

RSpec.describe "API: admin plugin services", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:manager) { "http://plugin-runtime:8080" }
  let(:configuration) { PluginRuntime::Configuration.new("SYRUS_PLUGIN_RUNTIME_URL" => manager, "SYRUS_PLUGIN_RUNTIME_TOKEN" => "t" * 32) }
  let(:provider) do
    Class.new do
      def self.service_name = "git-mirror"
      def self.service_spec = { image: "ghcr.io/tkadauke/syrus-plugin-git-mirror:1", internal_port: 8080 }
      def self.service_details(endpoint:) = { summary: [ { label_key: "git_mirror:details.repositories", value: 1, format: "number" } ], endpoint: endpoint }
    end
  end

  before do
    PluginRecord.find_or_create_by!(name: "plugin_runtime").update!(enabled: true)
    allow(PluginRuntime).to receive(:enabled?).and_return(true)
    allow(PluginRuntime::Configuration).to receive(:current).and_return(configuration)
    allow(PluginRuntime::DesiredServices).to receive(:all)
      .and_return([ PluginRuntime::DesiredServices::Entry.new(name: "git-mirror", plugin: "git_mirror", provider: provider) ])
    stub_request(:get, "#{manager}/v1/volumes").to_return(status: 200, body: { volumes: [] }.to_json)
  end

  def json = JSON.parse(response.body)

  it "lists plugin services with their live state and the actions that apply" do
    stub_request(:get, "#{manager}/v1/services").to_return(status: 200, body: { services: [
      { service: "git-mirror", plugin: "git_mirror", state: "running", endpoint: "http://git-mirror:8080", container_id: "abc" },
      { service: "leftover", plugin: "old_plugin", state: "running", container_id: "def" }
    ] }.to_json)
    sign_in_as(admin)

    get "/api/v1/app/admin/plugin_services"

    expect(response).to have_http_status(:ok)
    expect(json).to include("mode" => "managed", "manageable" => true, "manager_error" => nil)
    expect(json).not_to have_key("volumes")
    services = json.fetch("services").index_by { |service| service.fetch("service") }
    mirror = services.fetch("git-mirror")
    leftover = services.fetch("leftover")
    expect(mirror).to include("service" => "git-mirror", "state" => "running", "desired" => true, "held" => false,
                              "actions" => a_collection_including(*%w[stop restart logs details]))
    expect(mirror.fetch("actions")).not_to include("start")
    expect(leftover).to include("service" => "leftover", "desired" => false, "actions" => [])
  end

  it "falls back to the last reconcile's view when the manager is unreachable" do
    stub_request(:get, "#{manager}/v1/services").to_raise(Errno::ECONNREFUSED)
    sign_in_as(admin)

    get "/api/v1/app/admin/plugin_services"

    expect(json["manager_error"]).to be_present
    expect(json["services"].sole).to include("service" => "git-mirror", "state" => "pending")
  end

  it "keeps the diagnostic index available when Plugin Runtime is disabled" do
    PluginRecord.find_by!(name: "plugin_runtime").update!(enabled: false)
    allow(PluginRuntime).to receive(:enabled?).and_return(false)
    allow(PluginRuntime::Configuration).to receive(:current).and_return(PluginRuntime::Configuration.new({}))
    sign_in_as(admin)

    get "/api/v1/app/admin/plugin_services"

    expect(response).to have_http_status(:ok)
    expect(json).to include("mode" => "external", "manageable" => false, "manager_error" => nil)
    expect(json["services"].sole).to include("service" => "git-mirror", "state" => "pending", "actions" => [])
  end

  it "stops a service and returns its status" do
    stub_request(:post, "#{manager}/v1/services/git-mirror/stop")
      .to_return(status: 200, body: { service: "git-mirror", state: "stopped" }.to_json)
    sign_in_as(admin)

    post "/api/v1/app/admin/plugin_services/git-mirror/stop"

    expect(response).to have_http_status(:ok)
    expect(json.dig("service", "state")).to eq("stopped")
    expect(PluginRuntime::Holds).to be_held("git-mirror")
  end

  it "returns logs" do
    stub_request(:get, "#{manager}/v1/services/git-mirror/logs?tail=100")
      .to_return(status: 200, body: { logs: "GET /v1/repositories 200\n", cursor: "2026-01-01T00:00:00Z" }.to_json)
    sign_in_as(admin)

    get "/api/v1/app/admin/plugin_services/git-mirror/logs", params: { tail: 100 }

    expect(json).to eq(
      "v" => ApiVersion::CURRENT,
      "service" => "git-mirror",
      "logs" => "GET /v1/repositories 200\n",
      "cursor" => "2026-01-01T00:00:00Z"
    )
  end

  it "answers 404 for a service no plugin provides and 503 when the manager is down" do
    sign_in_as(admin)
    post "/api/v1/app/admin/plugin_services/nope/restart"
    expect(response).to have_http_status(:not_found)

    stub_request(:post, "#{manager}/v1/services/git-mirror/restart").to_raise(Errno::ECONNREFUSED)
    post "/api/v1/app/admin/plugin_services/git-mirror/restart"
    expect(response).to have_http_status(:service_unavailable)
    expect(json.dig("error", "code")).to eq("runtime_unavailable")
  end

  it "refuses actions when services are managed outside Syrus" do
    allow(PluginRuntime::Configuration).to receive(:current).and_return(PluginRuntime::Configuration.new({}))
    sign_in_as(admin)

    post "/api/v1/app/admin/plugin_services/git-mirror/stop"

    expect(response).to have_http_status(:unprocessable_content)
    expect(json.dig("error", "code")).to eq("not_managed")
  end

  it "lists stored data and deletes what no running service uses" do
    stub_request(:get, "#{manager}/v1/services").to_return(status: 200, body: { services: [] }.to_json)
    stub_request(:get, "#{manager}/v1/volumes").to_return(status: 200, body: { volumes: [
      { name: "syrus_plugin_old_data", service: "old", plugin: "old_plugin", in_use: false, size_bytes: 4096 }
    ] }.to_json)
    remove = stub_request(:delete, "#{manager}/v1/volumes/syrus_plugin_old_data").to_return(status: 204, body: "")
    stub_request(:delete, "#{manager}/v1/volumes/syrus_plugin_git-mirror_data").to_return(status: 409, body: { error: "in use" }.to_json)
    sign_in_as(admin)

    get "/api/v1/app/admin/plugin_services", params: { view: "volumes" }
    expect(json["volumes"].sole).to include("name" => "syrus_plugin_old_data", "in_use" => false, "size_bytes" => 4096)

    delete "/api/v1/app/admin/plugin_services/volumes/syrus_plugin_old_data"
    expect(response).to have_http_status(:no_content)
    expect(remove).to have_been_requested

    delete "/api/v1/app/admin/plugin_services/volumes/syrus_plugin_git-mirror_data"
    expect(response).to have_http_status(:conflict)
    expect(json.dig("error", "code")).to eq("volume_in_use")
  end

  it "returns what a running service says about itself" do
    allow(PluginRuntime::Services).to receive(:endpoint_for).and_call_original
    allow(PluginRuntime::Services).to receive(:endpoint_for).with("git-mirror").and_return("http://git-mirror:8080")
    sign_in_as(admin)

    get "/api/v1/app/admin/plugin_services/git-mirror/details"

    expect(response).to have_http_status(:ok)
    expect(json.dig("details", "summary", 0, "value")).to eq(1)
    expect(json.dig("details", "endpoint")).to eq("http://git-mirror:8080")
  end

  it "paginates details and clamps a page beyond a shrinking result set" do
    rows = 101.times.map { |index| { "name" => "repository-#{index}" } }
    allow(provider).to receive(:service_details).and_return(
      { summary: [], table: { columns: [ { key: "name", label_key: "name", format: "text" } ], rows: rows } }
    )
    allow(PluginRuntime::Services).to receive(:endpoint_for).and_call_original
    allow(PluginRuntime::Services).to receive(:endpoint_for).with("git-mirror").and_return("http://git-mirror:8080")
    sign_in_as(admin)

    get "/api/v1/app/admin/plugin_services/git-mirror/details", params: { page: 2 }

    expect(json.dig("details", "table", "rows")).to eq(rows.last(1))
    expect(json.dig("details", "pagination")).to include("page" => 2, "total" => 101, "total_pages" => 2)

    rows.pop(51)
    get "/api/v1/app/admin/plugin_services/git-mirror/details", params: { page: 2 }

    expect(json.dig("details", "table", "rows")).to eq(rows)
    expect(json.dig("details", "pagination")).to include("page" => 1, "total" => 50, "total_pages" => 1)
  end

  it "answers 503 for details while the service is not answering" do
    allow(PluginRuntime::Services).to receive(:endpoint_for).and_call_original
    allow(PluginRuntime::Services).to receive(:endpoint_for).with("git-mirror").and_return(nil)
    sign_in_as(admin)

    get "/api/v1/app/admin/plugin_services/git-mirror/details"

    expect(response).to have_http_status(:service_unavailable)
  end

  it "is admin-only" do
    admin # the first user created is promoted to admin; this one must not be
    sign_in_as(Factories.user(admin: false))

    get "/api/v1/app/admin/plugin_services"

    expect(response).to have_http_status(:forbidden)
    expect(json.dig("error", "code")).to eq("forbidden")
  end

  it "explains manager failures before explicit selection and recovers on rediscovery" do
    sign_in_as(admin)
    params = { account: admin.id, provider: "plugin_runtime.services", route: "/", selection: [] }
    %w[services volumes].each { |path| stub_request(:get, "#{manager}/v1/#{path}").to_return(status: 503) }
    post "/api/v1/app/actions/discover", params: params, as: :json
    statuses = json.fetch("rows").index_by { |row| row.fetch("key") }
    %w[start stop restart logs remove].each { |key| expect(statuses.fetch(key)["disabled"]).to be_present }

    stub_request(:get, "#{manager}/v1/services").to_return(body: { services: [] }.to_json)
    post "/api/v1/app/actions/discover", params: params, as: :json
    expect(json.fetch("rows")).to include(include("key" => "start", "disabled" => nil), include("key" => "remove", "disabled" => be_present))
    stub_request(:get, "#{manager}/v1/volumes").to_return(body: { volumes: [] }.to_json)
    post "/api/v1/app/actions/discover", params: params, as: :json
    expect(json.fetch("rows")).to include(include("key" => "remove", "disabled" => nil))
  end

  it "rejects a reviewed service action after switching administrators" do
    sign_in_as(admin)
    service = { service: "git-mirror", state: "running", container_id: "original" }
    stub_request(:get, "#{manager}/v1/services").to_return(body: { services: [ service ] }.to_json)
    post "/api/v1/app/actions/lookup", params: { account: admin.id, provider: "plugin_runtime.services", route: "/",
      selection: [], command: "stop", query: "mirror" }, as: :json
    target = json.fetch("rows").sole

    sign_in_as(Factories.user(admin: true))
    post "/api/v1/app/admin/plugin_services/git-mirror/stop", params: { account: admin.id, revision: target.fetch("revision") }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(PluginRuntime::Holds).not_to be_held("git-mirror")
  end

  it "only offers applicable service Actions and refuses a changed container after confirmation" do
    sign_in_as(admin)
    service = { service: "git-mirror", state: "running", container_id: "original" }
    live = stub_request(:get, "#{manager}/v1/services")
    live.to_return(status: 200, body: { services: [ service ] }.to_json)
    params = { account: admin.id, provider: "plugin_runtime.services", route: "/", selection: [], query: "mirror" }
    post "/api/v1/app/actions/lookup", params: params.merge(command: "start"), as: :json
    expect(json).to include("failed" => false, "rows" => [])
    post "/api/v1/app/actions/lookup", params: params.merge(command: "stop"), as: :json
    target = json.fetch("rows").sole
    expect(target).to include("id" => "git-mirror", "type" => "service")
    post "/api/v1/app/actions/discover", params: params.merge(current: target.except("label")), as: :json
    expect(json.fetch("rows")).to include(include("key" => "start", "disabled" => be_present), include("key" => "stop", "disabled" => nil))
    stub_request(:get, "#{manager}/v1/services").to_return(status: 200, body: { services: [ service.merge(container_id: "replacement") ] }.to_json)
    post "/api/v1/app/admin/plugin_services/git-mirror/stop", params: { account: admin.id, revision: target.fetch("revision") }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(PluginRuntime::Holds).not_to be_held("git-mirror")
    post "/api/v1/app/actions/lookup", params: params.merge(command: "stop"), as: :json
    fresh = json.fetch("rows").sole
    stub_request(:post, "#{manager}/v1/services/git-mirror/stop")
      .to_return(status: 200, body: { service: "git-mirror", state: "stopped" }.to_json)
    post "/api/v1/app/admin/plugin_services/git-mirror/stop", params: { account: admin.id, revision: fresh.fetch("revision") }, as: :json
    expect(response).to have_http_status(:ok)
    expect(PluginRuntime::Holds).to be_held("git-mirror")
  end

  it "restricts volume Actions to unused rows and checks again before deletion" do
    sign_in_as(admin)
    stub_request(:get, "#{manager}/v1/services").to_return(body: { services: [] }.to_json)
    volume = { name: "cache", in_use: false }
    stub_request(:get, "#{manager}/v1/volumes").to_return(status: 200, body: { volumes: [ volume, { name: "live", in_use: true } ] }.to_json)
    post "/api/v1/app/actions/lookup", params: { account: admin.id, provider: "plugin_runtime.services", route: "/",
      selection: [], command: "remove", query: "" }, as: :json
    target = json.fetch("rows").sole
    expect(target).to include("type" => "volume", "id" => "cache")
    stub_request(:get, "#{manager}/v1/volumes").to_return(status: 200, body: { volumes: [ volume.merge(in_use: true) ] }.to_json)
    delete "/api/v1/app/admin/plugin_services/volumes/cache", params: { account: admin.id, revision: target["revision"] }
    expect(response).to have_http_status(:conflict)
  end
end
