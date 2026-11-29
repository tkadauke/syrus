require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/activity", type: :request do
  around do |example|
    # Other specs can leave non-durable events buffered; keep them isolated
    # while request reads remain side-effect free.
    Observability::EventSink.clear!(kind: :workflow_activity)
    example.run
    Observability::EventSink.clear!(kind: :workflow_activity)
  end

  it "requires an admin user" do
    Factories.user
    non_admin = Factories.user
    sign_in_as(non_admin)

    get "/api/v1/app/admin/activity"

    expect(response).to have_http_status(:forbidden)
  end

  it "returns filtered workflow activity" do
    admin = Factories.user
    sign_in_as(admin)
    job = Factories.job_record(user: admin, state: "queued")
    WorkflowActivity.synchronously do
      WorkflowActivity.record!(
        event_type: "landing_queue_changed",
        source: "spec",
        job: job,
        reason_key: "pr_checks_failing",
        message: "Queue changed."
      )
    end

    get "/api/v1/app/admin/activity", params: { job_id: job.id, event_type: "landing_queue_changed" }

    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body.fetch("events").length).to eq(1)
    expect(body.dig("events", 0, "job", "slug")).to eq(job.slug)
    expect(body.dig("events", 0, "reason_key")).to eq("pr_checks_failing")
  end

  it "sorts workflow activity with an allowlisted column" do
    admin = Factories.user
    sign_in_as(admin)

    WorkflowActivity.synchronously do
      WorkflowActivity.record!(event_type: "workflow_created", source: "spec", message: "Zulu")
      WorkflowActivity.record!(event_type: "workflow_started", source: "spec", message: "Alpha")
    end

    get "/api/v1/app/admin/activity", params: { sort: "message", direction: "asc" }

    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body.dig("filters", "sort")).to eq("message")
    expect(body.dig("filters", "direction")).to eq("asc")
    expect(body.fetch("events").first.fetch("message")).to eq("Alpha")
  end

  # Regression: deep OFFSET pages must sort only ids (a deferred join), not
  # whole rows carrying the metadata JSON and message TEXT.
  it "pages deep offsets without sorting whole rows" do
    admin = Factories.user
    sign_in_as(admin)
    WorkflowActivity.synchronously do
      5.times { |index| WorkflowActivity.record!(event_type: "workflow_created", source: "spec", message: "event #{index}") }
    end
    ordered_ids = WorkflowActivityEvent.order(occurred_at: :desc, id: :desc).pluck(:id)

    offenders = whole_row_sorted_statements("workflow_activity_events") do
      get "/api/v1/app/admin/activity", params: { per_page: 2, page: 2 }
    end

    expect(response).to have_http_status(:ok)
    expect(offenders).to be_empty
    expect(response.parsed_body.fetch("events").map { |event| event.fetch("id") }).to eq(ordered_ids[2, 2])
  end
end
