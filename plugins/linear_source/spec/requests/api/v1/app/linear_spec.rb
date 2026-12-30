require "rails_helper"
require_relative "../../../../support/linear_api"

RSpec.describe "API: /api/v1/app/linear", type: :request do
  include LinearApi

  let(:user) { Factories.user }

  before { PluginRecord.find_by!(name: "linear_source").update!(enabled: true) }

  def parse_body
    JSON.parse(response.body)
  end

  describe "POST /api/v1/app/linear/teams" do
    it "401s when signed out" do
      post "/api/v1/app/linear/teams", params: { api_key: "lin_api_test" }, as: :json
      expect(response).to have_http_status(:unauthorized)
    end

    it "returns an error when api_key param is missing" do
      sign_in_as(user)
      post "/api/v1/app/linear/teams", as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "returns an error when api_key param is blank" do
      sign_in_as(user)
      post "/api/v1/app/linear/teams", params: { api_key: "" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "returns teams from LinearClient" do
      sign_in_as(user)
      teams = [ { "id" => "team-uuid-1", "name" => "Engineering" }, { "id" => "team-uuid-2", "name" => "Design" } ]
      stub_linear_teams(teams)

      post "/api/v1/app/linear/teams", params: { api_key: "lin_api_valid" }, as: :json

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.fetch("v")).to eq(ApiVersion::CURRENT)
      expect(body["teams"]).to eq([
        { "id" => "team-uuid-1", "name" => "Engineering" },
        { "id" => "team-uuid-2", "name" => "Design" }
      ])
    end

    it "returns an empty teams array when LinearClient returns []" do
      sign_in_as(user)
      stub_linear_teams([])

      post "/api/v1/app/linear/teams", params: { api_key: "lin_api_valid" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(parse_body["teams"]).to eq([])
    end

    it "returns a 422 when LinearClient raises (e.g. invalid key)" do
      sign_in_as(user)
      linear_request.to_return(body: { errors: [ { message: "unauthorized" } ] }.to_json)

      post "/api/v1/app/linear/teams", params: { api_key: "lin_api_bad" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("v")).to eq(ApiVersion::CURRENT)
      expect(parse_body.dig("error", "code")).to eq("api_error")
      expect(parse_body.dig("error", "message")).to include("unauthorized")
    end

    it "does not expose the teams lookup over GET with query-string credentials" do
      sign_in_as(user)

      get "/api/v1/app/linear/teams", params: { api_key: "lin_api_secret" }

      expect(response).to have_http_status(:not_found)
    end
  end
end
