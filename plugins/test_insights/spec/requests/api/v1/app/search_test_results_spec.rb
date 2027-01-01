require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")
require_relative "../../../../support/test_insights_examples"

# The plugin registers `test_case` as a :search_source, so unified search can
# return test identities. Core's search spec stays plugin-agnostic; this is
# the plugin's own end of that contract.
RSpec.describe "App API unified search: test results", type: :request do
  include TestInsightsExamples
  include_context "navigation metadata for functional requests"
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  before do
    prepare_identity_search
    sign_in_as(user)
  end

  it_behaves_like "a saved navigation destination", "test_insights" do
    let(:provider_id) { "global_search.index" }
    let(:query) { "CobaltSpec" }
    let(:identity) do
      TestInsights::TestIdentity.create!(repository:, name: query, suite_name: "Suite", last_seen_at: Time.current,
        fingerprint: TestInsights::TestIdentity.fingerprint_for(suite_name: "Suite", name: query))
    end
    let(:target_id) { "entity:test_insights.test_case:#{identity.id}" }
    let(:canonical_url) { "/repositories/#{repository.id}/plugin/tests?test_id=#{identity.id}" }

    before { TestInsights::SearchIndex.upsert(identity) }
  end

  def results
    JSON.parse(response.body).fetch("results")
  end

  it "resolves ordinary test visits through the live owner and rejects a mismatched tab" do
    records = %w[one two].map do |name|
      TestInsights::TestIdentity.create!(repository:, name:, suite_name: "Suite", last_seen_at: Time.current,
        fingerprint: TestInsights::TestIdentity.fingerprint_for(suite_name: "Suite", name:))
    end
    other = Factories.repository(user:, name: "other")
    get api_v1_app_bootstrap_path
    scope = response.parsed_body.fetch("go_to").fetch("scope")
    [ [ repository, records.first ], [ repository, records.last ], [ other, records.first ] ].each do |repo, record|
      post "/api/v1/app/navigation/visit", params: { scope:, foreground: true,
        navigation_route: "/repositories/#{repo.id}/plugin/tests?test_id=#{record.id}" }, as: :json
      expect(response).to have_http_status(:ok)
    end
    post "/api/v1/app/navigation/favorites", params: { scope: }, as: :json
    expect(response.parsed_body.fetch("recents").pluck("title")).to eq(%w[two one])
  end

  it "returns test results with path to the repository test history" do
    test_identity = TestInsights::TestIdentity.create!(
      repository: repository,
      fingerprint: TestInsights::TestIdentity.fingerprint_for(suite_name: "AuthSpec", name: "LoginService validates credentials uniquely"),
      name: "LoginService validates credentials uniquely",
      suite_name: "AuthSpec",
      file_path: "spec/services/login_service_spec.rb",
      last_status: "failed",
      last_seen_at: Time.current
    )
    TestInsights::SearchIndex.upsert(test_identity)

    get "/api/v1/app/search", params: { query: "LoginService", types: [ "test_case" ] }

    expect(response).to have_http_status(:ok)
    expect(results.length).to eq(1)
    expect(results.first).to include(
      "type" => "test_case",
      "id" => test_identity.id,
      "title" => "LoginService validates credentials uniquely",
      "suite_name" => "AuthSpec",
      "file_path" => "spec/services/login_service_spec.rb",
      "state" => "failed",
      "path" => "/repositories/#{repository.id}/plugin/tests?test_id=#{test_identity.id}",
      "repository_slug" => "acme/widgets"
    )
    expect(results.first.fetch("snippet")).to include("<mark>")
  end
end
