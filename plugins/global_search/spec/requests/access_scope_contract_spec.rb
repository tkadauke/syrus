require "rails_helper"

RSpec.describe "Global search provider access scopes", type: :request do
  ProviderCase = Data.define(:query, :visible_id, :policy_scope)

  PROVIDER_CASES = {
    "DesignDocs::SearchSource" => lambda do |user|
      owner = Factories.user
      hidden = DesignDocs::DesignDoc.create!(owner_user: owner, title: "Scoped search hidden", markdown: "scoped search")
      visible = DesignDocs::DesignDoc.create!(owner_user: owner, title: "Scoped search visible", markdown: "scoped search")
      visible.collaborators.create!(user: user, role: "viewer", added_by_user: owner)
      DesignDocs::SearchIndex.upsert(hidden)
      DesignDocs::SearchIndex.upsert(visible)

      ProviderCase.new(
        query: "scoped",
        visible_id: visible.id,
        policy_scope: -> { DesignDocs::DesignDoc.visible_to(user) }
      )
    end,
    "TestInsights::SearchSource" => lambda do |user|
      owner = Factories.user
      visible_repository = Factories.repository(user: owner, owner: "visible", name: "search-scope")
      visible_repository.repository_memberships.create!(user: user, role: "read")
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
        policy_scope: lambda {
          TestInsights::TestIdentity.where(
            repository_id: Syrus::Host::RepositoryRecord.accessible_repository_ids_for(user)
          )
        }
      )
    end
  }.freeze

  before do
    allow(AppEvents).to receive(:broadcast)
    SyrusSearchDatabaseTasks.prepare!
  end

  it "discovers authorized contributed records by their canonical slug or originating index key" do
    user = Factories.user
    context = Navigation::Dispatch::Context.new(user:, category: "all", limit: 20, page: nil,
      repository_ids: Repository.accessible_to(user).ids, repository_id: nil, deadline: Float::INFINITY)
    expected = GlobalSearch::Query.search_source_providers.map do |source|
      fixture = PROVIDER_CASES.fetch(source.name).call(user)
      row = { source.row_id_key => fixture.visible_id, rank: 0, snippet: "" }
      result = source.result_json(row:, user:)
      if result[:slug]
        "slug:#{result[:slug].tr('-', ':')}"
      else
        "entity:#{Syrus::PluginRegistry.plugin_name_for(source)}.#{source.search_type}:#{fixture.visible_id}"
      end
    end

    hits = GlobalSearch::NavigationProvider.search("scoped", context)
    expect(hits.reject { |hit| hit[:viewAll] }.pluck(:id)).to match_array(expected)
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
