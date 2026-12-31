require "rails_helper"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"
require_relative "../support/monitor_ui"
require_relative "../../../../spec/support/shared_examples/navigation_provider"

RSpec.describe "Monitors navigation", :monitors, type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:provider_id) { "monitors.records" }
  let(:owner_id) { provider_id }
  let(:query) { "StaG" }
  let!(:target) { create_target }
  let!(:monitor) { create_monitor_with_version(name: "Check staging", target:) }
  let!(:shared) { Monitors::SharedModule.create!(name: "stage_helpers") }
  let(:target_id) { "entity:monitors.monitor:#{monitor.id}" }
  let(:canonical_url) { "/monitors/#{monitor.id}" }

  # The catalog bounds each provider's metadata call to ~100 ms. A cold first
  # build can exceed that, recording a "-" version the next request disagrees
  # with. These examples are not about that budget, so give it ample room.
  before do
    stub_const("Navigation::Catalog::METADATA_BUDGET", 10.0)
    stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 5.0)
  end

  before do
    enable_monitors_plugin
    sign_in_as(user)
  end

  def catalog = Navigation::Catalog.new(user)
  def dispatch(**params) = Navigation::Dispatch.new(catalog, params)
  def search(term = query, **params) = dispatch(**params).search(provider_id, term).fetch(:targets)

  include_examples "a navigation provider"

  it "round trips the three entity namespaces without a slug or indexed hit" do
    hits = search
    expect(hits).to all(include(owner: provider_id, category: "all"))
    expect(hits).to contain_exactly(
      include(id: target_id, title: monitor.name, url: canonical_url, breadcrumbs: [ "Monitors" ]),
      include(id: "entity:monitors.target:#{target.id}", title: target.name, url: "/monitors/targets/#{target.id}", breadcrumbs: [ "Monitors", "Targets" ]),
      include(id: "entity:monitors.module:#{shared.id}", title: shared.name, url: "/monitors/modules/#{shared.id}", breadcrumbs: [ "Monitors", "Shared modules" ])
    )
    ids = hits.pluck(:id).reverse
    expect(dispatch.resolve(ids)[:targets]).to eq(hits.reverse.map { |hit| hit.except(:matchKind) })
  end

  it "lets an ordinary signed-in member discover and reopen a named module through the app API" do
    scope = catalog.as_json[:scope]
    post "/api/v1/app/navigation/search", params: { scope:, provider: provider_id, query: shared.name }, as: :json
    expect(response).to have_http_status(:ok)
    hit = response.parsed_body.fetch("targets").first
    expect(hit).to include("title" => shared.name, "owner" => owner_id)
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ hit.fetch("id") ] }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("targets")).to contain_exactly(include("url" => "/monitors/modules/#{shared.id}"))
  end

  it "ranks exact names across types, respects the total limit and matches wildcards literally" do
    expect(search("staging", limit: 1)).to contain_exactly(include(title: target.name, matchKind: "exact"))
    expect(search("_")).to contain_exactly(include(title: shared.name))
    expect(search("%")).to be_empty
    expect(search(query, category: "navigation")).to be_empty
    expect(search(" ")).to be_empty
  end

  it "refreshes labels and names and drops missing or malformed identities" do
    ids = search.pluck(:id)
    shared.destroy!
    target.update!(name: "production")
    I18n.with_locale(:de) do
      expect(dispatch.resolve(ids + [ "#{target_id}x" ])[:targets]).to contain_exactly(
        include(title: "production", breadcrumbs: [ "Monitore", "Ziele" ]), include(id: target_id)
      )
    end
  end

  it "withdraws saved links on disable and unload" do
    ids = search.pluck(:id)
    expect(ids).to include(target_id)
    plugin = PluginRecord.find_by!(name: "monitors")
    plugin.update!(enabled: false)
    expect(search).to be_empty
    expect(dispatch.resolve(ids)[:targets]).to be_empty
    plugin.update!(enabled: true)
    expect(search).to be_present
    Syrus::PluginRegistry.reset!
    expect(search).to be_empty
    expect(dispatch.resolve(ids)[:targets]).to be_empty
  end

  it "withholds discovery and saved destinations after sign-out" do
    scope = catalog.as_json[:scope]
    delete session_path
    post "/api/v1/app/navigation/search", params: { scope:, provider: provider_id, query: }, as: :json
    expect(response).to have_http_status(:unauthorized)
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] }, as: :json
    expect(response).to have_http_status(:unauthorized)
  end

  it "rejects a saved scope after access changes" do
    scope = catalog.as_json[:scope]
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.body).to be_empty
  end

  it "refuses delegated tokens even when their user can read monitors" do
    job = Factories.job_with_run(user:, issue_number: 101, run_attrs: { state: "running" })
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)
    post "/api/v1/app/navigation/search", params: { scope: catalog.as_json[:scope], provider: provider_id, query: },
      headers: { "Authorization" => "Bearer #{token}" }, as: :json
    expect(response).to have_http_status(:forbidden)
  end
end
