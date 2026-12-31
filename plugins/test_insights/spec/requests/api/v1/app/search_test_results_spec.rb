require "rails_helper"
require_relative "../../../../support/test_insights_examples"

# The plugin registers `test_case` as a :search_source, so unified search can
# return test identities. Core's search spec stays plugin-agnostic; this is
# the plugin's own end of that contract.
RSpec.describe "App API unified search: test results", type: :request do
  include TestInsightsExamples
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  before do
    prepare_identity_search
    sign_in_as(user)
  end

  def results
    JSON.parse(response.body).fetch("results")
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
