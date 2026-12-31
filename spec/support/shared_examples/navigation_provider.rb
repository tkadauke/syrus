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
