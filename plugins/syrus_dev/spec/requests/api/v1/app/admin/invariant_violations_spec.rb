require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/invariant_violations", type: :request do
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
    InvariantViolation.create!(invariant_key: "retry_storms", fingerprint: "retry_storms:Job:5", severity: "critical",
      subject_type: "Job", subject_id: 5, message_params: { job: "JOB-5", step: "implement", count: 4, window_minutes: 30, classification: "deterministic" },
      details: { "failures" => 4 }, affected_ids: { "job_ids" => [ 5 ] }, first_detected_at: 1.hour.ago, last_detected_at: 5.minutes.ago)
    InvariantViolation.create!(invariant_key: "slot_holders", fingerprint: "slot_holders:Epic:11", severity: "warning",
      subject_type: "Epic", subject_id: 11, message_params: { unit: "WorkUnit 3", slot: "landing", repository: "o/r", reason: "cancelled" }, details: {},
      first_detected_at: 3.hours.ago, last_detected_at: 2.hours.ago, resolved_at: 2.hours.ago)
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
