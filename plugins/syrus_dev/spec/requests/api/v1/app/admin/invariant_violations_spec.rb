require "rails_helper"
require_relative "../../../../../support/invariant_episodes"

RSpec.describe "API: /api/v1/app/admin/invariant_violations", type: :request do
  include InvariantEpisodes

  let!(:admin) { Factories.user(admin: true) }
  let!(:non_admin) { Factories.user(admin: false) }

  def parse_body = JSON.parse(response.body)

  before { PluginRecord.find_by!(name: "syrus_dev").update!(enabled: true) }

  it "401s when signed out" do
    get "/api/v1/app/admin/invariant_violations"

    expect(response).to have_http_status(:unauthorized)
  end

  it "403s for non-admin users" do
    sign_in_as(non_admin)

    get "/api/v1/app/admin/invariant_violations"

    expect(response).to have_http_status(:forbidden)
  end

  it "404s while the plugin is disabled" do
    PluginRecord.find_by!(name: "syrus_dev").update!(enabled: false)
    sign_in_as(admin)

    get "/api/v1/app/admin/invariant_violations"

    expect(response).to have_http_status(:not_found)
  end

  it "returns open and recently resolved violations with their evidence" do
    record_retry_storm(now: 5.minutes.ago)
    record_resolved_slot
    sign_in_as(admin)

    get "/api/v1/app/admin/invariant_violations"

    expect(response).to have_http_status(:ok)
    open = parse_body.fetch("open").sole
    expect(open).to include("invariant" => "retry_storms", "severity" => "critical", "subject_type" => "Job", "subject_id" => 5,
      "details" => { "failures" => 4 }, "affected_ids" => { "job_ids" => [ 5 ] }, "sighting" => nil, "title" => be_present)
    expect(open["message"]).to be_present
    expect(open).to include("first_detected_at", "last_detected_at")
    expect(parse_body.fetch("resolved").sole).to include("invariant" => "slot_holders", "resolved_at" => be_present)
    expect(parse_body.fetch("live_sighting_seconds")).to eq(30.minutes.to_i)
  end
end
