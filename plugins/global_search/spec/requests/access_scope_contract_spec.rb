require "rails_helper"

RSpec.describe "Global search provider access scopes", type: :request do
  ProviderCase = Data.define(:query, :visible_id, :policy_scope, :revoke)

  PROVIDER_CASES = {
    "DesignDocs::SearchSource" => lambda do |user|
      owner = Factories.user
      hidden = DesignDocs::DesignDoc.create!(owner_user: owner, title: "Scoped search hidden", markdown: "scoped search")
      visible = DesignDocs::DesignDoc.create!(owner_user: owner, title: "Scoped search visible", markdown: "scoped search")
      grant = visible.collaborators.create!(user: user, role: "viewer", added_by_user: owner)
      DesignDocs::SearchIndex.upsert(hidden)
      DesignDocs::SearchIndex.upsert(visible)

      ProviderCase.new(
        query: "scoped",
        visible_id: visible.id,
        revoke: -> { grant.destroy! },
        policy_scope: -> { DesignDocs::DesignDoc.visible_to(user) }
      )
    end,
    "TestInsights::SearchSource" => lambda do |user|
      owner = Factories.user
      visible_repository = Factories.repository(user: owner, owner: "visible", name: "search-scope")
      grant = visible_repository.repository_memberships.create!(user: user, role: "read")
      hidden_repository = Factories.repository(user: user, owner: "hidden", name: "search-scope")
      hidden_repository.repository_memberships.find_by!(user: user).destroy!

      visible = TestInsights::TestIdentity.create!(
        repository: visible_repository, fingerprint: "visible-scope", name: "Scoped search visible", suite_name: "ContractSpec"
      )
      hidden = TestInsights::TestIdentity.create!(
        repository: hidden_repository, fingerprint: "hidden-scope", name: "Scoped search hidden", suite_name: "ContractSpec"
      )
      TestInsights::SearchIndex.upsert(visible)
      TestInsights::SearchIndex.upsert(hidden)

      ProviderCase.new(
        query: "scoped",
        visible_id: visible.id,
        revoke: -> { grant.destroy! },
        policy_scope: lambda {
          TestInsights::TestIdentity.where(
            repository_id: Syrus::Host::RepositoryRecord.accessible_repository_ids_for(user)
          )
        }
      )
    end
  }.freeze

  before do
    # A metadata timeout can omit an entire source and look like access loss.
    # Allow cold providers time to load while exercising real authorization.
    stub_const("Navigation::Catalog::METADATA_BUDGET", 30)
    stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 30)
    allow(AppEvents).to receive(:broadcast)
    SyrusSearchDatabaseTasks.prepare!
  end

  it "discovers authorized contributed records by their canonical slug or originating index key" do
    user = Factories.user
    sign_in_as(user)
    sources = GlobalSearch::Query.search_source_providers
    expected = sources.map do |source|
      fixture = PROVIDER_CASES.fetch(source.name).call(user)
      row = { source.row_id_key => fixture.visible_id, rank: 0, snippet: "" }
      result = source.result_json(row:, user:)
      if result[:slug]
        [ "slug:#{result[:slug].tr('-', ':')}", result.fetch(:path) ]
      else
        [ "entity:#{Syrus::PluginRegistry.plugin_name_for(source)}.#{source.search_type}:#{fixture.visible_id}", result.fetch(:path) ]
      end
    end

    scope = Current.set(api_user: user) { Navigation::Catalog.new(user).as_json[:scope] }
    post "/api/v1/app/navigation/search", params: { scope:, provider: "global_search.index", query: "scoped" }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("failed")).to be(false)
    hits = response.parsed_body.fetch("targets").reject { |hit| hit["viewAll"] }
    expect(hits.pluck("id", "url")).to match_array(expected)
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: hits.pluck("id") }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("failed")).to be(false)
    expect(response.parsed_body.fetch("targets").pluck("id", "url", "owner")).to eq(hits.pluck("id", "url", "owner"))

    sources.each do |source|
      PluginRecord.find_by!(name: Syrus::PluginRegistry.plugin_name_for(source)).update!(enabled: false)
    end
    catalog = Navigation::Catalog.new(user)
    expect(Navigation::Dispatch.new(catalog, {}).resolve(hits.pluck("id"))[:targets]).to be_empty
    expect(Navigation::Dispatch.new(catalog, {}).search("global_search.index", "scoped")[:targets])
      .to contain_exactly(include(viewAll: true))
  end

  it "withdraws saved records after losing access to a contributing repository or document" do
    user = Factories.user
    fixtures = GlobalSearch::Query.search_source_providers.map { |source| PROVIDER_CASES.fetch(source.name).call(user) }
    ids = Navigation::Dispatch.new(Navigation::Catalog.new(user), {}).search("global_search.index", "scoped")[:targets]
      .reject { |hit| hit[:viewAll] }.pluck(:id)
    expect(ids).not_to be_empty if fixtures.any?
    fixtures.each { |fixture| fixture.revoke.call }
    catalog = Navigation::Catalog.new(user)
    expect(catalog).not_to be_incomplete
    expect(Navigation::Dispatch.new(catalog, {}).resolve(ids)).to include(failed: false, targets: [])
  end

  it "returns only policy-visible records from every registered result provider" do
    user = Factories.user
    providers = Api::V1::App::SearchController.search_source_providers
    missing_cases = providers.map(&:name) - PROVIDER_CASES.keys

    expect(missing_cases).to be_empty, <<~MESSAGE
      Add a partial-access contract case for every registered global-search result provider.
      Missing: #{missing_cases.join(", ")}
    MESSAGE

    providers.each do |provider|
      provider_case = PROVIDER_CASES.fetch(provider.name).call(user)
      rows = provider.search_rows(query: provider_case.query, user: user, limit: 100)
      returned_ids = rows.map { |row| row.fetch(provider.row_id_key).to_i }
      policy_ids = provider_case.policy_scope.call.where(id: returned_ids).pluck(:id)

      expect(returned_ids).to include(provider_case.visible_id), "#{provider.name} did not return its accessible fixture"
      expect(returned_ids).to match_array(policy_ids), "#{provider.name} returned a row outside its policy scope"
    end
  end
end
