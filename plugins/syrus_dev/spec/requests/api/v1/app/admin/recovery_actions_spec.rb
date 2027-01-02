require "rails_helper"

RSpec.describe "Permission reset discovery", type: :request do
  it "withdraws the protected handoff when the plugin is disabled" do
    user = Factories.user(admin: true)
    sign_in_as(user)
    plugin = PluginRecord.find_by!(name: "syrus_dev")
    discover = lambda do
      post "/api/v1/app/actions/discover", params: {
        account: user.id, route: "/admin", provider: "syrus_dev.recovery", selection: []
      }, as: :json
    end
    plugin.update!(enabled: true)
    discover.call
    expect(response.parsed_body.fetch("rows")).to contain_exactly(include("key" => "reset_permission_factory"))
    plugin.update!(enabled: false)
    discover.call
    expect(response).to have_http_status(:conflict)
    post "/api/v1/app/admin/permission_factory_resets/preview", params: { scope_type: "instance" }, as: :json
    expect(response).to have_http_status(:not_found)
  end
end
