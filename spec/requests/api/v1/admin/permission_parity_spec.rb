require "rails_helper"

RSpec.describe "API: /api/v1/admin/permission_parity", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let!(:admin_token) { admin.generate_api_token! }

  it "requires an admin API token and returns the parity diagnostic payload" do
    get "/api/v1/admin/permission_parity"
    expect(response).to have_http_status(:unauthorized)

    event = OperationalLogEvent.create!(OperationalLogEvent.from_event_hash(
      "source" => Permissions::DecisionAudit::LOG_SOURCE, "level" => "info",
      "role" => "web", "hostname" => "localhost", "message" => "Decision",
      "context" => { "effective_policy" => "ask" }
    ))
    get "/api/v1/admin/permission_parity",
      headers: { "Authorization" => "Bearer #{admin_token}" }

    expect(response).to have_http_status(:ok)
    payload = JSON.parse(response.body)
    expect(payload).to include("v" => 1, "total" => 1, "events" => [ include("id" => event.id) ])
    expect(payload.keys).to match_array(%w[v total events])

    get "/api/v1/admin/permission_parity", params: { summary: 1 },
      headers: { "Authorization" => "Bearer #{admin_token}" }
    expect(JSON.parse(response.body)).to include("policies" => { "ask" => 1 })
  end
end
