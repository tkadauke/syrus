require "rails_helper"
require_relative "../support/linear_api"

RSpec.describe LinearClient do
  include LinearApi

  subject(:client) { described_class.new(api_key: "lin_api_test") }

  def issue_page(nodes:, has_next_page:, end_cursor: nil)
    {
      "data" => {
        "issues" => {
          "nodes" => nodes,
          "pageInfo" => {
            "hasNextPage" => has_next_page,
            "endCursor" => end_cursor
          }
        }
      }
    }
  end

  def page(cursor: nil, label: nil)
    linear_request.with(headers: { "Authorization" => "lin_api_test" }) do |request|
      query, variables = JSON.parse(request.body).values_at("query", "variables")
      variables.values_at("teamId", "after", "labelName") == [ "team-1", cursor, label ] &&
        variables.fetch("first").positive? && query.match?(/labels\s*:/) == label.present?
    end
  end

  describe "#issues" do
    it "fetches every page of issues" do
      first_issue = { "id" => "issue-1" }
      second_issue = { "id" => "issue-2" }
      page.to_return(body: issue_page(nodes: [ first_issue ], has_next_page: true, end_cursor: "cursor-1").to_json)
      page(cursor: "cursor-1").to_return(body: issue_page(nodes: [ second_issue ], has_next_page: false).to_json)

      expect(client.issues(team_id: "team-1")).to eq([ first_issue, second_issue ])
    end

    it "paginates the label-filtered query" do
      issue = { "id" => "matching-issue" }
      page(label: "syrus").to_return(body: issue_page(nodes: [], has_next_page: true, end_cursor: "cursor-1").to_json)
      page(label: "syrus", cursor: "cursor-1").to_return(body: issue_page(nodes: [ issue ], has_next_page: false).to_json)

      expect(client.issues(team_id: "team-1", label_name: "syrus")).to eq([ issue ])
    end

    it "returns nil when a later page is rate-limited" do
      page.to_return(body: issue_page(nodes: [ { "id" => "issue-1" } ], has_next_page: true, end_cursor: "cursor-1").to_json)
      page(cursor: "cursor-1").to_return(status: 429)

      expect(client.issues(team_id: "team-1")).to be_nil
    end

    it "raises when Linear reports another page without a cursor" do
      page.to_return(body: issue_page(nodes: [], has_next_page: true).to_json)
      expect { client.issues(team_id: "team-1") }.to raise_error(RuntimeError)
      expect(a_request(:post, LinearClient::ENDPOINT)).to have_been_made.once
    end

    it "stops pagination at the maximum page count" do
      stub_const("LinearClient::MAX_ISSUE_PAGES", 2)
      page.to_return(body: issue_page(nodes: [], has_next_page: true, end_cursor: "cursor-1").to_json)
      last_page = page(cursor: "cursor-1").to_return(body: issue_page(nodes: [], has_next_page: true, end_cursor: "cursor-2").to_json)

      expect { client.issues(team_id: "team-1") }.to raise_error(RuntimeError)
      expect(last_page).to have_been_requested
    end
  end
end
