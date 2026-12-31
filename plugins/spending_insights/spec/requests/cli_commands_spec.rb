require "rails_helper"

RSpec.describe "Spending Insights CLI commands", type: :request do
  let_it_be(:user) { Factories.user(admin: true) }

  before do
    PluginRecord.find_by!(name: "spending_insights").update!(enabled: true)
    sign_in_as(user)
  end

  it "returns the same text summary shape as the former Go command" do
    repository = Factories.repository(user: user, owner: "acme", name: "widgets")
    2.times do |index|
      job = Factories.job_with_run(user: user, repository: repository, issue_number: index + 1)
      job.runs.sole.update!(cost_usd: 1.25, finished_at: Time.current)
    end

    post "/api/v1/app/cli_commands/execute", params: { plugin: "spending_insights", path: %w[insights spending], flags: {} }, as: :json

    expect(response).to have_http_status(:ok)
    text = response.parsed_body.dig("result", "text")
    expect(text).to include("Scope: All users (instance-wide)", "Totals", "By repository")
    expect(text).to match(/acme\/widgets\s+2\s+\$2\.50\s+\$1\.25/)
  end

  it "returns the former raw JSON shape for --json" do
    post "/api/v1/app/cli_commands/execute", params: { plugin: "spending_insights", path: %w[insights spending], flags: { json: true } }, as: :json

    payload = JSON.parse(response.parsed_body.dig("result", "text"))
    expect(payload).to include("scope" => include("admin" => true, "label" => "All users"),
                               "filters" => be_a(Hash), "totals" => be_a(Hash), "breakdowns" => be_a(Hash))
    expect(payload).to eq(JSON.parse(SpendingInsights::Payload.new(user: user, params: {}).as_json.to_json))
  end

  it "preserves the former group-by aliases" do
    { " Repository " => "By repository", "repositories" => "By repository", "users" => "By user", "epics" => "By epic", "TRIGGER-KIND" => "By trigger kind", "trigger_kinds" => "By trigger kind" }.each do |group, heading|
      post "/api/v1/app/cli_commands/execute", params: { plugin: "spending_insights", path: %w[insights spending], flags: { "group-by" => group } }, as: :json
      expect(response).to have_http_status(:ok), group
      expect(response.parsed_body.dig("result", "text")).to include(heading), group
    end
  end
end
