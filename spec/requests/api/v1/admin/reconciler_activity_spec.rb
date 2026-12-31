require "rails_helper"

RSpec.describe "API: /api/v1/admin/reconciler_activity", type: :request do
  let_it_be(:admin) { Factories.user }
  let(:admin_token) { admin.generate_api_token! }
  def auth = { "Authorization" => "Bearer #{admin_token}" }
  def parse_body = JSON.parse(response.body)

  it "requires an admin API token" do
    get "/api/v1/admin/reconciler_activity"

    expect(response).to have_http_status(:unauthorized)
  end

  it "returns reconciler activity for admin API clients" do
    WorkEngineReconcilerActivityEvent.record!(
      event_type: "run_finished",
      source: "spec",
      message: "Reconciler finished: 0 issue(s), 0 plan(s), 0 execution(s).",
      details: { issues_count: 0 }
    )

    get "/api/v1/admin/reconciler_activity", headers: auth

    expect(response).to have_http_status(:ok)
    expect(parse_body["events"].first).to include(
      "event_type" => "run_finished",
      "source" => "spec",
      "details" => include("issues_count" => 0)
    )
  end

  # Regression: deep OFFSET pages raised MySQL "Out of sort memory" because
  # the whole row (details JSON, message TEXT) was sorted before the offset
  # was discarded. The page must sort only ids, then load rows by id.
  it "pages deep offsets without sorting whole rows" do
    base = Time.zone.parse("2026-01-01 12:00:00")
    events = 5.times.map do |index|
      WorkEngineReconcilerActivityEvent.create!(
        event_type: "run_finished",
        source: "spec",
        message: "event #{index}",
        details: { blob: "x" * 100 },
        occurred_at: base + index.minutes
      )
    end

    offenders = whole_row_sorted_statements("work_engine_reconciler_activity_events") do
      get "/api/v1/admin/reconciler_activity", params: { per_page: 2, page: 2 }, headers: auth
    end

    expect(response).to have_http_status(:ok)
    expect(offenders).to be_empty
    body = parse_body
    expect(body.fetch("events").map { |event| event.fetch("id") }).to eq([ events[2].id, events[1].id ])
    expect(body.dig("events", 0, "details")).to include("blob" => "x" * 100)
    expect(body.fetch("pagination")).to include("page" => 2, "total" => 5, "total_pages" => 3, "first_item" => 3, "last_item" => 4)
  end
end
