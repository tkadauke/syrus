require "rails_helper"
require_relative "../../../../../support/monitor_definitions"
require_relative "../../../../../support/monitor_runs"
require_relative "../../../../../support/monitor_ui"

RSpec.describe "API: acknowledging via the admin endpoint, the non-admin list reflects it", :monitors, type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:checkout) { create_monitor_with_version(name: "checkout") }

  def parse_body = JSON.parse(response.body)

  before { enable_monitors_plugin }

  it "keeps acknowledging through the admin monitor endpoint and the non-admin list reflects it" do
    confirm_failure(checkout)
    incident = Monitors::Incident.sole
    sign_in_as(admin)

    post "/api/v1/app/admin/monitors/#{checkout.id}/incidents/#{incident.id}/acknowledge", params: { reason: "on it" }.to_json, headers: { "CONTENT_TYPE" => "application/json" }
    get "/api/v1/app/monitors/incidents"

    expect(parse_body.fetch("open")).to be_empty
    expect(parse_body.fetch("acknowledged").sole["id"]).to eq(incident.id)
  end
end
