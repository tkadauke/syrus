require "rails_helper"

RSpec.describe PerformanceLogging do
  describe ".recent_slow_sql" do
    it "filters the recent event stream and applies the requested limit" do
      [
        { "event" => described_class::SLOW_REQUEST_EVENT, "occurred_at" => "2026-11-28T10:02:00Z" },
        { "event" => described_class::SLOW_SQL_EVENT, "sql" => "SELECT 1", "occurred_at" => "2026-11-28T10:01:00Z" },
        { "event" => described_class::SLOW_SQL_EVENT, "sql" => "SELECT 2", "occurred_at" => "2026-11-28T10:00:00Z" }
      ].reverse_each { |event| described_class::Store.append(event) }

      expect(described_class.recent_slow_sql(limit: 1)).to contain_exactly(
        include("event" => described_class::SLOW_SQL_EVENT, "sql" => "SELECT 1")
      )
    end
  end

  let(:cache_store) { ActiveSupport::Cache::MemoryStore.new }

  before do
    allow(Rails).to receive(:cache).and_return(cache_store)
    allow(Rails.logger).to receive(:info)
    allow(SyrusVersion).to receive(:current).and_return("sha-current")
    Feature.where(slug: "performance_logging").delete_all
    Current.reset
    described_class::Store.clear!
  end

  after do
    described_class::Store.clear!
    Current.reset
  end

  it "stays disabled unless the feature gate is enabled" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: false)
    Current.reset

    described_class.record_sql({ name: "Job Load", sql: "SELECT * FROM jobs" }, 500)

    expect(described_class::Store.recent).to be_empty
    expect(Rails.logger).not_to have_received(:info)
  end

  it "leaves a statement unread once the request knows logging is off" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: false)
    Current.reset
    expect(described_class.enabled?).to be(false)
    unreadable = Object.new.tap { |sql| def sql.to_s = raise("record_sql read a statement it could not log") }

    expect { described_class.record_sql({ name: "Job Load", sql: unreadable }, 500) }.not_to raise_error
    expect(described_class::Store.recent).to be_empty
  end

  it "records slow SQL events to logs and the recent-event buffer" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_sql_threshold_ms).and_return(1.0)

    described_class.with_request_context(request_id: "req-123", method: "GET", path: "/jobs", user_id: 7, admin: true) do
      described_class.record_sql(
        { name: "Job Load", sql: "SELECT *\nFROM jobs\nWHERE title = 'é' AND id = 42" },
        5.25
      )
    end

    event = described_class::Store.recent.first
    expect(event).to include(
      "event" => "syrus.performance.slow_sql",
      "app_revision" => "sha-current",
      "request_id" => "req-123",
      "path" => "/jobs",
      "user_id" => 7,
      "admin" => true,
      "duration_ms" => 5.3,
      "name" => "Job Load",
      "sql" => "SELECT * FROM jobs WHERE title = 'é' AND id = 42",
      "fingerprint" => "SELECT * FROM jobs WHERE title = ? AND id = ?"
    )
    expect(event["sql"].encoding).to eq(Encoding::UTF_8)
    expect(Rails.logger).to have_received(:info).with(/syrus\.performance\.slow_sql/)
  end

  it "does not record observability table writes as slow SQL" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_sql_threshold_ms).and_return(1.0)

    described_class.record_sql(
      {
        name: "PerformanceLogEvent Bulk Insert",
        sql: "INSERT INTO `performance_log_events` (`occurred_at`, `event_name`) VALUES ('2026-08-16', 'slow')"
      },
      5_000.0
    )

    expect(described_class::Store.recent).to be_empty
    expect(Rails.logger).not_to have_received(:info)
  end

  it "does not record operational log FTS maintenance as slow SQL" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_sql_threshold_ms).and_return(1.0)

    described_class.record_sql(
      {
        name: "OperationalLogIndex Delete Many",
        sql: "DELETE FROM operational_log_fts WHERE operational_log_event_id IN (1, 2, 3)"
      },
      750.0
    )

    expect(described_class::Store.recent).to be_empty
    expect(Rails.logger).not_to have_received(:info)
  end

  it "records slow request events with SQL counters and top SQL fingerprints" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_request_threshold_ms).and_return(1.0)
    allow(described_class).to receive(:slow_sql_threshold_ms).and_return(1_000.0)

    described_class.with_request_context(request_id: "req-abc", path: "/dashboard/jobs?view=list", user_id: 9) do
      described_class.record_sql({ name: "Job Load", sql: "SELECT * FROM jobs WHERE id = 1" }, 20.0)
      described_class.record_sql({ name: "Job Load", sql: "SELECT * FROM jobs WHERE id = 2" }, 22.25)
      described_class.record_sql({ name: "Run Count", sql: "SELECT COUNT(*) FROM runs" }, 8.0)
    end

    described_class.record_request(
      {
        request_id: "req-abc",
        method: "GET",
        path: "/dashboard/jobs?view=list",
        controller: "Api::V1::App::DashboardController",
        action: "show",
        format: "json",
        status: 200,
        view_runtime: 1.2,
        db_runtime: 42.25
      },
      1_500.25
    )

    event = described_class::Store.recent.first
    expect(event).to include(
      "event" => "syrus.performance.slow_request",
      "request_id" => "req-abc",
      "duration_ms" => 1_500.3,
      "path" => "/dashboard/jobs?view=list",
      "trigger_reasons" => [ "duration" ],
      "sql_count" => 3,
      "sql_duration_ms" => 50.3,
      "slow_sql_count" => 0
    )
    expect(event["top_sql_fingerprints"].first).to include(
      "fingerprint" => "SELECT * FROM jobs WHERE id = ?",
      "count" => 2,
      "total_duration_ms" => 42.3,
      "max_duration_ms" => 22.3
    )
  end

  it "records SQL-heavy requests even when the request is below the slow duration threshold" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_request_threshold_ms).and_return(1_000.0)
    allow(described_class).to receive(:request_sql_count_threshold).and_return(2)
    allow(described_class).to receive(:request_sql_duration_threshold_ms).and_return(25.0)
    allow(described_class).to receive(:slow_sql_threshold_ms).and_return(1_000.0)

    described_class.with_request_context(request_id: "req-sql-heavy", path: "/api/v1/app/dashboard") do
      described_class.record_sql({ name: "Job Load", sql: "SELECT * FROM jobs WHERE id = 1" }, 20.0)
      described_class.record_sql({ name: "Run Load", sql: "SELECT * FROM runs WHERE id = 2" }, 10.0)
    end

    described_class.record_request(
      {
        request_id: "req-sql-heavy",
        method: "GET",
        path: "/api/v1/app/dashboard",
        controller: "Api::V1::App::DashboardController",
        action: "show",
        format: "json",
        status: 200
      },
      120.0
    )

    event = described_class::Store.recent.first
    expect(event).to include(
      "event" => "syrus.performance.slow_request",
      "request_id" => "req-sql-heavy",
      "duration_ms" => 120.0,
      "trigger_reasons" => [ "sql_count", "sql_duration" ],
      "sql_count" => 2,
      "sql_duration_ms" => 30.0
    )
  end

  it "records slow ActiveJob events with isolated SQL counters and sanitized job context" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_job_threshold_ms).and_return(0.0)
    allow(described_class).to receive(:slow_sql_threshold_ms).and_return(1_000.0)

    job_class = Class.new(ApplicationJob) do
      queue_as :polling

      def perform(*)
        PerformanceLogging.record_sql({ name: "Job Load", sql: "SELECT * FROM jobs WHERE state = 'open'" }, 25.0)
      end
    end
    stub_const("SlowPerformanceJob", job_class)

    SlowPerformanceJob.perform_now("raw arguments are not logged")

    event = described_class::Store.recent.find { |row| row["event"] == "syrus.performance.slow_job" }
    expect(event).to include(
      "event" => "syrus.performance.slow_job",
      "job_class" => "SlowPerformanceJob",
      "queue_name" => "polling",
      "trigger_reasons" => [ "duration" ],
      "sql_count" => 1,
      "sql_duration_ms" => 25.0,
      "slow_sql_count" => 0,
      "arguments_count" => 1
    )
    expect(event["active_job_id"]).to be_present
    expect(event.to_s).not_to include("raw arguments are not logged")
    expect(event["top_sql_fingerprints"].first).to include(
      "fingerprint" => "SELECT * FROM jobs WHERE state = ?",
      "total_duration_ms" => 25.0
    )
    expect(Current.performance_request_context).to be_nil
    expect(Current.performance_sql_count).to be_nil
  end

  it "adds run, workflow, job, and repository context for RunJob events" do
    run = Factories.run
    context = described_class.job_context(RunJob.new(run.id))

    expect(context).to include(
      job_class: "RunJob",
      run_id: run.id,
      workflow_id: run.workflow.id,
      job_id: run.job.id,
      repository_id: run.job.repository_id,
      arguments_count: 1
    )
  end

  it "records SQL-heavy ActiveJob events even below the job duration threshold" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_job_threshold_ms).and_return(1_000.0)
    allow(described_class).to receive(:request_sql_count_threshold).and_return(2)
    allow(described_class).to receive(:request_sql_duration_threshold_ms).and_return(25.0)
    allow(described_class).to receive(:slow_sql_threshold_ms).and_return(1_000.0)

    job_class = Class.new(ApplicationJob) do
      def perform
        PerformanceLogging.record_sql({ name: "Job Load", sql: "SELECT * FROM jobs WHERE id = 1" }, 15.0)
        PerformanceLogging.record_sql({ name: "Run Load", sql: "SELECT * FROM runs WHERE id = 2" }, 12.0)
      end
    end
    stub_const("SqlHeavyPerformanceJob", job_class)

    SqlHeavyPerformanceJob.perform_now

    event = described_class::Store.recent.find { |row| row["event"] == "syrus.performance.slow_job" }
    expect(event).to include(
      "job_class" => "SqlHeavyPerformanceJob",
      "trigger_reasons" => [ "sql_count", "sql_duration" ],
      "sql_count" => 2,
      "sql_duration_ms" => 27.0
    )
  end

  it "does not record the performance diagnostics endpoint as a slow request" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_request_threshold_ms).and_return(1.0)

    described_class.record_request(
      {
        method: "GET",
        path: "/api/v1/app/admin/performance?revision_scope=all",
        controller: "Api::V1::App::Admin::PerformanceController",
        action: "show",
        format: "json",
        status: 200
      },
      1_500.0
    )

    expect(described_class::Store.recent).to be_empty
  end

  it "does not record the performance diagnostics SPA page as a slow request" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_request_threshold_ms).and_return(1.0)

    described_class.record_request(
      {
        method: "GET",
        path: "/admin/performance",
        controller: "SpaController",
        action: "show",
        format: "html",
        status: 200
      },
      1_500.0
    )

    expect(described_class::Store.recent).to be_empty
  end

  it "suppresses slow phase events from memory and persisted sinks" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_phase_threshold_ms).and_return(0.0)

    described_class.suppress do
      described_class.phase("diagnostics.provider_availability") { "done" }
    end
    described_class::Store.flush!

    expect(described_class::Store.recent).to be_empty
    expect(PerformanceLogEvent.count).to eq(0)
    expect(Rails.logger).not_to have_received(:info)
  end

  it "does not emit directly while suppressed" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset

    described_class.suppress do
      described_class.emit(
        described_class.base_event(described_class::SLOW_PHASE_EVENT).merge(
          "phase" => "diagnostics.provider_availability",
          "duration_ms" => 1_000.0
        )
      )
    end
    described_class::Store.flush!

    expect(described_class::Store.recent).to be_empty
    expect(PerformanceLogEvent.count).to eq(0)
    expect(Rails.logger).not_to have_received(:info)
  end

  it "records slow phase events with safe metadata" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_phase_threshold_ms).and_return(0.0)

    described_class.with_request_context(request_id: "req-phase", path: "/dashboard") do
      described_class.phase("dashboard_payload", subject: "job", view: "list") do
        described_class.record_sql({ name: "Job Load", sql: "SELECT * FROM jobs WHERE state = 'open'" }, 12.0)
        "done"
      end
    end

    event = described_class::Store.recent.first
    expect(event).to include(
      "event" => "syrus.performance.slow_phase",
      "request_id" => "req-phase",
      "path" => "/dashboard",
      "phase" => "dashboard_payload",
      "metadata" => { "subject" => "job", "view" => "list" },
      "sql_count" => 1,
      "sql_duration_ms" => 12.0,
      "slow_sql_count" => 0
    )
    expect(event["top_sql_fingerprints"].first).to include(
      "fingerprint" => "SELECT * FROM jobs WHERE state = ?",
      "sample_sql" => "SELECT * FROM jobs WHERE state = 'open'",
      "name" => "Job Load",
      "count" => 1,
      "total_duration_ms" => 12.0
    )
  end

  it "records metadata added inside a slow phase block" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_phase_threshold_ms).and_return(0.0)
    allow(WorkerHostHealthSampler).to receive(:io_pressure_snapshot).and_return(
      io_pressure_some: 3.5
    )

    metadata = { capture_host_pressure: true, count: 0 }
    described_class.phase("chat_workspace.sweep", metadata) do
      metadata[:count] = 4
      metadata[:bytes_freed] = 2048
    end

    event = described_class::Store.recent.first
    expect(event).to include(
      "phase" => "chat_workspace.sweep",
      "metadata" => {
        "count" => "4",
        "bytes_freed" => "2048",
        "io_pressure_some" => "3.5"
      }
    )
    expect(event.fetch("metadata")).not_to have_key("capture_host_pressure")
  end

  it "records nested phase SQL as parent total and child self" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_phase_threshold_ms).and_return(0.0)
    allow(described_class).to receive(:slow_sql_threshold_ms).and_return(1.0)

    described_class.with_request_context(request_id: "req-nested", path: "/admin/performance") do
      described_class.phase("admin_payload") do
        described_class.phase("admin_payload.sql_summary") do
          described_class.record_sql({ name: "Job Load", sql: "SELECT * FROM jobs WHERE state = 'open'" }, 12.0)
        end
      end
    end

    events = described_class::Store.recent.select { |event| event["event"] == "syrus.performance.slow_phase" }
    parent = events.find { |event| event["phase"] == "admin_payload" }
    child = events.find { |event| event["phase"] == "admin_payload.sql_summary" }

    expect(parent).to include(
      "sql_count" => 1,
      "sql_duration_ms" => 12.0,
      "slow_sql_count" => 1,
      "self_sql_count" => 0,
      "self_sql_duration_ms" => 0.0,
      "self_slow_sql_count" => 0
    )
    expect(child).to include(
      "sql_count" => 1,
      "sql_duration_ms" => 12.0,
      "slow_sql_count" => 1,
      "self_sql_count" => 1,
      "self_sql_duration_ms" => 12.0,
      "self_slow_sql_count" => 1
    )
    expect(parent["top_sql_fingerprints"]).to eq([])
    expect(parent["self_top_sql_fingerprints"]).to eq([])
    expect(child["top_sql_fingerprints"].first).to include(
      "fingerprint" => "SELECT * FROM jobs WHERE state = ?",
      "count" => 1,
      "total_duration_ms" => 12.0
    )
    expect(child["self_top_sql_fingerprints"]).to eq(child["top_sql_fingerprints"])
    slow_sql = described_class::Store.recent.find { |event| event["event"] == "syrus.performance.slow_sql" }
    expect(slow_sql).to include(
      "phase" => "admin_payload.sql_summary",
      "fingerprint" => "SELECT * FROM jobs WHERE state = ?"
    )
  end

  it "bounds and redacts SQL summaries for protected phase families" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    stub_const("PerformanceLogging::TOP_SQL_FINGERPRINT_LIMIT", 2)
    stub_const("PerformanceLogging::MAX_SQL_FINGERPRINTS_PER_REQUEST", 3)
    allow(described_class).to receive(:slow_phase_threshold_ms).and_return(0.0)
    allow(described_class).to receive(:slow_sql_threshold_ms).and_return(0.0)

    described_class.with_request_context(request_id: "req-actions", path: "/jobs/42") do
      described_class.phase("job_detail.actions.retry_restart", capture_sql_samples: false) do
        3.times do |id|
          described_class.record_sql(
            { name: "Run Load", sql: "SELECT * FROM runs WHERE token = 'credential-#{id}'" },
            2.0
          )
        end
        described_class.record_sql({ name: "Workflow Load", sql: "SELECT * FROM workflows WHERE id = 9" }, 4.0)
        described_class.record_sql({ name: "Step Load", sql: "SELECT * FROM steps WHERE id = 8" }, 3.0)
        described_class.record_sql({ name: "Job Load", sql: "SELECT * FROM jobs WHERE id = 7" }, 100.0)
      end
    end

    events = described_class::Store.recent
    phase = events.find { |event| event["phase"] == "job_detail.actions.retry_restart" && event["event"] == described_class::SLOW_PHASE_EVENT }
    fingerprints = phase.fetch("self_top_sql_fingerprints")

    expect(fingerprints.size).to eq(2)
    expect(fingerprints.first).to include(
      "fingerprint" => "SELECT * FROM runs WHERE token = ?",
      "query_family" => "Run Load",
      "count" => 3,
      "duplicate_count" => 2,
      "total_duration_ms" => 6.0
    )
    expect(events.to_json).not_to include("credential-", "sample_sql", '"sql"')
    expect(events.select { |event| event["event"] == described_class::SLOW_SQL_EVENT }).not_to be_empty
  end

  it "attaches host IO pressure metadata to a slow phase when capture_host_pressure is requested" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_phase_threshold_ms).and_return(0.0)
    allow(WorkerHostHealthSampler).to receive(:io_pressure_snapshot).and_return(
      io_pressure_some: 12.5, data_root_used_percent: 88
    )

    described_class.phase("chat_startup.workspace_ensure", chat_session_id: 42, capture_host_pressure: true) { "done" }

    event = described_class::Store.recent.first
    expect(event).to include(
      "phase" => "chat_startup.workspace_ensure",
      "metadata" => {
        "chat_session_id" => "42",
        "io_pressure_some" => "12.5",
        "data_root_used_percent" => "88"
      }
    )
  end

  it "does not read host pressure for a fast phase even when capture_host_pressure is requested" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_phase_threshold_ms).and_return(60_000.0)
    allow(WorkerHostHealthSampler).to receive(:io_pressure_snapshot)

    described_class.phase("chat_startup.workspace_ensure", capture_host_pressure: true) { "done" }

    expect(described_class::Store.recent).to be_empty
    expect(WorkerHostHealthSampler).not_to have_received(:io_pressure_snapshot)
  end

  it "does not read host pressure when capture_host_pressure is not requested" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    allow(described_class).to receive(:slow_phase_threshold_ms).and_return(0.0)
    allow(WorkerHostHealthSampler).to receive(:io_pressure_snapshot)

    described_class.phase("chat_startup.workspace_ensure") { "done" }

    expect(described_class::Store.recent).not_to be_empty
    expect(WorkerHostHealthSampler).not_to have_received(:io_pressure_snapshot)
  end

  describe ".report_duration" do
    it "emits a slow phase event for a pre-measured duration past the threshold" do
      Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
      Current.reset
      allow(described_class).to receive(:slow_phase_threshold_ms).and_return(250.0)

      described_class.report_duration("chat_startup.process_spawn", 300.4, metadata: { kind: "agent" })

      event = described_class::Store.recent.first
      expect(event).to include(
        "event" => "syrus.performance.slow_phase",
        "phase" => "chat_startup.process_spawn",
        "duration_ms" => 300.4,
        "metadata" => { "kind" => "agent" }
      )
    end

    it "does not emit for a duration under the threshold" do
      Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
      Current.reset
      allow(described_class).to receive(:slow_phase_threshold_ms).and_return(250.0)

      described_class.report_duration("chat_startup.process_spawn", 10.0)

      expect(described_class::Store.recent).to be_empty
    end

    it "does not emit when performance logging is disabled" do
      Feature.where(slug: "performance_logging").delete_all
      Current.reset

      described_class.report_duration("chat_startup.process_spawn", 1_000.0)

      expect(described_class::Store.recent).to be_empty
    end

    it "attaches host IO pressure metadata when capture_host_pressure is requested" do
      Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
      Current.reset
      allow(described_class).to receive(:slow_phase_threshold_ms).and_return(250.0)
      allow(WorkerHostHealthSampler).to receive(:io_pressure_snapshot).and_return(io_pressure_full: 5.0)

      described_class.report_duration("chat_startup.process_spawn", 300.0, capture_host_pressure: true)

      event = described_class::Store.recent.first
      expect(event["metadata"]).to eq("io_pressure_full" => "5.0")
    end
  end

  it "records browser trace spans" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset

    described_class.record_browser_trace(
      trace_id: "trace-dashboard",
      name: "dashboard.route",
      path: "/dashboard/jobs",
      duration_ms: 350.0,
      visibility_state: "visible",
      spans: [
        { name: "api.dashboard.rows", duration_ms: 120.25, started_at_ms: 10.0 },
        { name: "frontend.after_api", duration_ms: 229.75, metadata: { api_request_count: 1 } }
      ]
    )

    event = described_class::Store.recent.first
    expect(event).to include(
      "event" => "syrus.performance.browser_trace",
      "trace_id" => "trace-dashboard",
      "name" => "dashboard.route"
    )
    expect(event["spans"]).to eq([
      { "name" => "api.dashboard.rows", "duration_ms" => 120.3, "started_at_ms" => 10.0 },
      { "name" => "frontend.after_api", "duration_ms" => 229.8, "metadata" => { "api_request_count" => "1" } }
    ])
  end

  it "records optional parent/interaction correlation ids on browser traces" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset

    described_class.record_browser_trace(
      trace_id: "trace-marker",
      parent_id: "trace-parent",
      interaction_id: "interaction-42",
      name: "diff_review.viewport_render",
      path: "/jobs/4348?tab=review",
      duration_ms: 18.5,
      visibility_state: "visible"
    )

    event = described_class::Store.recent.first
    expect(event).to include(
      "trace_id" => "trace-marker",
      "parent_id" => "trace-parent",
      "interaction_id" => "interaction-42"
    )
  end

  it "allowlists input telemetry metadata at the ingestion boundary" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset

    described_class.record_browser_trace(
      trace_id: "input-1",
      name: "browser.input_latency",
      path: "/jobs/1",
      duration_ms: 80,
      metadata: {
        screen: "/jobs/:id",
        interaction_kind: "pointer",
        input_delay_ms: 10,
        processing_duration_ms: 30,
        presentation_delay_ms: 40,
        target: "button#secret",
        text: "user-entered content",
        selector: "[data-testid=secret]"
      }
    )

    metadata = described_class::Store.recent.first.fetch("metadata")
    expect(metadata).to include(
      "screen" => "/jobs/:id",
      "interaction_kind" => "pointer",
      "input_delay_ms" => "10",
      "processing_duration_ms" => "30",
      "presentation_delay_ms" => "40"
    )
    expect(metadata).not_to include("target", "text", "selector")
  end

  it "retains bounded structured SPA startup timing metadata" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    resources = 45.times.map do |index|
      {
        path: "/assets/chunk-#{index}.js", request_start_ms: 1.24,
        response_end_ms: 3.46, transfer_size: index.zero? ? 0 : 100,
        cache_status: index.zero? ? "cached" : nil, protocol: "h2"
      }
    end

    described_class.record_browser_trace(
      trace_id: "startup-1-react_module_evaluated", name: "startup.react_module_evaluated",
      path: "/dashboard?startup_diagnostics=1", duration_ms: 20,
      metadata: { startup_timings: {
        navigation: { request_start_ms: 0, response_end_ms: 8.88, protocol: "h3" },
        resources: resources
      } }
    )

    timings = described_class::Store.recent.first.dig("metadata", "startup_timings")
    expect(timings.dig("navigation", "response_end_ms")).to eq(8.9)
    expect(timings["resources"]).to have_attributes(size: 40)
    expect(timings["resources"].first).to include(
      "path" => "/assets/chunk-0.js", "request_start_ms" => 1.2,
      "response_end_ms" => 3.5, "transfer_size" => 0, "cache_status" => "cached"
    )
  end

  it "omits parent/interaction ids when absent instead of storing blank strings" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset

    described_class.record_browser_trace(
      trace_id: "trace-no-correlation",
      name: "diff_review.files_menu_open",
      path: "/jobs/4348?tab=review",
      duration_ms: 5.0,
      visibility_state: "visible"
    )

    event = described_class::Store.recent.first
    expect(event).not_to have_key("parent_id")
    expect(event).not_to have_key("interaction_id")
  end

  it "does not flush the admin buffer to Rails.cache on every event" do
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Current.reset
    described_class::Store.clear!
    allow(described_class).to receive(:slow_phase_threshold_ms).and_return(0.0)
    allow(cache_store).to receive(:write).and_call_original

    3.times do |index|
      described_class.phase("phase-#{index}") { "done" }
    end

    expect(described_class::Store.recent.size).to eq(3)
    expect(cache_store).not_to have_received(:write)
  end

  it "clears persisted performance events from the readable store" do
    PerformanceLogEvent.create!(
      occurred_at: Time.current,
      event_name: described_class::SLOW_REQUEST_EVENT,
      app_revision: "sha-current",
      path: "/api/v1/app/jobs",
      payload: {}
    )

    described_class::Store.clear!

    expect(described_class::Store.recent).to be_empty
  end

  # Production pollers died with Regexp::TimeoutError raised out of
  # instrumentation (PollInputSourceJob, PollExternalOpenPrsJob): safe_string
  # collapsed whitespace across the *whole* value before truncating, so one
  # oversized SQL statement made the regexp engine walk megabytes and took
  # the surrounding job down with it.
  #
  describe ".safe_string" do
    it "does not scan beyond a bounded prefix of a huge value" do
      scan_limit = 600 * described_class::SAFE_STRING_SCAN_HEADROOM
      giant = "#{'a b ' * 1_000}#{' ' * scan_limit}TRAILING_MARKER"
      expect(giant.bytesize).to be > scan_limit

      result = described_class.safe_string(giant, 600)
      expect(result.bytesize).to be <= 600
      expect(result).not_to include("TRAILING_MARKER")
    end

    it "truncates a huge value to the caller's limit" do
      giant = "a b " * 5_000_000

      expect(described_class.safe_string(giant, 600).bytesize).to be <= 600
    end

    it "still collapses whitespace and trims ordinary values" do
      expect(described_class.safe_string("  SELECT\n\t*  FROM   jobs  ", 600)).to eq("SELECT * FROM jobs")
    end

    it "leaves values shorter than the limit untouched" do
      expect(described_class.safe_string("SELECT 1", 600)).to eq("SELECT 1")
    end

    it "collapses runs of whitespace that fit inside the scan window" do
      padded = "SELECT 1#{' ' * 1_000}FROM jobs"

      expect(described_class.safe_string(padded, 600)).to eq("SELECT 1 FROM jobs")
    end

    # The headroom trades a little fidelity for a hard bound: a value padded
    # with more whitespace than the scan window loses whatever follows it.
    # These are instrumentation samples, not data, so a truncated sample beats
    # an unbounded scan.
    it "drops content past the scan window when padding exceeds it" do
      padded = "SELECT 1#{' ' * 5_000}FROM jobs"

      expect(described_class.safe_string(padded, 600)).to eq("SELECT 1")
    end
  end

  describe ".fingerprint_sql" do
    it "fingerprints an oversized statement without scanning all of it" do
      scan_limit = 4_000 * described_class::SAFE_STRING_SCAN_HEADROOM
      giant = "SELECT * FROM jobs WHERE id IN (#{Array.new(20_000) { '1' }.join(', ')}) #{' ' * scan_limit}TRAILING_MARKER"
      expect(giant.bytesize).to be > scan_limit

      fingerprint = described_class.fingerprint_sql(giant)

      expect(fingerprint).to start_with("SELECT * FROM jobs WHERE id IN (?")
      expect(fingerprint.bytesize).to be <= 1_000
      expect(fingerprint).not_to include("TRAILING_MARKER")
    end
  end

  # Regression: on a CPU-starved worker the SQL fingerprint regexps exceeded
  # Ruby's global Regexp timeout. Regexp::TimeoutError escaped the SQL
  # notification subscriber and failed the RunJob it was measuring -- a
  # stacked job's auto_rebase died on "regexp match timeout".
  it "never raises out of SQL fingerprinting when a regexp times out" do
    previous = Regexp.timeout
    Regexp.timeout = 0.000_001
    sql = "SELECT * FROM solid_queue_processes WHERE metadata = '#{"x' '" * 900}"

    fingerprint = described_class.fingerprint_sql(sql)

    expect(fingerprint).to start_with("SELECT * FROM solid_queue_processes")
    expect(fingerprint.bytesize).to be <= 1_000
    expect(described_class.safe_string("  #{"a " * 3_000}", 600).bytesize).to be <= 600
  ensure
    Regexp.timeout = previous
  end
end
