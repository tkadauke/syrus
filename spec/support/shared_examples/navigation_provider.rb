# Cold plugin discovery must not turn a functional request into a stale
# scope. The aggregate deadline has separate coverage with blocked providers.
RSpec.shared_context "navigation metadata for functional requests" do
  before do
    stub_const("Navigation::Catalog::CORE_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Catalog::METADATA_BUDGET", 5.0)
    stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 5.0)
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
