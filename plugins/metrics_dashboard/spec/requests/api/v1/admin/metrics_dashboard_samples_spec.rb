require "rails_helper"

RSpec.describe "GET /api/v1/admin/metrics_dashboard/samples", type: :request do
  # The first User created in a spec is auto-promoted to admin.
  let!(:admin) { Factories.user(admin: true) }
  let(:t0) { Time.utc(2026, 12, 4, 10, 0, 0) }

  def auth(token = admin.generate_api_token!) = { "Authorization" => "Bearer #{token}" }
  def body = JSON.parse(response.body)
  def rows_as_hashes = body.fetch("rows").map { |row| body.fetch("columns").zip(row).to_h }

  def sample!(metric, value, at, labels = {})
    MetricsDashboard::Sample.create!(metric: metric, labels: labels, series_key: MetricsDashboard::Sample.series_key_for(labels),
                                     value: value, recorded_at: at)
  end

  def fetch(**params)
    get "/api/v1/admin/metrics_dashboard/samples", params: params, headers: auth
  end

  # The plugin route dispatcher consults the registry, so the manifest has to
  # actually report enabled.
  before { PluginRecord.find_or_create_by!(name: "metrics_dashboard").update!(enabled: true, disableable: true) }

  it "rolls minute samples into five-minute buckets per label set" do
    sample!("syrus_active_agent_runs", 2, t0)
    sample!("syrus_active_agent_runs", 6, t0 + 60)
    sample!("syrus_active_agent_runs", 4, t0 + 300)
    sample!("syrus_global_queue_ready_count", 9, t0, { "queue" => "polling" })
    sample!("syrus_global_queue_ready_count", 1, t0, { "queue" => "cleanup" })

    fetch(metrics: "syrus_active_agent_runs,syrus_global_queue_ready_count", after: t0.to_i, before: (t0 + 600).to_i)

    expect(response).to have_http_status(:ok)
    expect(rows_as_hashes.map { |row| row.values_at("metric", "labels", "t", "avg", "max", "samples") }).to contain_exactly(
      [ "syrus_active_agent_runs", {}, t0.to_i, 4.0, 6.0, 2 ],
      [ "syrus_active_agent_runs", {}, (t0 + 300).to_i, 4.0, 4.0, 1 ],
      [ "syrus_global_queue_ready_count", { "queue" => "polling" }, t0.to_i, 9.0, 9.0, 1 ],
      [ "syrus_global_queue_ready_count", { "queue" => "cleanup" }, t0.to_i, 1.0, 1.0, 1 ]
    )
  end

  it "returns only the requested metrics inside [after, before)" do
    sample!("syrus_active_agent_runs", 1, t0 - 60)
    sample!("syrus_active_agent_runs", 2, t0)
    sample!("syrus_active_agent_runs", 3, t0 + 600)
    sample!("syrus_max_concurrent_agent_runs", 45, t0)

    fetch(metrics: "syrus_active_agent_runs", after: t0.to_i, before: (t0 + 600).to_i)

    expect(rows_as_hashes).to all(include("metric" => "syrus_active_agent_runs"))
    expect(rows_as_hashes.map { |row| row["max"] }).to eq([ 2.0 ])
  end

  it "rejects requests without metrics or with a bad window" do
    max = Api::V1::Admin::MetricsDashboardSamplesController::MAX_SPAN
    [ { after: 0, before: 60 }, { metrics: "a", after: 60, before: 60 }, { metrics: "a", after: 0, before: max + 1 },
      { metrics: (1..21).map { |i| "m#{i}" }.join(","), after: 0, before: 60 } ].each do |params|
      fetch(**params)
      expect(response).to have_http_status(:bad_request), "expected #{params.inspect} to be rejected"
      expect(body.dig("error", "code")).to eq("samples_export_request_invalid")
    end
  end

  it "403s for a non-admin token" do
    get "/api/v1/admin/metrics_dashboard/samples", params: { metrics: "a", after: 0, before: 60 },
                                                   headers: auth(Factories.user.generate_api_token!)
    expect(response).to have_http_status(:forbidden)
  end
end
