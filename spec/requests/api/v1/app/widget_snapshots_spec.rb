require "rails_helper"

RSpec.describe "API: /api/v1/app/widget_snapshot", type: :request do
  let_it_be(:user) { Factories.user }

  it "requires an authenticated app session" do
    get "/api/v1/app/widget_snapshot"

    expect(response).to have_http_status(:unauthorized)
  end

  it "returns bounded operator-safe jobs and unread attention items" do
    sign_in_as(user)
    running = Factories.job_record(user: user, state: "running", issue_title: "Running build")
    recent = Factories.job_record(user: user, state: "implemented", issue_title: "Ready to review")
    Notification.create!(user: user, job: recent, kind: "approval_request", body: "Approval requested")
    Notification.create!(user: user, job: recent, kind: "pr_merged", body: "Not attention")

    get "/api/v1/app/widget_snapshot"

    expect(response).to have_http_status(:ok)
    payload = JSON.parse(response.body)
    expect(payload["running"]).to include(include("id" => running.id, "title" => "Running build", "path" => "/jobs/#{running.id}"))
    expect(payload["recent"].size).to be <= 4
    expect(payload["attention"]).to contain_exactly(include("kind" => "approval_request", "path" => "/jobs/#{recent.id}"))
    expect(response.body).not_to include("Approval requested", "Not attention")
  end

  it "does not expose jobs outside the current user's policy scope" do
    sign_in_as(user)
    visible = Factories.job_record(user: user, state: "running", issue_title: "Visible")
    hidden = Factories.job_record(state: "running", issue_title: "Private elsewhere")

    get "/api/v1/app/widget_snapshot"

    ids = JSON.parse(response.body).fetch("running").pluck("id")
    expect(ids).to include(visible.id)
    expect(ids).not_to include(hidden.id)
  end
end
