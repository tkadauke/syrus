require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/queue/*", type: :request do
  before(:all) { ensure_solid_queue_test_tables! }
  after(:all) { drop_solid_queue_test_tables! }
  before { clear_solid_queue_test_tables! }

  def parse_body
    JSON.parse(response.body)
  end

  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:non_admin) do
    admin
    Factories.user
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/admin/queue/active"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "403s with a JSON error for non-admin users" do
    sign_in_as(non_admin)

    get "/api/v1/app/admin/queue/active"

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "returns active claimed executions for admin users" do
    sign_in_as(admin)
    process = solid_queue_process(hostname: "worker-a", pid: 101)
    run_job = solid_queue_job(class_name: "RunJob", queue_name: "runs", arguments: { "arguments" => [ 42 ] })
    chat_job = solid_queue_job(class_name: "ChatTurnJob", queue_name: "chat", arguments: { "arguments" => [ 7 ] })
    SolidQueue::ClaimedExecution.create!(job: run_job, process: process, created_at: 2.minutes.ago)
    SolidQueue::ClaimedExecution.create!(job: chat_job, process: process, created_at: 1.minute.ago)

    get "/api/v1/app/admin/queue/active"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["jobs"].map { |job| job["class_name"] }).to eq([ "ChatTurnJob", "RunJob" ])
    expect(body["jobs"].first).to include(
      "queue_name" => "chat",
      "arguments" => [ 7 ]
    )
    expect(body["filter"]).to eq("and" => [])
    expect(body.dig("controls", "filter_schema").map { |field| field["field"] }).to include(
      "queue_name",
      "job_class",
      "job_id",
      "priority",
      "created_at",
      "scheduled_at"
    )
    expect(body["smart_folders"].find { |folder| folder["name"] == "Runs" }).to include(
      "count" => 1,
      "i18n_key" => "admin_queue_runs",
      "position" => SmartFolder.for_subject(:admin_queue).find_by!(name: "Runs").position,
      "path" => a_string_matching(%r{\A/admin/queue/active\?smart_folder_id=})
    )
  end

  it "shows queue depth and failures grouped by plugin" do
    sign_in_as(admin)
    process = solid_queue_process(hostname: "worker-a", pid: 101)
    plugin_job = solid_queue_job(class_name: "ExternalPluginJob", queue_name: "plugin_external_example")
    video_job = solid_queue_job(class_name: "VideoWalkthroughs::AnalysisJob", queue_name: "videos")
    SolidQueue::ClaimedExecution.create!(job: plugin_job, process: process)
    SolidQueue::ClaimedExecution.create!(job: video_job, process: process)

    get "/api/v1/app/admin/queue/active"

    expect(parse_body.fetch("plugin_queues")).to contain_exactly(
      include("plugin" => "external_example", "queue" => "plugin_external_example", "depth" => 1, "failed_count" => 0),
      include("plugin" => "video_walkthroughs", "queue" => "videos", "depth" => 1, "failed_count" => 0)
    )
  end

  it "truncates large job arguments unless full arguments are requested" do
    sign_in_as(admin)
    process = solid_queue_process(hostname: "worker-a", pid: 101)
    arguments = [ "x" * (Admin::Queue::Payload::ARGUMENT_PREVIEW_LIMIT + 1) ]
    job = solid_queue_job(class_name: "RunJob", queue_name: "runs", arguments: { "arguments" => arguments })
    SolidQueue::ClaimedExecution.create!(job: job, process: process)

    get "/api/v1/app/admin/queue/active"

    serialized = parse_body.fetch("jobs").first.fetch("arguments")
    expect(serialized).to include(
      "truncated" => true,
      "original_length" => be > Admin::Queue::Payload::ARGUMENT_PREVIEW_LIMIT
    )
    expect(serialized.fetch("preview").length).to eq(Admin::Queue::Payload::ARGUMENT_PREVIEW_LIMIT)

    get "/api/v1/app/admin/queue/active", params: { include: "arguments" }

    expect(parse_body.fetch("jobs").first.fetch("arguments")).to eq(arguments)
  end

  it "sorts active claimed executions with an allowlisted column" do
    sign_in_as(admin)
    process = solid_queue_process(hostname: "worker-a", pid: 101)
    run_job = solid_queue_job(class_name: "RunJob", queue_name: "runs")
    chat_job = solid_queue_job(class_name: "ChatTurnJob", queue_name: "chat")
    SolidQueue::ClaimedExecution.create!(job: run_job, process: process, created_at: 2.minutes.ago)
    SolidQueue::ClaimedExecution.create!(job: chat_job, process: process, created_at: 1.minute.ago)

    get "/api/v1/app/admin/queue/active", params: { sort: "queue", direction: "desc" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["jobs"].map { |job| job["queue_name"] }).to eq([ "runs", "chat" ])
    expect(body["sort"]).to eq("column" => "queue", "direction" => "desc")
  end

  it "serializes and sorts core queue timing and priority fields" do
    sign_in_as(admin)
    process = solid_queue_process(hostname: "worker-a", pid: 101)
    low = solid_queue_job(class_name: "LowPriorityJob", queue_name: "runs", priority: 10, scheduled_at: 5.minutes.from_now)
    high = solid_queue_job(class_name: "HighPriorityJob", queue_name: "runs", priority: 1, scheduled_at: 1.minute.from_now)
    SolidQueue::ClaimedExecution.create!(job: low, process: process, created_at: 2.minutes.ago)
    SolidQueue::ClaimedExecution.create!(job: high, process: process, created_at: 1.minute.ago)

    get "/api/v1/app/admin/queue/active", params: { sort: "priority", direction: "asc" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["jobs"].map { |job| job["id"] }).to eq([ high.id, low.id ])
    expect(body["jobs"].first).to include("priority" => 1, "scheduled_at" => high.scheduled_at.iso8601(3))
    expect(body["sort"]).to eq("column" => "priority", "direction" => "asc")
  end

  it "applies queue smart folders to filter jobs" do
    sign_in_as(admin)
    SmartFolder.ensure_admin_queue_builtins!
    process = solid_queue_process(hostname: "worker-a", pid: 101)
    run_job = solid_queue_job(class_name: "RunJob", queue_name: "runs")
    chat_job = solid_queue_job(class_name: "ChatTurnJob", queue_name: "chat")
    SolidQueue::ClaimedExecution.create!(job: run_job, process: process, created_at: 2.minutes.ago)
    SolidQueue::ClaimedExecution.create!(job: chat_job, process: process, created_at: 1.minute.ago)
    folder = SmartFolder.for_subject(:admin_queue).find_by!(name: "Runs")

    get "/api/v1/app/admin/queue/active", params: { smart_folder_id: folder.id }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["active_smart_folder_id"]).to eq(folder.id)
    expect(body["jobs"].map { |job| job["queue_name"] }).to eq([ "runs" ])
    expect(body["filter"]).to eq(Filters::SmartFolderResolution.preset_tree(folder.builtin_key))
    expect(body["smart_folders"].find { |row| row["id"] == folder.id }).to include("active" => true, "count" => 1)
  end

  it "batches builtin folder and plugin counts as queues grow" do
    sign_in_as(admin)
    process = solid_queue_process(hostname: "worker-a", pid: 101)
    run_job = solid_queue_job(class_name: "RunJob", queue_name: "runs")
    chat_job = solid_queue_job(class_name: "ChatTurnJob", queue_name: "chat")
    SolidQueue::ClaimedExecution.create!(job: run_job, process: process, created_at: 2.minutes.ago)
    baseline = capture_sql { get "/api/v1/app/admin/queue/active" }
    expect(response).to have_http_status(:ok)
    SolidQueue::ClaimedExecution.create!(job: chat_job, process: process, created_at: 1.minute.ago)

    queries = capture_sql { get "/api/v1/app/admin/queue/active" }

    expect(response).to have_http_status(:ok)
    folders = parse_body["smart_folders"].index_by { |folder| folder["name"] }
    expect(folders.fetch("Runs")["count"]).to eq(1)
    expect(folders.fetch("Chat")["count"]).to eq(1)
    grouped = queries.select { |sql| grouped_queue_count_query?(sql) }
    expect(grouped.tally.select { |_, count| count > 1 }).to be_empty
    expect(grouped.size).to be <= baseline.count { |sql| grouped_queue_count_query?(sql) }
    expect(queries.select { |sql| per_folder_queue_count_query?(sql) }).to be_empty
  end

  it "returns the active user-defined queue folder filter when no q is present" do
    sign_in_as(admin)
    process = solid_queue_process(hostname: "worker-a", pid: 101)
    run_job = solid_queue_job(class_name: "RunJob", queue_name: "runs")
    chat_job = solid_queue_job(class_name: "ChatTurnJob", queue_name: "chat")
    SolidQueue::ClaimedExecution.create!(job: run_job, process: process, created_at: 2.minutes.ago)
    SolidQueue::ClaimedExecution.create!(job: chat_job, process: process, created_at: 1.minute.ago)
    folder_tree = {
      "and" => [
        { "field" => "queue_name", "op" => "is", "value" => "runs" }
      ]
    }
    folder = admin.smart_folders.create!(
      name: "Run queue",
      kind: "user_defined",
      subject_type: "admin_queue",
      filter: folder_tree,
      position: 0
    )

    get "/api/v1/app/admin/queue/active", params: { smart_folder_id: folder.id }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["filter"]).to eq(folder_tree)
    expect(body["jobs"].map { |job| job["queue_name"] }).to eq([ "runs" ])
  end

  it "exposes a built-in folder as editable filter state and honors last-chip removal" do
    sign_in_as(admin)
    SmartFolder.ensure_admin_queue_builtins!
    folder = SmartFolder.for_subject(:admin_queue).find_by!(name: "Runs")

    get "/api/v1/app/admin/queue/active", params: { smart_folder_id: folder.id }
    expect(parse_body["filter"]).to eq(Filters::SmartFolderResolution.preset_tree(folder.builtin_key))

    added = { "and" => [
      { "field" => "smart_folder_preset", "op" => "is", "value" => folder.builtin_key },
      { "field" => "queue_name", "op" => "is", "value" => "runs" }
    ] }
    edited = { "and" => [ { "field" => "queue_name", "op" => "is", "value" => "merges" } ] }
    contradictory = { "and" => [ { "field" => "queue_name", "op" => "is", "value" => "default" } ] }

    [ added, edited, contradictory ].each do |tree|
      get "/api/v1/app/admin/queue/active", params: { smart_folder_id: folder.id, q: Filters::QueryParam.encode(tree) }
      expect(parse_body["filter"]).to eq(tree)
    end

    get "/api/v1/app/admin/queue/active", params: {
      smart_folder_id: folder.id,
      q: Filters::QueryParam.encode("and" => [])
    }
    expect(parse_body["filter"]).to eq("and" => [])
  end

  it "returns only the URL queue filter when a user-defined folder also has q" do
    sign_in_as(admin)
    process = solid_queue_process(hostname: "worker-a", pid: 101)
    run_job = solid_queue_job(class_name: "RunJob", queue_name: "runs")
    chat_job = solid_queue_job(class_name: "ChatTurnJob", queue_name: "chat")
    SolidQueue::ClaimedExecution.create!(job: run_job, process: process, created_at: 2.minutes.ago)
    SolidQueue::ClaimedExecution.create!(job: chat_job, process: process, created_at: 1.minute.ago)
    folder_tree = {
      "and" => [
        { "field" => "queue_name", "op" => "is", "value" => "runs" }
      ]
    }
    url_tree = {
      "and" => [
        { "field" => "queue_name", "op" => "is", "value" => "chat" }
      ]
    }
    folder = admin.smart_folders.create!(
      name: "Run queue",
      kind: "user_defined",
      subject_type: "admin_queue",
      filter: folder_tree,
      position: 0
    )

    get "/api/v1/app/admin/queue/active", params: { smart_folder_id: folder.id, q: Filters::QueryParam.encode(url_tree) }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["filter"]).to eq(url_tree)
    expect(body["jobs"].map { |job| job["queue_name"] }).to eq([ "chat" ])
  end

  it "returns pending ready executions with a total" do
    sign_in_as(admin)
    run_job = solid_queue_job(class_name: "RunJob", queue_name: "runs")
    chat_job = solid_queue_job(class_name: "ChatTurnJob", queue_name: "chat")
    chat_job.ready_execution.update!(created_at: 2.minutes.ago)
    run_job.ready_execution.update!(created_at: 1.minute.ago)

    get "/api/v1/app/admin/queue/pending"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["total"]).to eq(2)
    expect(body["jobs"].map { |job| job["queue_name"] }).to eq([ "chat", "runs" ])
  end

  it "returns pending pagination metadata" do
    sign_in_as(admin)
    3.times { |i| solid_queue_job(class_name: "RunJob", queue_name: "runs-#{i}") }

    get "/api/v1/app/admin/queue/pending"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["pagination"]).to include(
      "page" => 1,
      "per_page" => 100,
      "total_pages" => 1,
      "has_previous_page" => false,
      "has_next_page" => false,
      "previous_page" => nil,
      "next_page" => nil
    )
  end

  it "includes i18n_key for builtin folders and nil for user-defined folders" do
    sign_in_as(admin)
    admin.smart_folders.create!(
      name: "My queue",
      kind: "user_defined",
      subject_type: "admin_queue",
      filter: { "and" => [] },
      position: 0
    )

    get "/api/v1/app/admin/queue/active"

    expect(response).to have_http_status(:ok)
    body = parse_body
    builtin = body["smart_folders"].find { |folder| folder["name"] == "Failed today" }
    expect(builtin).to include("i18n_key" => "failed_today", "kind" => "builtin")
    user_defined = body["smart_folders"].find { |folder| folder["name"] == "My queue" }
    expect(user_defined).to include("i18n_key" => nil, "kind" => "user_defined")
  end

  it "handles queue filters with unknown fields" do
    sign_in_as(admin)
    tree = { "and" => [ { "field" => "retired_field", "op" => "is", "value" => "runs" } ] }

    get "/api/v1/app/admin/queue/active", params: { q: Filters::QueryParam.encode(tree) }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_filter")
  end

  it "returns recent failed executions" do
    sign_in_as(admin)
    failed_job = solid_queue_job(class_name: "RunJob", queue_name: "runs", arguments: { "arguments" => [ 9 ] })
    SolidQueue::FailedExecution.create!(
      job: failed_job,
      created_at: 5.minutes.ago,
      error: { "exception_class" => "RuntimeError", "message" => "boom" }
    )

    queries = capture_sql { get "/api/v1/app/admin/queue/failed" }

    expect(response).to have_http_status(:ok)
    failed_execution_queries = queries.select { |sql| sql.include?("solid_queue_failed_executions") }
    expect(failed_execution_queries).not_to be_empty
    failed_execution_queries.each do |sql|
      expect(sql.scan(/solid_queue_failed_executions[^\\n]+created_at[^\\n]+>=/).size).to be <= 1
    end
    expect(parse_body["failures"].first).to include(
      "class_name" => "RunJob",
      "arguments" => [ 9 ],
      "exception_class" => "RuntimeError",
      "message" => "boom"
    )
    expect(parse_body["filter"]).to eq(
      "and" => [
        { "field" => "failed_since", "op" => "within_last", "value" => { "n" => 1, "unit" => "days" } }
      ]
    )
  end

  it "applies the failed since query param to the failed executions query" do
    sign_in_as(admin)

    travel_to Time.zone.parse("2026-10-13 12:00:00 UTC") do
      old_job = solid_queue_job(class_name: "OldRunJob", queue_name: "runs")
      recent_job = solid_queue_job(class_name: "RecentRunJob", queue_name: "runs")
      SolidQueue::FailedExecution.create!(job: old_job, created_at: 2.hours.ago, error: { "message" => "old" })
      SolidQueue::FailedExecution.create!(job: recent_job, created_at: 30.minutes.ago, error: { "message" => "recent" })
      since = 1.hour.ago.iso8601

      get "/api/v1/app/admin/queue/failed", params: { since: since }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["since"]).to eq(since)
      expect(body["failures"].map { |failure| failure["class_name"] }).to eq([ "RecentRunJob" ])
      expect(body["filter"]).to eq(
        "and" => [
          { "field" => "failed_since", "op" => "after", "value" => since }
        ]
      )
    end
  end

  it "rejects malformed failed since query params" do
    sign_in_as(admin)

    get "/api/v1/app/admin/queue/failed", params: { since: "not-a-time" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_filter")
  end

  it "reports the failed since lower bound from the active smart folder" do
    sign_in_as(admin)

    travel_to Time.zone.parse("2026-10-13 12:00:00 UTC") do
      SmartFolder.ensure_admin_queue_builtins!
      folder = SmartFolder.for_subject(:admin_queue).find_by!(name: "Failed this hour")

      get "/api/v1/app/admin/queue/failed", params: { smart_folder_id: folder.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body["since"]).to eq(1.hour.ago.iso8601)
    end
  end

  it "does not advertise unsupported failed error-field sorting" do
    sign_in_as(admin)
    failed_job = solid_queue_job(class_name: "RunJob", queue_name: "runs")
    SolidQueue::FailedExecution.create!(
      job: failed_job,
      created_at: 5.minutes.ago,
      error: { "exception_class" => "RuntimeError", "message" => "boom" }
    )

    get "/api/v1/app/admin/queue/failed", params: { sort: "message", direction: "asc" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["sort"]).to eq("column" => "created_at", "direction" => "desc")
  end

  it "does not scan failed executions through a materialized job-id allowlist" do
    sign_in_as(admin)
    3.times do |i|
      failed_job = solid_queue_job(class_name: "RunJob", queue_name: "runs", arguments: { "arguments" => [ i ] })
      SolidQueue::FailedExecution.create!(job: failed_job, created_at: i.minutes.ago, error: { "message" => "boom #{i}" })
    end
    tree = {
      "or" => [
        { "field" => "queue_name", "op" => "is", "value" => "runs" },
        { "field" => "job_class", "op" => "is", "value" => "RunJob" }
      ]
    }

    queries = capture_sql { get "/api/v1/app/admin/queue/failed", params: { q: Filters::QueryParam.encode(tree) } }

    expect(response).to have_http_status(:ok)
    expect(parse_body["failures"].size).to eq(3)
    expect(queries).not_to include_failed_execution_job_id_in_query
  end

  it "handles malformed failed_since filter durations" do
    sign_in_as(admin)
    tree = { "and" => [ { "field" => "failed_since", "op" => "within_last", "value" => { "n" => 1, "unit" => "" } } ] }

    get "/api/v1/app/admin/queue/failed", params: { q: Filters::QueryParam.encode(tree) }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_filter")
  end

  it "returns recurring task status" do
    sign_in_as(admin)
    recurring_job = solid_queue_job(class_name: "PollAllInputSourcesJob", queue_name: "polling", finished_at: Time.current)
    SolidQueue::RecurringTask.create!(
      key: "poll_repositories",
      class_name: "PollAllInputSourcesJob",
      schedule: "*/5 * * * *",
      static: true,
      created_at: 1.day.ago,
      updated_at: 1.day.ago
    )
    SolidQueue::RecurringExecution.create!(
      task_key: "poll_repositories",
      job: recurring_job,
      run_at: 10.minutes.ago,
      created_at: 10.minutes.ago
    )

    get "/api/v1/app/admin/queue/recurring"

    expect(response).to have_http_status(:ok)
    expect(parse_body["tasks"].first).to include(
      "key" => "poll_repositories",
      "class_name" => "PollAllInputSourcesJob",
      "schedule" => "*/5 * * * *"
    )
    expect(parse_body["tasks"].first["last_run_at"]).to be_present
    expect(parse_body["tasks"].first["last_finished_at"]).to be_present
  end

  it "returns worker and process inventory" do
    sign_in_as(admin)
    solid_queue_process(hostname: "worker-a", pid: 101, metadata: { "queues" => "runs", "thread_pool_size" => 2 })
    solid_queue_process(hostname: "worker-old", pid: 102, last_heartbeat_at: 3.minutes.ago, metadata: { "queues" => "runs" })
    solid_queue_process(kind: "Dispatcher", hostname: "dispatcher-a", pid: 202, metadata: { "capabilities" => { "os" => [ "linux" ] } })
    InstanceVersion.create!(hostname: "worker-a", role: "worker", version: "abc123",
                            started_at: 5.minutes.ago, last_heartbeat_at: 10.seconds.ago,
                            capabilities: { "os" => [ "linux" ] },
                            capability_diagnostics: { "docker" => true })
    InstanceVersion.create!(hostname: "worker-old", role: "worker", version: "abc123",
                            started_at: 10.minutes.ago, last_heartbeat_at: 3.minutes.ago)
    WorkerHostHealthSample.create!(hostname: "worker-a", role: "worker", version: "abc123",
                                   worker_storage_key: "storage-a",
                                   observed_at: 1.minute.ago,
                                   cpu_used_percent: 20,
                                   load_1m: 1.5,
                                   memory_used_percent: 40,
                                   memory_available_bytes: 4.gigabytes,
                                   memory_total_bytes: 8.gigabytes,
                                   data_root_used_percent: 50,
                                   data_root_available_bytes: 10.gigabytes,
                                   data_root_total_bytes: 20.gigabytes,
                                   cpu_pressure_some: 3,
                                   io_pressure_some: 4)
    MacosWorkerDrain.create!(worker_storage_key: "storage-a", hostname: "worker-a", state: "draining", drain_started_at: Time.current, desired_git_sha: "newsha")
    WorkerHostHealthSample.create!(hostname: "worker-a", role: "worker", version: "abc123",
                                   observed_at: 12.hours.ago,
                                   cpu_used_percent: 99,
                                   memory_used_percent: 99,
                                   data_root_used_percent: 99)
    WorkerHostHealthSample.create!(hostname: "worker-old", role: "worker", version: "abc123",
                                   observed_at: 30.minutes.ago,
                                   cpu_used_percent: 35)

    get "/api/v1/app/admin/queue/workers", params: { include: "capability_diagnostics" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["workers"].map { |worker| worker["hostname"] }).to eq([ "worker-a" ])
    expect(body["workers"].first).to include(
      "hostname" => "worker-a",
      "pid" => 101,
      "queues" => [ "runs" ],
      "threads" => 2,
      "stale" => false,
      "status" => "current",
      "capabilities" => { "os" => [ "linux" ] },
      "capability_diagnostics" => { "docker" => true },
      "macos_worker_drain" => include("state" => "draining", "desired_git_sha" => "newsha")
    )
    expect(body["all_processes"].map { |process| process["kind"] }).to eq([ "Dispatcher" ])
    expect(body["all_processes"].find { |process| process["kind"] == "Dispatcher" }).to include(
      "status" => "current"
    )
    expect(body.fetch("worker_health")).not_to have_key("current")
    historical = body.dig("worker_health", "hosts").find { |host| host["hostname"] == "worker-old" }
    expect(historical).to include(
      "status" => "historical",
      "current" => nil
    )
    expect(historical.dig("windows", "1h")).to include("sample_count" => 1)
    expect(Time.iso8601(body.dig("worker_health", "range", "since"))).to be > 3.hours.ago
    current_host = body.dig("worker_health", "hosts").find { |host| host["hostname"] == "worker-a" }
    expect(current_host["recent_samples"].length).to eq(1)
    expect(current_host.dig("recent_samples", 0)).to include(
      "cpu_used_percent" => 20,
      "load_1m" => 1.5,
      "memory_available_bytes" => 4.gigabytes,
      "data_root_available_bytes" => 10.gigabytes,
      "cpu_pressure_some" => 3,
      "io_pressure_some" => 4
    )
    expect(current_host.dig("windows", "6h")).to include(
      "sample_count" => 1,
      "cpu_used_percent" => include("max" => 20.0),
      "io_pressure_some" => include("max" => 4.0)
    )
  end

  it "reports each worker's published admission capacity, including an undetectable CPU fallback" do
    sign_in_as(admin)
    solid_queue_process(hostname: "worker-quota", pid: 301, metadata: { "queues" => "runs" })
    solid_queue_process(hostname: "worker-fallback", pid: 302, metadata: { "queues" => "runs" })
    solid_queue_process(hostname: "worker-silent", pid: 303, metadata: { "queues" => "runs" })
    quota = { "effective_cpu_count" => 8, "cpu_source" => "cgroup_v2_quota", "cpu_fallback_in_effect" => false,
              "host_compute_capacity" => 6, "agentic_runs_per_host" => 3 }
    fallback = { "effective_cpu_count" => 4, "cpu_source" => "undetectable_fallback", "cpu_fallback_in_effect" => true,
                 "host_compute_capacity" => 3, "agentic_runs_per_host" => 1 }
    InstanceVersion.create!(hostname: "worker-quota", role: "worker", version: "abc123", started_at: 5.minutes.ago,
                            last_heartbeat_at: 10.seconds.ago, capability_diagnostics: { "admission_capacity" => quota })
    InstanceVersion.create!(hostname: "worker-fallback", role: "worker", version: "abc123", started_at: 5.minutes.ago,
                            last_heartbeat_at: 10.seconds.ago, capability_diagnostics: { "admission_capacity" => fallback })
    InstanceVersion.create!(hostname: "worker-silent", role: "worker", version: "abc123", started_at: 5.minutes.ago,
                            last_heartbeat_at: 10.seconds.ago)

    get "/api/v1/app/admin/queue/workers", params: { include: "capability_diagnostics" }

    workers = parse_body["workers"].index_by { |worker| worker["hostname"] }
    expect(workers.fetch("worker-quota")["admission_capacity"]).to eq(quota)
    expect(workers.fetch("worker-fallback")["admission_capacity"]).to include("cpu_fallback_in_effect" => true)
    expect(workers.fetch("worker-silent")["admission_capacity"]).to be_nil
  end

  it "shows process capabilities from fresh worker health samples when metadata and instance records omit them" do
    sign_in_as(admin)
    solid_queue_process(hostname: "mac-mini-a", pid: 101, metadata: { "queues" => "runs-macos-arm64" })
    WorkerHostHealthSample.create!(
      hostname: "mac-mini-a",
      role: "worker",
      version: "abc123",
      worker_storage_key: "storage-mac-old",
      observed_at: 10.minutes.ago,
      cpu_used_percent: 80,
      capabilities: { "os" => [ "linux" ] },
      capability_diagnostics: { "docker" => true }
    )
    WorkerHostHealthSample.create!(
      hostname: "mac-mini-a",
      role: "worker",
      version: "abc123",
      worker_storage_key: "storage-mac",
      observed_at: Time.current,
      cpu_used_percent: 20,
      capabilities: { "os" => [ "macos" ], "arch" => [ "arm64" ] },
      capability_diagnostics: { "xcode" => true }
    )

    get "/api/v1/app/admin/queue/workers", params: { include: "capability_diagnostics" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["workers"].first).to include(
      "hostname" => "mac-mini-a",
      "capabilities" => { "os" => [ "macos" ], "arch" => [ "arm64" ] },
      "capability_diagnostics" => { "xcode" => true }
    )
  end

  it "passes explicit worker health time ranges through the workers payload" do
    sign_in_as(admin)
    travel_to Time.zone.parse("2026-07-31 12:30:30 UTC") do
      InstanceVersion.create!(hostname: "worker-a", role: "worker", version: "abc123",
                              started_at: 5.minutes.ago, last_heartbeat_at: 10.seconds.ago)
      WorkerHostHealthSample.create!(hostname: "worker-a", role: "worker", version: "abc123",
                                     observed_at: Time.zone.parse("2026-07-31 09:30:00 UTC"),
                                     cpu_used_percent: 15)
      WorkerHostHealthSample.create!(hostname: "worker-a", role: "worker", version: "abc123",
                                     observed_at: Time.zone.parse("2026-07-31 10:30:00 UTC"),
                                     cpu_used_percent: 25,
                                     raw_metrics: { "large" => "payload" })

      get "/api/v1/app/admin/queue/workers",
          params: {
            since: "2026-07-31T10:00:00Z",
            until: "2026-07-31T11:00:00Z",
            minute_bucket_window_minutes: 60
          }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body.dig("worker_health", "range")).to include(
        "since" => "2026-07-31T10:00:00Z",
        "until" => "2026-07-31T11:00:00Z"
      )
      expect(body.dig("worker_health", "minute_bucket", "window_minutes")).to eq(60)
      expect(body.dig("worker_health", "hosts", 0, "recent_samples").map { |sample| sample["cpu_used_percent"] }).to eq([ 25.0 ])
      expect(body.dig("worker_health", "hosts", 0, "recent_samples", 0)).not_to have_key("raw_metrics")
    end
  end

  it "always runs the unified reconciler inline with repairs" do
    sign_in_as(admin)
    run = Factories.job(user: admin).initial_run
    run.update!(state: "running", started_at: 10.minutes.ago, last_heartbeat_at: 10.minutes.ago)

    post "/api/v1/app/admin/queue/reap_stale_runs"

    expect(response).to have_http_status(:ok)
    Observability::EventSink.flush!(kinds: [ :work_engine_reconciler_activity ])
    activity = WorkEngineReconcilerActivityEvent.where(source: "Api::V1::App::Admin::QueueController")
    expect(activity.where(event_type: "repair_executed", run_id: run.id)).to exist
    summary = activity.find_by!(event_type: "run_finished").details
    expect(summary).to include("execute_repairs" => true, "issues_count" => be_positive, "repair_executions_count" => be_positive)
    expect(parse_body).to include(
      "ok" => true,
      "message" => be_present,
      "issues_count" => summary.fetch("issues_count"),
      "repairs_count" => summary.fetch("repair_executions_count")
    )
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

  def solid_queue_process(kind: "Worker", hostname:, pid:, metadata: {}, last_heartbeat_at: Time.current)
    SolidQueue::Process.create!(
      kind: kind,
      name: "#{kind.downcase}-#{pid}",
      hostname: hostname,
      pid: pid,
      last_heartbeat_at: last_heartbeat_at,
      created_at: Time.current,
      metadata: metadata
    )
  end

  def capture_sql
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      queries << payload[:sql] unless payload[:name].to_s.match?(/\ASCHEMA|TRANSACTION\z/)
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  RSpec::Matchers.define :include_failed_execution_job_id_in_query do
    match do |queries|
      queries.any? do |sql|
        normalized = sql.squish.downcase
        normalized.match?(/\bfrom ["\x60]?solid_queue_failed_executions\b/) &&
          normalized.match?(/\bjob_id\b.*\bin\s*\(\s*(?:\?|\d|'|")/)
      end
    end
  end

  def grouped_queue_count_query?(sql)
    normalized = sql.squish.downcase
    normalized.include?("count") &&
      normalized.include?("solid_queue_jobs") &&
      normalized.include?("queue_name") &&
      normalized.include?("group by")
  end

  def per_folder_queue_count_query?(sql)
    normalized = sql.squish.downcase
    normalized.include?("count") &&
      normalized.include?("solid_queue_jobs") &&
      normalized.match?(/\bqueue_name\b["\x60]?\s*=\s*(?:\?|['"])/) &&
      !normalized.include?("group by")
  end
end
