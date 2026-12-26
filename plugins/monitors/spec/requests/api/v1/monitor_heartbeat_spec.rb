require "rails_helper"
require_relative "../../../support/monitor_definitions"
require_relative "../../../support/monitor_runs"
require_relative "../../../support/monitor_ui"

RSpec.describe "API: monitor heartbeat", :monitors, type: :request do
  let(:path) { "/api/v1/monitors/heartbeat" }

  before { enable_monitors_plugin }

  it "reports only the newest recorded step-result time without credentials" do
    old_result = create_result(created_at: Time.utc(2026, 12, 26, 10, 0, 0))
    newest_result = create_result(created_at: Time.utc(2026, 12, 26, 10, 5, 0, 123_456))

    get path

    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.media_type).to eq("text/plain")
    expect(response.body).to eq(newest_result.created_at.to_i.to_s)
    expect(response.body).not_to include(old_result.outcome, newest_result.outcome)
  end

  it "reports an empty time before any result has been recorded" do
    get path

    expect(response).to have_http_status(:ok)
    expect(response.body).to eq("")
  end

  def create_result(created_at:)
    monitor = create_monitor_with_version
    run = create_run(monitor)
    run.step_results.create!(
      step_id: "health-#{run.id}", position: 0, duration_ms: 1,
      outcome: "passed", fields: {}, created_at: created_at, updated_at: created_at
    )
  end
end
