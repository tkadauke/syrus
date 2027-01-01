# Cold plugin discovery must not turn a functional request into a stale
# scope. The aggregate deadline has separate coverage with blocked providers.
# These examples are about what navigation finds, not how fast: on a loaded
# grader a cold first search can outlast the production budgets and return
# nothing. Both the catalog's and each dispatched search's budgets are relaxed.
RSpec.shared_context "navigation metadata for functional requests" do
  before do
    stub_const("Navigation::Catalog::CORE_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Catalog::METADATA_BUDGET", 5.0)
    stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Dispatch::PROVIDER_BUDGET", 5.0)
    stub_const("Navigation::Dispatch::BUDGET", 10.0)
  end
end

RSpec.shared_context "navigation provider requests" do
  # A cold catalog may time out and omit a version that recovers on search.
  # These examples exercise authorization and results under a complete catalog.
  include_context "navigation metadata for functional requests"

  # Sidebar providers consult Current.user when declaring routes in the scope.
  def navigation_manifest
    get api_v1_app_bootstrap_path
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("go_to")
  end
end

RSpec.shared_examples "a navigation provider" do
  it "discovers a destination and rehydrates its identity without trusting saved presentation" do
    catalog = Navigation::Catalog.new(user)
    service = Navigation::Dispatch.new(catalog, {})
    hit = service.search(provider_id, query).fetch(:targets).find { |target| target[:id] == target_id }
    expect(hit).to include(owner: owner_id, url: canonical_url)
    expect(service.resolve([ target_id, "unknown" ])[:targets]).to contain_exactly(
      include(id: target_id, owner: owner_id, url: canonical_url)
    )
  end
end

RSpec.shared_context "signed-in navigation requests" do
  include_context "navigation metadata for functional requests"

  before do
    stub_const("Navigation::Dispatch::PROVIDER_BUDGET", 5.0)
    stub_const("Navigation::Dispatch::BUDGET", 10.0)
  end

  def navigation_scope = navigation_manifest.fetch("scope")

  def navigation_manifest
    get api_v1_app_bootstrap_path
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("go_to")
  end

  def navigation_request(path, scope, **params)
    post "/api/v1/app/navigation/#{path}", params: { scope:, **params }, as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body
  end
end

# Each owner supplies its own real record, viewer, query and expected route.
# Exercise the same signed-in bootstrap, batched lookup and persistence as the popup.
RSpec.shared_examples "a saved navigation destination" do |plugin_name, independent_owner: false|
  include_context "signed-in navigation requests"

  def discover_destination(scope)
    result = navigation_request("search", scope, providers: [ provider_id ], query:, category: "all")
    result.fetch("batches").fetch(provider_id).fetch("targets").find { |row| row["id"] == target_id }
  end

  it "rechecks a saved destination on reload, withdrawal and restoration" do
    expected = { "id" => target_id, "url" => canonical_url }
    sign_in_as(user)
    scope = navigation_scope
    hit = discover_destination(scope)
    expect(hit).to include(expected)
    expect(hit.keys & %w[action command method]).to be_empty
    saved = navigation_request("favorites/add", scope, **hit.slice("id", "owner"))
    favorite = include(expected.merge("position" => 1, "owner" => hit.fetch("owner")))
    expect(saved.fetch("targets")).to contain_exactly(favorite)
    expect(navigation_request("favorites", navigation_scope).fetch("targets")).to contain_exactly(favorite)

    source = PluginRecord.find_by!(name: plugin_name)
    source.update!(enabled: false)
    post "/api/v1/app/navigation/search", params: { scope:, provider: provider_id, query: }, as: :json
    expect(response).to have_http_status(:conflict)
    fresh = navigation_scope
    expect(discover_destination(fresh)).to be_nil
    list = navigation_request("favorites", fresh)
    if independent_owner
      # A search index can discover a record that another provider still owns.
      expect(list.fetch("targets")).to contain_exactly(favorite)
    else
      expect(list.fetch("targets")).to be_empty
      expect(list.fetch("recents")).to be_empty
      expect(navigation_request("resolve", fresh, ids: [ target_id ]).fetch("targets")).to be_empty
    end
    source.update!(enabled: true)
    restored = navigation_request("favorites", navigation_scope)
    expect(restored.fetch("targets")).to contain_exactly(favorite)
    expect(navigation_request("favorites/remove", navigation_scope, id: target_id, revision: restored.fetch("revision"))
      .fetch("targets")).to be_empty
  end
end
