require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/overview", type: :request do
  before(:all) { ensure_solid_queue_test_tables! }
  after(:all) { drop_solid_queue_test_tables! }
  before do
    clear_solid_queue_test_tables!
    Rails.cache.clear
  end

  def cached_stuck_snapshot(items)
    Admin::StuckItemsCache::Snapshot.new(items: items, captured_at: Time.current)
  end

  def parse_body
    JSON.parse(response.body)
  end

  it "401s with a JSON error when signed out" do
    get api_v1_app_admin_overview_path

    expect(response).to have_http_status(:unauthorized)
    expect(response.media_type).to eq("application/json")
    expect(parse_body).to eq(
      "v" => 1,
      "error" => {
        "code" => "unauthorized",
        "message" => "Sign in to use the app API."
      }
    )
  end

  it "403s with a JSON error for non-admin users" do
    Factories.user
    user = Factories.user
    sign_in_as(user)

    get api_v1_app_admin_overview_path

    expect(response).to have_http_status(:forbidden)
    expect(response.media_type).to eq("application/json")
    expect(parse_body).to eq(
      "v" => 1,
      "error" => {
        "code" => "forbidden",
        "message" => "Admin access required."
      }
    )
  end

  it "returns the admin overview rollup for admin users" do
    admin = Factories.user(admin: true)
    prior_active_run_count = Run.active.count
    job = Factories.job(user: admin)
    run = job.initial_run
    run.update_columns(state: "running", started_at: 10.minutes.ago, last_heartbeat_at: 10.minutes.ago)
    allow(Admin::StuckItemsCache).to receive(:read).and_call_original
    sign_in_as(admin)

    get api_v1_app_admin_overview_path

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body).to include(
      "active_runs",
      "queued_runs",
      "recent_failures_24h",
      "github_rate_limits",
      "github_api_blocked_users",
      "agent_session_capture_rate",
      "active_storage",
      "stalled_classifier_jobs",
      "worker_health",
      "time_zones",
      "workers",
      "recurring"
    )
    expect(body["active_runs"]["total"]).to eq(prior_active_run_count + 1)
    expect(body["time_zones"]).to include(
      "rails_zone" => Rails.application.config.time_zone,
      "server_zone" => Rails.application.config.x.server_time_zone.name,
      "server_zone_source" => Rails.application.config.x.server_time_zone.source,
      "active_record_default_timezone" => "utc",
      "database_storage_policy" => "UTC"
    )
    expect(body["recurring"]).to include("count" => 0)
    expect(body["stalled_classifier_jobs"]).to include("total" => 0)
    expect(body["recurring"]).not_to have_key("overdue")
    expect(body).not_to have_key("resource_admission")
    expect(body).not_to have_key("chat_scoped_events")
    expect(body).not_to include("stuck", "stuck_pagination", "stuck_snapshot")
    expect(Admin::StuckItemsCache).not_to have_received(:read)
  end

  it "surfaces stalled classifier-pending Jobs on the admin overview" do
    admin = Factories.user(admin: true)
    repo = Factories.repository(user: admin)
    job = Job.create!(user: admin, repository: repo, issue_number: 4846)
    job.update_columns(created_at: 20.minutes.ago, updated_at: 20.minutes.ago)
    sign_in_as(admin)

    get api_v1_app_admin_overview_path

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("stalled_classifier_jobs")).to include(
      "total" => 1,
      "oldest_job_id" => job.id,
      "oldest_job_slug" => job.slug,
      "oldest_job_path" => "/jobs/#{job.slug}"
    )
  end

  it "keeps the default overview query budget off recurring execution history" do
    admin = Factories.user(admin: true)
    task = SolidQueue::RecurringTask.create!(
      key: "poll_repositories",
      class_name: "PollAllInputSourcesJob",
      schedule: "*/5 * * * *",
      static: true,
      created_at: Time.current,
      updated_at: Time.current
    )
    recurring_job = SolidQueue::Job.create!(
      class_name: "PollAllInputSourcesJob",
      queue_name: "polling",
      priority: 0,
      arguments: { "arguments" => [] },
      created_at: 20.minutes.ago,
      updated_at: 20.minutes.ago,
      finished_at: 19.minutes.ago
    )
    SolidQueue::RecurringExecution.create!(
      task_key: task.key,
      run_at: 20.minutes.ago,
      job: recurring_job,
      created_at: 20.minutes.ago
    )
    sign_in_as(admin)

    metrics = capture_performance_budget { get api_v1_app_admin_overview_path }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("recurring")).to eq("count" => 1)
    expect_performance_budget(
      metrics,
      max_sql: 32,
      max_payload_bytes: 80.kilobytes,
      forbidden_sql: [ /\bFROM "?solid_queue_recurring_executions"?/i ]
    )
  end

  it "returns cadence-aware recurring overdue tasks for the recurring diagnostics page" do
    admin = Factories.user(admin: true)
    travel_to Time.zone.parse("2026-06-05 12:00:00 UTC") do
      five_minute_task = SolidQueue::RecurringTask.create!(
        key: "poll_repositories",
        class_name: "PollAllInputSourcesJob",
        schedule: "every 5 minutes",
        static: true,
        created_at: Time.current,
        updated_at: Time.current
      )
      hourly_task = SolidQueue::RecurringTask.create!(
        key: "refresh_retention_size_snapshot",
        class_name: "RetentionSizeSnapshotJob",
        schedule: "every hour",
        static: true,
        created_at: Time.current,
        updated_at: Time.current
      )
      never_run_task = SolidQueue::RecurringTask.create!(
        key: "sample_global_metrics",
        class_name: "SampleGlobalMetricsJob",
        schedule: "every minute",
        static: true,
        created_at: Time.current,
        updated_at: Time.current
      )
      stale_job = solid_queue_job(class_name: five_minute_task.class_name, queue_name: "polling", finished_at: 11.minutes.ago)
      fresh_hourly_job = solid_queue_job(class_name: hourly_task.class_name, queue_name: "cleanup", finished_at: 20.minutes.ago)
      SolidQueue::RecurringExecution.create!(task_key: five_minute_task.key, run_at: 11.minutes.ago, job: stale_job, created_at: 11.minutes.ago)
      SolidQueue::RecurringExecution.create!(task_key: hourly_task.key, run_at: 20.minutes.ago, job: fresh_hourly_job, created_at: 20.minutes.ago)
      sign_in_as(admin)

      get api_v1_app_admin_overview_path, params: { page: "recurring" }

      expect(response).to have_http_status(:ok)
      recurring = parse_body.fetch("recurring")
      expect(recurring).to include("count" => 3)
      expect(recurring.fetch("overdue")).to contain_exactly(
        { "key" => five_minute_task.key, "age_seconds" => 660 },
        { "key" => never_run_task.key, "age_seconds" => nil, "never_run" => true }
      )
    end
  end

  it "does not show stale false Codex model-list decode failures as provider usage circuits" do
    admin = Factories.user(admin: true)
    job = Factories.job(user: admin, agent_provider: "codex")
    run = job.initial_run
    message = "failed to refresh available models: stream disconnected before completion: failed to decode models response: unknown variant `max`, expected none/minimal/low/medium/high/xhigh"
    run.update_columns(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: "provider_usage_limit",
      finished_at: 1.minute.ago
    )
    ProviderAvailabilityEvidence.create!(
      user: admin,
      run: run,
      provider: "codex",
      account_id: CodexAccountScope.for_user(admin),
      model: "for",
      status: "exhausted",
      source: "codex_invocation_failure",
      observed_at: 1.minute.ago,
      details: { message: message }
    )
    allow(Admin::StuckItemsCache).to receive(:read).and_return(cached_stuck_snapshot([]))
    sign_in_as(admin)

    get api_v1_app_admin_overview_path

    expect(response).to have_http_status(:ok)
    reasons = parse_body.fetch("provider_circuits").map { |circuit| circuit["reason"] }
    expect(reasons).not_to include("provider usage limit exhausted for model for")
  end

  it "keeps raw worker health metrics out of the overview payload" do
    admin = Factories.user(admin: true)
    InstanceVersion.create!(
      hostname: "worker-a",
      role: "worker",
      version: "abc123",
      started_at: 5.minutes.ago,
      last_heartbeat_at: 10.seconds.ago
    )
    WorkerHostHealthSample.create!(
      hostname: "worker-a",
      role: "worker",
      version: "abc123",
      observed_at: 1.minute.ago,
      cpu_used_percent: 42,
      raw_metrics: { "large" => "payload" }
    )
    allow(Admin::StuckItemsCache).to receive(:read).and_return(cached_stuck_snapshot([]))
    sign_in_as(admin)

    get api_v1_app_admin_overview_path

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("worker_health", "levels")).to eq("ok" => 1)
    expect(body.fetch("worker_health")).not_to include("hosts", "current")
    expect(body).not_to have_key("worker_data_root_usages")
  end

  it "returns resource admission diagnostics only when requested for the subpage" do
    admin = Factories.user(admin: true)
    resource_admission = {
      windows: { recent_hours: 24, delayed_hours: 6 },
      active_consumers: [],
      recent_top_consumers: []
    }
    allow(Admin::ResourceAdmissionDiagnosticsPayload).to receive(:new)
      .and_return(instance_double(Admin::ResourceAdmissionDiagnosticsPayload, as_json: resource_admission))
    allow(Admin::StuckItemsCache).to receive(:read).and_return(cached_stuck_snapshot([]))
    sign_in_as(admin)

    get api_v1_app_admin_overview_path, params: { page: "resource_admission" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["resource_admission"]).to include(
      "windows" => include("recent_hours" => 24, "delayed_hours" => 6),
      "active_consumers" => [],
      "recent_top_consumers" => []
    )
    expect(parse_body).not_to have_key("chat_scoped_events")
    expect(parse_body.keys).to eq([ "v", "resource_admission" ])
  end

  it "returns scoped chat event diagnostics only when requested for the subpage" do
    admin = Factories.user(admin: true)
    allow(Admin::StuckItemsCache).to receive(:read).and_return(cached_stuck_snapshot([]))
    sign_in_as(admin)

    get api_v1_app_admin_overview_path, params: { page: "scoped_chat_events" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["chat_scoped_events"]).to include(
      "window_hours" => 24,
      "by_decision" => include("no_op" => 0, "respond" => 0, "act" => 0),
      "recent" => []
    )
    expect(parse_body).not_to have_key("resource_admission")
  end

  def solid_queue_job(class_name:, queue_name:, arguments: { "arguments" => [] }, finished_at: nil, priority: 0, scheduled_at: nil)
    SolidQueue::Job.create!(
      class_name: class_name,
      queue_name: queue_name,
      priority: priority,
      arguments: arguments,
      created_at: Time.current,
      updated_at: Time.current,
      finished_at: finished_at,
      scheduled_at: scheduled_at
    )
  end

  it "includes per-worker data-root usage only when requested" do
    admin = Factories.user(admin: true)
    sign_in_as(admin)

    get api_v1_app_admin_overview_path
    expect(parse_body).not_to have_key("worker_data_root_usages")

    get api_v1_app_admin_overview_path, params: { include: "worker_data_root_usages" }
    expect(parse_body).to have_key("worker_data_root_usages")
  end
end
