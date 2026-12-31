require "rails_helper"

RSpec.describe "API: /api/v1/app/event_actions", type: :request do
  let_it_be(:admin_seed) { Factories.user(admin: true) }
  let_it_be(:user) { Factories.user(admin: false) }

  before do
    AppSetting.current.update!(report_issue_repo_slug: "operator/syrus")
  end

  def parse_body
    JSON.parse(response.body)
  end

  def filed_payload(job)
    JSON.parse(job.issue_body.match(/```json\s*(.*?)\s*```/m)[1])
  end

  it "files a browser error job with the complete captured event payload" do
    repository = Factories.repository(user: user, owner: "operator", name: "syrus")
    event = BrowserErrorEvent.record!(
      user: user,
      payload: {
        "fingerprint" => "map-fingerprint",
        "name" => "TypeError",
        "message" => "undefined is not an object (evaluating 'n.map')",
        "stack" => "at JobDetails.tsx:42",
        "component_stack" => "JobDetails",
        "path" => "/jobs/3188",
        "route_id" => "job",
        "route_params" => { "id" => "3188", "token" => "route-secret" },
        "recent_api_requests" => [ { "path" => "/api/v1/app/jobs/3188", "status" => 200 } ],
        "recent_errors" => [ { "message" => "prior failure with api_key=recent-error-secret" } ],
        "metadata" => { "boundary" => "route", "access_token" => "metadata-secret" },
        "url" => "https://syrus.example/chats/shared/share-secret?api_key=query-secret"
      }
    )
    sign_in_as(user)

    expect {
      post "/api/v1/app/event_actions/file_job", params: { event_type: "browser_error", event_id: event.id }
    }.to change(Job, :count).by(1)

    expect(response).to have_http_status(:created)
    job = Job.last
    expect(parse_body).to include("message" => "Job filed.", "job_id" => job.id)
    expect(job.repository).to eq(repository)
    expect(job.issue_title).to include("Fix browser error: undefined is not an object")
    expect(filed_payload(job)).to include(
      "stack" => "at JobDetails.tsx:42",
      "route_params" => include("id" => "3188", "token" => "[FILTERED]"),
      "recent_api_requests" => include(include("path" => "/api/v1/app/jobs/3188")),
      "recent_errors" => include(include("message" => include("api_key=[redacted]"))),
      "metadata" => include("access_token" => "[FILTERED]"),
      "url" => "https://syrus.example/chats/shared/[FILTERED]?[FILTERED]"
    )
    expect(job.issue_body).not_to include(
      "share-secret", "query-secret", "metadata-secret", "route-secret", "recent-error-secret"
    )
  end

  it "returns the existing job when the same browser error is filed twice" do
    Factories.repository(user: user, owner: "operator", name: "syrus")
    event = BrowserErrorEvent.record!(
      user: user,
      payload: { "fingerprint" => "double-click", "message" => "boom", "path" => "/jobs/3188" }
    )
    sign_in_as(user)

    expect {
      post "/api/v1/app/event_actions/file_job", params: { event_type: "browser_error", event_id: event.id }
      first_job_id = parse_body.fetch("job_id")

      post "/api/v1/app/event_actions/file_job", params: { event_type: "browser_error", event_id: event.id }

      expect(parse_body).to include("job_id" => first_job_id, "message" => be_present)
      expect(response).to have_http_status(:created)
    }.to change(Job, :count).by(1)
      .and change(ObservabilityEventFiling, :count).by(1)
  end

  it "files distinct jobs for distinct browser errors" do
    Factories.repository(user: user, owner: "operator", name: "syrus")
    first = BrowserErrorEvent.record!(user: user, payload: { "fingerprint" => "first", "message" => "first boom" })
    second = BrowserErrorEvent.record!(user: user, payload: { "fingerprint" => "second", "message" => "second boom" })
    sign_in_as(user)

    expect {
      post "/api/v1/app/event_actions/file_job", params: { event_type: "browser_error", event_id: first.id }
      post "/api/v1/app/event_actions/file_job", params: { event_type: "browser_error", event_id: second.id }
    }.to change(Job, :count).by(2)
      .and change(ObservabilityEventFiling, :count).by(2)
  end

  it "prevents users from filing jobs for another user's browser error" do
    owner = Factories.user
    event = BrowserErrorEvent.record!(user: owner, payload: { "fingerprint" => "other", "message" => "boom" })
    sign_in_as(user)

    post "/api/v1/app/event_actions/file_job", params: { event_type: "browser_error", event_id: event.id }

    expect(response).to have_http_status(:forbidden)
  end

  it "allows admins to file backend exception jobs" do
    Factories.repository(user: admin_seed, owner: "operator", name: "syrus")
    event = BackendExceptionEvent.create!(
      occurred_at: Time.current,
      source: "action_controller",
      exception_class: "NoMethodError",
      message: "undefined method map for nil",
      backtrace: "app/controllers/jobs_controller.rb:42",
      path: "/jobs/3188",
      request_id: "req-123",
      hostname: "worker-a",
      pid: 123,
      metadata: { "duration_ms" => 1234.5 }
    )
    sign_in_as(admin_seed)

    expect {
      post "/api/v1/app/event_actions/file_job", params: { event_type: "backend_exception", event_id: event.id }
    }.to change(Job, :count).by(1)

    expect(response).to have_http_status(:created)
    expect(filed_payload(Job.find(parse_body.fetch("job_id")))).to include(
      "backtrace" => "app/controllers/jobs_controller.rb:42",
      "request_context" => include("request_id" => "req-123"),
      "hostname" => "worker-a",
      "metadata" => include("duration_ms" => "1234.5")
    )
  end

  it "requires admin access for backend exception jobs" do
    event = BackendExceptionEvent.create!(
      occurred_at: Time.current,
      source: "active_job",
      exception_class: "RuntimeError",
      message: "boom"
    )
    sign_in_as(user)

    post "/api/v1/app/event_actions/file_job", params: { event_type: "backend_exception", event_id: event.id }

    expect(response).to have_http_status(:forbidden)
  end
end
