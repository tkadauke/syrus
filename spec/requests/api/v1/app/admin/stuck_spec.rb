require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/stuck", type: :request do
  def parse_body
    JSON.parse(response.body)
  end

  before { allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new) }

  let_it_be(:admin) { Factories.user }
  let_it_be(:non_admin) do
    admin
    Factories.user
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/admin/stuck", params: { include_diagnostics: true }

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "403s with a JSON error for non-admin users" do
    sign_in_as(non_admin)

    get "/api/v1/app/admin/stuck", params: { include_diagnostics: true }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "returns stuck items for admin users" do
    sign_in_as(admin)
    job = Factories.job(user: admin)
    run = job.initial_run
    run.update_columns(state: "running",
                       started_at: 10.minutes.ago,
                       last_heartbeat_at: 10.minutes.ago)

    get "/api/v1/app/admin/stuck", params: { include_diagnostics: true }

    expect(response).to have_http_status(:ok)
    expect(parse_body["items"].first).to include(
      "kind" => "running_run_without_live_worker_evidence",
      "severity" => "alarm",
      "attention_state" => "auto_repairable",
      "run_id" => run.id,
      "workflow_id" => run.step.workflow.id,
      "workflow_slug" => "WF-#{run.step.workflow.id}",
      "workflow_path" => "/jobs/#{job.id}?tab=workflows#workflow-#{run.step.workflow.id}",
      "workflow_trigger_kind" => "initial",
      "step_kind" => "prepare",
      "job_id" => job.id,
      "job_state" => job.reload.state,
      "job_path" => "/jobs/#{job.id}",
      "force_fail_path" => "/api/v1/app/admin/jobs/#{job.id}/force_fail",
      "has_transcript" => false
    )
    expect(parse_body["items"].first["repair_plan"].fetch("action")).to match(/\Amark_worker_died/)
  end

  it "omits diagnostic objects from the polling payload by default" do
    sign_in_as(admin)
    job = Factories.job(user: admin)
    job.initial_run.update_columns(state: "running", started_at: 10.minutes.ago, last_heartbeat_at: 10.minutes.ago)

    get "/api/v1/app/admin/stuck"

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("items").first).not_to include("issue", "repair_plan", "repair_execution")
  end

  it "uses a fresh stuck snapshot instead of recomputing the reconciler on normal page loads" do
    sign_in_as(admin)
    snapshot = Admin::StuckItemsCache.write(
      items: [ {
        "kind" => "cached_stuck_item",
        "severity" => "warn",
        "detail" => "cached",
        "age_label" => "1m",
        "run_id" => nil,
        "workflow_id" => nil,
        "job_id" => nil
      } ],
      captured_at: Time.current
    )
    metrics = capture_performance_budget { get "/api/v1/app/admin/stuck", params: { include_diagnostics: true } }

    expect(metrics.fetch(:queries).grep(/FROM ["\x60]?(runs|workflows|work_units)\b/i)).to be_empty

    expect(response).to have_http_status(:ok)
    expect(parse_body["items"]).to eq(snapshot.items)
    expect(parse_body.dig("snapshot", "stale")).to eq(false)
  end

  it "refreshes an expired snapshot before evaluating its conditional GET" do
    sign_in_as(admin)
    captured_at = Time.current
    Admin::StuckItemsCache.write(items: [ { "kind" => "expired" } ], captured_at: captured_at, force: true)

    get "/api/v1/app/admin/stuck"
    etag = response.headers.fetch("ETag")
    expect(parse_body.fetch("items")).to include(include("kind" => "expired"))

    run = Factories.job_with_run(user: admin, run_attrs: {
      state: "running", started_at: 10.minutes.ago, last_heartbeat_at: 10.minutes.ago
    }).initial_run

    travel_to(captured_at + Admin::StuckItemsCache::STALE_AFTER + 1.second) do
      get "/api/v1/app/admin/stuck", headers: { "If-None-Match" => etag }
    end

    expect(response).to have_http_status(:ok)
    expect(response.headers.fetch("ETag")).not_to eq(etag)
    items = parse_body.fetch("items")
    expect(items).to include(include("run_id" => run.id, "kind" => "running_run_without_live_worker_evidence"))
    expect(items).not_to include(include("kind" => "expired"))
    expect(Time.iso8601(parse_body.dig("snapshot", "captured_at"))).to be > captured_at
  end

  it "paginates stuck items 50 at a time" do
    sign_in_as(admin)
    Admin::StuckItemsCache.write(
      items: 51.times.map { |index| { "kind" => "cached_stuck_item", "ordinal" => index + 1 } },
      captured_at: Time.current
    )

    get "/api/v1/app/admin/stuck", params: { page: 2 }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["items"].size).to eq(1)
    expect(body["items"].first).to include("ordinal" => 51)
    expect(body["pagination"]).to include(
      "page" => 2,
      "per_page" => 50,
      "total" => 51,
      "total_pages" => 2,
      "first_item" => 51,
      "last_item" => 51,
      "previous_path" => "/admin/stuck?page=1",
      "next_path" => nil
    )
  end

  it "filters and sorts cached stuck items before pagination" do
    sign_in_as(admin)
    Admin::StuckItemsCache.write(
      items: [
        { "kind" => "stale_run", "severity" => "warn", "attention_state" => "waiting", "detail" => "later", "age_label" => "2m", "run_id" => 2, "workflow_id" => nil, "job_id" => nil },
        { "kind" => "stale_run", "severity" => "alarm", "attention_state" => "auto_repairable", "detail" => "earlier", "age_label" => "1m", "run_id" => 1, "workflow_id" => nil, "job_id" => nil },
        { "kind" => "blocked_workflow", "severity" => "warn", "attention_state" => "waiting", "detail" => "other", "age_label" => "3m", "run_id" => nil, "workflow_id" => 4, "job_id" => nil }
      ],
      captured_at: Time.current
    )
    q = Filters::QueryParam.encode("and" => [ { "field" => "kind", "op" => "is", "value" => "stale_run" } ])

    get "/api/v1/app/admin/stuck", params: { q: q, sort: "severity", direction: "asc" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["items"].map { |item| item["run_id"] }).to eq([ 1, 2 ])
    expect(body["pagination"]).to include("total" => 2, "first_item" => 1, "last_item" => 2)
    expect(body["filter_schema"].map { |field| field["field"] }).to include("severity", "status", "kind", "job_id", "workflow_id", "run_id")
    expect(body["filters"]).to include("kind" => "stale_run", "sort" => "severity", "direction" => "asc")
  end

  it "filters cached stuck items by status using the serialized attention state" do
    sign_in_as(admin)
    Admin::StuckItemsCache.write(
      items: [
        { "kind" => "stale_run", "severity" => "warn", "attention_state" => "waiting", "detail" => "later", "age_label" => "2m", "run_id" => 2, "workflow_id" => nil, "job_id" => nil },
        { "kind" => "stale_run", "severity" => "alarm", "attention_state" => "auto_repairable", "detail" => "earlier", "age_label" => "1m", "run_id" => 1, "workflow_id" => nil, "job_id" => nil },
        { "kind" => "blocked_workflow", "severity" => "warn", "attention_state" => "operator_action_required", "detail" => "other", "age_label" => "3m", "run_id" => nil, "workflow_id" => 4, "job_id" => nil }
      ],
      captured_at: Time.current
    )
    q = Filters::QueryParam.encode("and" => [ { "field" => "status", "op" => "is", "value" => "waiting" } ])

    get "/api/v1/app/admin/stuck", params: { q: q }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["items"].map { |item| item["run_id"] }).to eq([ 2 ])
    expect(body["filters"]).to include("status" => "waiting")
  end

  it "sorts cached stuck item ages by seconds instead of age label text" do
    sign_in_as(admin)
    Admin::StuckItemsCache.write(
      items: [
        { "kind" => "day_old", "severity" => "warn", "attention_state" => "waiting", "age_label" => "1d", "age_seconds" => 1.day.to_i, "run_id" => 1 },
        { "kind" => "hour_old", "severity" => "warn", "attention_state" => "waiting", "age_label" => "2h", "age_seconds" => 2.hours.to_i, "run_id" => 2 },
        { "kind" => "minute_old", "severity" => "warn", "attention_state" => "waiting", "age_label" => "5m", "age_seconds" => 5.minutes.to_i, "run_id" => 3 },
        { "kind" => "legacy_cached", "severity" => "warn", "attention_state" => "waiting", "age_label" => "10m", "run_id" => 4 },
        { "kind" => "unknown_age", "severity" => "warn", "attention_state" => "waiting", "age_label" => "-", "age_seconds" => nil, "run_id" => 5 }
      ],
      captured_at: Time.current
    )

    get "/api/v1/app/admin/stuck", params: { sort: "age", direction: "asc" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["items"].map { |item| item["run_id"] }).to eq([ 3, 4, 2, 1, 5 ])
  end

  it "surfaces a stale queued retry Run even when the Workflow has previous Runs" do
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!
    sign_in_as(admin)
    job = Factories.job(user: admin)
    workflow = job.latest_workflow
    step = workflow.first_step
    previous_run = job.initial_run
    previous_run.update_columns(state: "failed", finished_at: 6.minutes.ago)
    retry_run = step.runs.create!(
      job: job,
      user: admin,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago
    )
    clear_solid_queue_test_tables!
    workflow.update_columns(state: "running", started_at: 6.minutes.ago)
    step.update_columns(state: "queued")

    get "/api/v1/app/admin/stuck", params: { include_diagnostics: true }

    expect(response).to have_http_status(:ok)
    item = parse_body["items"].find { |row| row["run_id"] == retry_run.id }
    expect(item).to include(
      "kind" => "queued_run_without_queue_claim",
      "attention_state" => "auto_repairable",
      "run_id" => retry_run.id,
      "workflow_id" => workflow.id,
      "job_id" => job.id
    )
    expect(item["repair_plan"]).to include("action" => "reenqueue_run", "auto_executable" => true)
  ensure
    clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
  end

  it "surfaces running jobs without active runtime work" do
    sign_in_as(admin)
    job = Factories.job_record(user: admin, state: "running", updated_at: 10.minutes.ago)

    get "/api/v1/app/admin/stuck", params: { include_diagnostics: true }

    expect(response).to have_http_status(:ok)
    expect(parse_body["items"]).to include(include(
      "kind" => "job_without_active_runtime_work",
      "severity" => "alarm",
      "attention_state" => "operator_action_required",
      "job_id" => job.id,
      "job_state" => "running",
      "force_fail_path" => "/api/v1/app/admin/jobs/#{job.id}/force_fail"
    ))
  end

  it "labels blocked queued workflows as waiting instead of operator-required" do
    sign_in_as(admin)
    job = Factories.job(user: admin)
    job.repository.update!(
      main_branch_health_enabled: true,
      main_branch_repair_blocks_work: true,
      ci_health: "broken",
      grader_health: "broken",
      landing_paused: true
    )
    workflow = job.latest_workflow
    run = job.initial_run
    run.destroy!
    workflow.update_columns(
      state: "queued",
      created_at: 10.minutes.ago
    )
    workflow.update!(artifacts: {
      "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
      "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
    })
    attach_work_unit(
      workflow,
      state: "blocked",
      blocked_reason: "main_branch_health",
      blocked_until: 3.minutes.from_now,
      blocked_details: { "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON }
    )
    workflow.first_step.update_columns(state: "queued")

    get "/api/v1/app/admin/stuck", params: { include_diagnostics: true }

    expect(response).to have_http_status(:ok)
    item = parse_body.fetch("items").find { |row| row["kind"] == "queued_workflow_without_first_run" }
    expect(item).to include(
      "attention_state" => "waiting",
      "workflow_id" => workflow.id,
      "job_id" => job.id
    )
    expect(item.fetch("repair_plan")).to include("action" => "wait_for_start_block_to_clear")
  end

  it "labels paused run queues as waiting instead of operator-required" do
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!
    sign_in_as(admin)
    job = Factories.job(user: admin)
    run = job.initial_run
    run.update_columns(state: "queued", created_at: 10.minutes.ago, updated_at: 10.minutes.ago)
    SolidQueue::Pause.create!(queue_name: "runs")

    get "/api/v1/app/admin/stuck", params: { include_diagnostics: true }

    expect(response).to have_http_status(:ok)
    item = parse_body.fetch("items").find { |row| row["kind"] == "runs_paused" }
    expect(item).to include(
      "attention_state" => "waiting",
      "run_id" => run.id,
      "job_id" => job.id
    )
    expect(item.fetch("repair_plan")).to include("action" => "wait_for_queue_resume")
  ensure
    clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
  end
end
