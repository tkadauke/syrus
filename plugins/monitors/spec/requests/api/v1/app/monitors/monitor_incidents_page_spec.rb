require "rails_helper"
require_relative "../../../../../support/monitor_definitions"
require_relative "../../../../../support/monitor_runs"
require_relative "../../../../../support/monitor_ui"

RSpec.describe "API: the incidents page", :monitors, type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:member) { Factories.user(admin: false) }
  let(:checkout) { create_monitor_with_version(name: "checkout") }
  let(:login) { create_monitor_with_version(name: "login") }

  def parse_body = JSON.parse(response.body)

  before { enable_monitors_plugin }

  it "groups the incidents of every monitor as open, acknowledged and closed" do
    confirm_failure(checkout)
    confirm_failure(checkout, outcome: "timeout")
    Monitors::Incident.find_by!(monitor_id: checkout.id, outcome_code: "timeout").update!(acknowledged_at: Time.current, acknowledgement_reason: "on it")
    confirm_failure(login)
    2.times { finish_run(login, "passed") }
    sign_in_as(member)

    get "/api/v1/app/monitors/incidents"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.fetch("open").map { |incident| [ incident["monitor"]["name"], incident["outcome_code"], incident["status"] ] }).to eq([ [ "checkout", "assertion_failed", "open" ] ])
    expect(body.fetch("acknowledged").sole).to include("status" => "acknowledged", "acknowledgement_reason" => "on it", "monitor" => { "id" => checkout.id, "name" => "checkout" })
    expect(body.fetch("closed").sole).to include("status" => "closed", "monitor" => { "id" => login.id, "name" => "login" }, "closed_at" => be_present)
  end

  it "links each incident to its first and last run" do
    confirm_failure(checkout)
    confirm_failure(checkout)
    incident = Monitors::Incident.sole
    sign_in_as(member)

    get "/api/v1/app/monitors/incidents"

    entry = parse_body.fetch("open").sole
    expect(entry).to include("first_run_id" => incident.first_run_id, "last_run_id" => incident.last_run_id, "failure_count" => 2)
    expect(entry["first_run_id"]).not_to eq(entry["last_run_id"])
  end

  it "limits the closed incidents to the most recent" do
    stub_const("Monitors::IncidentList::CLOSED_LIMIT", 1)
    freeze_time
    confirm_failure(checkout)
    2.times { finish_run(checkout, "passed") }
    travel 1.minute
    confirm_failure(checkout)
    2.times { finish_run(checkout, "passed") }
    sign_in_as(member)

    get "/api/v1/app/monitors/incidents"

    expect(parse_body.fetch("closed").sole.fetch("id")).to eq(checkout.incidents.order(:closed_at).last.id)
    expect(parse_body.fetch("closed_limit")).to eq(1)
  end

  it "is accessible to a non-admin member" do
    sign_in_as(member)

    get "/api/v1/app/monitors/incidents"

    expect(response).to have_http_status(:ok)
  end

  it "requires authentication" do
    get "/api/v1/app/monitors/incidents"

    expect(response).to have_http_status(:unauthorized)
  end

  it "acknowledges an incident of a monitor through the non-admin endpoint" do
    confirm_failure(checkout)
    incident = Monitors::Incident.sole
    sign_in_as(member)

    post "/api/v1/app/monitors/#{checkout.id}/incidents/#{incident.id}/acknowledge", params: { reason: "on it" }.to_json, headers: { "CONTENT_TYPE" => "application/json" }
    get "/api/v1/app/monitors/incidents"

    expect(parse_body.fetch("open")).to be_empty
    expect(parse_body.fetch("acknowledged").sole["id"]).to eq(incident.id)
  end

  it "serves the page shell to the browser" do
    sign_in_as(member)

    get "/monitors/incidents"

    expect(response).to have_http_status(:ok)
  end
end
