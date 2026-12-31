require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/permission_parity", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }

  it "requires an admin and returns the parity diagnostic payload" do
    get "/api/v1/app/admin/permission_parity"
    expect(response).to have_http_status(:unauthorized)

    %w[deny ask allow ask].each_with_index do |policy, index|
      OperationalLogEvent.create!(
        occurred_at: (4 - index).minutes.ago, source: Permissions::DecisionAudit::LOG_SOURCE,
        level: "info", role: "web", hostname: "test", message: "Permission decision",
        context: { effective_policy: policy }
      )
    end
    sign_in_as(admin)
    get "/api/v1/app/admin/permission_parity", params: { limit: 3 }

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)).to include("total" => 3, "policies" => { "ask" => 2, "allow" => 1 })
  end
end
