require "rails_helper"

RSpec.describe "Admin API test runs export", type: :request do
  # The first User created in a spec is auto-promoted to admin, so `admin`
  # must exist before any other user.
  let!(:admin) { Factories.user(admin: true) }
  let(:repo) { Factories.repository(user: admin) }

  def auth(token = admin.generate_api_token!) = { "Authorization" => "Bearer #{token}" }
  def body = JSON.parse(response.body)
  def rows_as_hashes = body.fetch("rows").map { |row| body.fetch("columns").zip(row).to_h }

  def test_run!(grader_name:, duration_ms:, created_at:)
    run = Factories.run(repository: repo)
    TestInsights::TestRun.create!(run: run, repository: repo, grader_name: grader_name, total_count: 10, passed_count: 7,
                                  failed_count: 2, skipped_count: 0, error_count: 1, duration_ms: duration_ms, created_at: created_at)
  end

  it "403s for a non-admin token" do
    get "/api/v1/admin/test_insights/runs", params: { after: 0, before: 10 }, headers: auth(Factories.user.generate_api_token!)
    expect(response).to have_http_status(:forbidden)
  end

  it "rejects missing, inverted, and oversized windows" do
    [ {}, { after: 5, before: 5 }, { after: 0, before: Api::V1::Admin::TestRunsExportController::MAX_SPAN + 1 } ].each do |window|
      get "/api/v1/admin/test_insights/runs", params: window, headers: auth
      expect(response).to have_http_status(:bad_request), "expected #{window.inspect} to be rejected"
      expect(body.dig("error", "code")).to eq("test_runs_export_window_invalid")
    end
  end

  it "exports exactly the test runs inside the id window" do
    at = Time.utc(2026, 12, 3, 8, 0, 0)
    first, middle, last = [ 1_000, 2_000, 3_000 ].map { |ms| test_run!(grader_name: "rspec", duration_ms: ms, created_at: at) }

    get "/api/v1/admin/test_insights/runs", params: { after: first.id, before: middle.id }, headers: auth

    expect(response).to have_http_status(:ok)
    expect(rows_as_hashes.map { |row| row["id"] }).to eq([ middle.id ])
    expect(rows_as_hashes.first).to include(
      "repository_id" => repo.id, "run_id" => middle.run_id, "grader_name" => "rspec", "total_count" => 10,
      "failed_count" => 2, "error_count" => 1, "duration_ms" => 2_000, "created_at" => at.to_i
    )
    expect(rows_as_hashes.map { |row| row["id"] }).not_to include(first.id, last.id)
  end
end
