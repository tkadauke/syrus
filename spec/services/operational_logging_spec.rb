require "rails_helper"

RSpec.describe OperationalLogging do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "tkadauke", name: "syrus") }

  before do
    Feature.where(slug: "operational_log_indexing").delete_all
    Feature.create!(slug: "operational_log_indexing", category: "Operations", name: "Operational log indexing", enabled: true)
    Feature.clear_enabled_cache!("operational_log_indexing")
    described_class.reset_instance_configuration_cache!
    Current.reset
    clear_enqueued_jobs
    Observability::EventSink.clear!(kind: :operational)
    allow(SyrusVersion).to receive(:current).and_return("sha-test")
    allow(SyrusVersion).to receive(:hostname).and_return("host-a")
  end

  after do
    Observability::EventSink.clear!(kind: :operational)
    described_class.reset_instance_configuration_cache!
    Current.reset
    clear_enqueued_jobs
  end

  it "returns true from inside a suppress block once the Current cache is warmed" do
    expect(described_class.enabled_for_instance?).to be(true)

    described_class.suppress do
      expect(described_class.enabled_for_instance?).to be(true)
    end
  end

  it "does not ingest or schedule indexing while disabled" do
    Feature.find_by!(slug: "operational_log_indexing").update!(enabled: false)
    Current.reset

    expect {
      described_class.ingest(level: "info", source: "spec", message: "hello")
    }.not_to change(OperationalLogEvent, :count)
    expect(enqueued_jobs.map { |job| job[:job] }).not_to include(IndexOperationalLogEventJob)
  end

  it "does not ingest when no Syrus repository or registered fork is active" do
    repository.update!(archived_at: Time.current)
    described_class.reset_instance_configuration_cache!
    Current.reset

    expect {
      described_class.ingest(level: "info", source: "spec", message: "hello")
    }.not_to change(OperationalLogEvent, :count)
  end

  it "sees a Syrus repository registered in this process at once, inside the cache TTL" do
    stub_const("OperationalLogging::INSTANCE_CONFIGURATION_CACHE_TTL", 1.minute)
    repository.update!(archived_at: Time.current)
    expect(described_class.configured_for_instance?).to be(false)

    repository.update!(archived_at: nil)

    expect(described_class.configured_for_instance?).to be(true)
  end

  it "keeps the cached registration answer across a repository write that cannot change it" do
    stub_const("OperationalLogging::INSTANCE_CONFIGURATION_CACHE_TTL", 1.minute)
    expect(described_class.configured_for_instance?).to be(true)
    repository_sql = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      repository_sql << payload[:sql] if payload[:sql].to_s.include?("FROM \"repositories\"")
    end

    repository.update!(auto_merge_enabled: !repository.auto_merge_enabled)
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      expect(described_class.configured_for_instance?).to be(true)
    end

    expect(repository_sql).to be_empty
  end

  it "caches the instance repository registration check briefly" do
    stub_const("OperationalLogging::INSTANCE_CONFIGURATION_CACHE_TTL", 1.minute)
    described_class.reset_instance_configuration_cache!
    expect(described_class.configured_for_instance?).to be(true)
    repository_sql = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      repository_sql << payload[:sql] if payload[:sql].to_s.match?(/FROM ["`]?repositories\b/i)
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      10.times { expect(described_class.configured_for_instance?).to be(true) }
    end

    expect(repository_sql).to be_empty, "warm registration checks should not query the database"
  end

  it "redacts secrets, truncates large payloads, and buffers for staged persistence" do
    event = nil

    expect {
      event = described_class.ingest(
        level: "warn",
        role: "worker",
        source: "spec",
        message: "token=abc123 " + ("x" * 5_000),
        context: {
          request_id: "req-1",
          api_key: "api_key=secret-value",
          extra: "y" * 10_000
        }
      )
    }.not_to change(OperationalLogEvent, :count)

    expect(event["message"]).to start_with("token=[REDACTED]")
    expect(event["message"].bytesize).to be <= described_class::MAX_MESSAGE_BYTES
    expect(event["context"].to_json.bytesize).to be <= described_class::MAX_CONTEXT_BYTES
    expect(event["context"].to_json).not_to include("secret-value")
    expect(enqueued_jobs.map { |job| job[:job] }).not_to include(IndexOperationalLogEventJob)

    expect {
      Observability::EventSink.flush!(kinds: [ :operational ])
    }.to change(OperationalLogEvent, :count).by(1)

    expect(enqueued_jobs.map { |job| job[:job] }).to include(IndexOperationalLogEventsJob)
  end

  it "redacts compound secret assignments in messages and context" do
    event = described_class.ingest(
      level: "warn",
      source: "spec",
      message: "SECRET_KEY_BASE=message-secret bin/rails server",
      context: { command: "AWS_SECRET_ACCESS_KEY=context-secret bin/deploy" }
    )

    expect(event["message"]).to eq("SECRET_KEY_BASE=[REDACTED] bin/rails server")
    expect(event.dig("context", "command")).to eq("AWS_SECRET_ACCESS_KEY=[REDACTED] bin/deploy")
  end

  it "redacts option-style secret assignments in messages and context" do
    event = described_class.ingest(
      level: "warn",
      source: "spec",
      message: "bin/deploy --token=message-secret",
      context: { command: "bin/deploy --api-key=context-secret" }
    )

    expect(event["message"]).to eq("bin/deploy --token=[REDACTED]")
    expect(event.dig("context", "command")).to eq("bin/deploy --api-key=[REDACTED]")
  end

  it "redacts context values whose keys match filtered Rails parameters" do
    event = described_class.ingest(
      level: "info",
      source: "spec",
      message: "worker credential audited",
      context: {
        worker_storage_key: "storage-secret",
        api_key: "api-secret",
        metadata: { refresh_token: "nested-secret" },
        hostname: "worker-a"
      }
    )

    expect(event["context"]).to eq(
      "worker_storage_key" => "[REDACTED]",
      "api_key" => "[REDACTED]",
      "metadata" => '{refresh_token: "[REDACTED]"}',
      "hostname" => "worker-a"
    )
    expect(event["context"].to_json).not_to include("storage-secret", "api-secret", "nested-secret")
  end

  it "deduplicates identical durable operational events before indexing" do
    prepare_search_tables
    occurred_at = Time.zone.parse("2026-09-01T09:30:24.245458Z")
    payload = {
      "occurred_at" => occurred_at.iso8601(6),
      "level" => "error",
      "role" => "worker",
      "hostname" => "syrus-worker-compute-7vmc5",
      "app_revision" => "9d7a60270",
      "pid" => 36,
      "source" => "active_job",
      "request_id" => "",
      "message" => "RunJob 1194966.5ms",
      "context" => {
        "active_job_id" => "51f3f39a-a254-4c15-b025-dc7bc105de46",
        "exception" => "Steps::Base::StepFailed",
        "exception_message" => "required graders failed: migration-baselines, rspec-ci",
        "job_class" => "RunJob",
        "queue_name" => "runs"
      }
    }
    rows = 2.times.map { OperationalLogEvent.from_event_hash(payload) }

    expect(rows.map { |row| row[:event_uid] }.uniq.size).to eq(1)

    expect {
      OperationalLogEvent.persist_observability_events!(rows, batch_size: 10)
    }.to change(OperationalLogEvent, :count).by(1)

    perform_enqueued_jobs(only: IndexOperationalLogEventsJob)

    expect(OperationalLogEvent.where(message: "RunJob 1194966.5ms").count).to eq(1)
    expect(indexed_event_ids).to eq([ OperationalLogEvent.sole.id ])
  end

  it "ingests request and active job notification payloads with structured identifiers" do
    run = Factories.job(repository: repository, user: user).initial_run
    Thread.current[:syrus_current_run] = run

    described_class.ingest_request(
      {
        request_id: "req-2",
        method: "GET",
        path: "/api/v1/app/jobs",
        controller: "Api::V1::App::JobsController",
        action: "index",
        status: 200
      },
      12.34
    )
    described_class.ingest_job({ job: RunJob.new }, 1_234.56)
    Observability::EventSink.flush!(kinds: [ :operational ])

    expect(OperationalLogEvent.pluck(:source)).to contain_exactly("action_controller", "active_job")
    expect(OperationalLogEvent.find_by(source: "action_controller")).to have_attributes(request_id: "req-2", role: "web")
    expect(OperationalLogEvent.find_by(source: "active_job")).to have_attributes(
      job_id: run.job_id,
      workflow_id: run.workflow_id,
      run_id: run.id,
      role: "worker"
    )
  ensure
    Thread.current[:syrus_current_run] = nil
  end

  it "does not ingest health probe requests" do
    %w[/up /readyz].each do |path|
      expect(
        described_class.ingest_request(
          {
            method: "GET",
            path: path,
            controller: "Rails::HealthController",
            action: "show",
            status: 200
          },
          0.3
        )
      ).to be_nil
    end

    Observability::EventSink.flush!(kinds: [ :operational ])

    expect(OperationalLogEvent.where(source: "action_controller")).to be_empty
  end

  it "retains failed health probe requests" do
    event = described_class.ingest_request(
      {
        method: "GET",
        path: "/readyz",
        controller: "ReadinessController",
        action: "show",
        status: 503
      },
      12.3
    )

    expect(event).to include("level" => "error", "message" => "GET /readyz 503 12.3ms")
  end

  it "includes job-specific diagnostic context without indexing arbitrary arguments" do
    task = MaintenanceTask.create!(
      definition_key: "spec",
      task_key: "spec:operational-log-context",
      state: "running",
      recurrence: "one_off",
      category: "cleanup",
      title: "Spec task",
      summary: "Exercises operational log context.",
      trigger_kind: "spec",
      trigger_key: "operational-log-context",
      required_role: "admin"
    )

    event = described_class.ingest_job({ job: MaintenanceTaskRunJob.new(task.id, "unindexed argument") }, 1_234.56)

    expect(event["context"]).to include("maintenance_task_id" => task.id.to_s)
    expect(event["context"].to_json).not_to include("unindexed argument")
  end

  it "downgrades expected action controller failures from error to info" do
    request = double("request", request_id: "req-relay", env: {
      "syrus.expected_action_controller_failure" => "coding_relay_unavailable"
    })

    event = described_class.ingest_request(
      {
        request: request,
        method: "GET",
        path: "/api/v1/app/chats/1/coding_files",
        controller: "Api::V1::App::ChatsController",
        action: "coding_files",
        status: 503
      },
      12.34
    )

    expect(event["level"]).to eq("info")
    expect(event["context"]).to include(
      "status" => "503",
      "expected_failure" => "coding_relay_unavailable"
    )
  end

  it "downgrades expected workflow step failures from error to info" do
    exception = Steps::Base::StepFailed.new("grader rspec failed (exit 1)")

    event = described_class.ingest_job(
      {
        job: RunJob.new,
        exception: [ "Steps::Base::StepFailed", exception.message ],
        exception_object: exception
      },
      1_234.56
    )

    expect(event["level"]).to eq("info")
    expect(event["context"]).to include(
      "expected_failure" => "Steps::Base::StepFailed",
      "exception" => "Steps::Base::StepFailed",
      "exception_message" => "grader rspec failed (exit 1)"
    )
  end

  it "keeps unexpected active job exceptions at error severity" do
    exception = ActiveRecord::ConnectionNotEstablished.new("Too many connections")

    event = described_class.ingest_job(
      {
        job: PollInputSourceJob.new,
        exception: [ exception.class.name, exception.message ],
        exception_object: exception
      },
      1_234.56
    )

    expect(event["level"]).to eq("error")
    expect(event["context"]).not_to have_key("expected_failure")
  end

  it "keeps notification subscription installation idempotent across repeated boot paths" do
    prepare_search_tables
    path = "/api/v1/app/jobs/operational-log-idempotency-spec"

    described_class.uninstall_notification_subscribers!
    begin
      2.times { described_class.install_notification_subscribers! }

      ActiveSupport::Notifications.instrument(
        "process_action.action_controller",
        request_id: "req-idempotent",
        method: "GET",
        path: path,
        controller: "Api::V1::App::JobsController",
        action: "show",
        status: 200
      ) { }
      Observability::EventSink.flush!(kinds: [ :operational ])
      perform_enqueued_jobs(only: IndexOperationalLogEventsJob)

      events = OperationalLogEvent.where(source: "action_controller", request_id: "req-idempotent")
      expect(events.count).to eq(1)
      expect(events.first.message).to start_with("GET #{path} 200")
      expect(indexed_event_ids).to eq([ events.first.id ])
    ensure
      described_class.install_notification_subscribers!
    end
  end

  it "captures exception message and a bounded backtrace on request and job ingestion" do
    error = begin
      raise ArgumentError, "boom detail"
    rescue ArgumentError => e
      e
    end

    request_event = described_class.ingest_request(
      {
        request_id: "req-3",
        method: "GET",
        path: "/api/v1/app/jobs",
        controller: "Api::V1::App::JobsController",
        action: "index",
        status: 500,
        exception: [ "ArgumentError", "boom detail" ],
        exception_object: error
      },
      12.34
    )

    expect(request_event["context"]["exception"]).to eq("ArgumentError")
    expect(request_event["context"]["exception_message"]).to eq("boom detail")
    expect(request_event["context"]["backtrace"]).to be_present
    expect(request_event["context"]["backtrace"].bytesize).to be <= 1_000

    job_event = described_class.ingest_job(
      { job: RunJob.new, exception: [ "ArgumentError", "boom detail" ], exception_object: error },
      45.67
    )

    expect(job_event["context"]["exception"]).to eq("ArgumentError")
    expect(job_event["context"]["exception_message"]).to eq("boom detail")
    expect(job_event["context"]["backtrace"]).to be_present
    expect(job_event["context"]["backtrace"].bytesize).to be <= 1_000
  end

  it "omits exception context keys when there is no exception" do
    request_event = described_class.ingest_request(
      {
        request_id: "req-4",
        method: "GET",
        path: "/api/v1/app/jobs",
        controller: "Api::V1::App::JobsController",
        action: "index",
        status: 200
      },
      12.34
    )

    expect(request_event["context"]).not_to have_key("exception")
    expect(request_event["context"]).not_to have_key("exception_message")
    expect(request_event["context"]).not_to have_key("backtrace")

    job_event = described_class.ingest_job({ job: RunJob.new }, 1_234.56)

    expect(job_event["context"]).not_to have_key("exception")
    expect(job_event["context"]).not_to have_key("exception_message")
    expect(job_event["context"]).not_to have_key("backtrace")
  end

  it "skips fast successful active job events while keeping slow successes and failures" do
    expect(described_class.ingest_job({ job: RunJob.new }, 45.67)).to be_nil

    slow_event = described_class.ingest_job({ job: RunJob.new }, described_class::ACTIVE_JOB_SUCCESS_MIN_DURATION_MS + 1)
    failure_event = described_class.ingest_job({ job: RunJob.new, exception: [ "RuntimeError", "boom" ] }, 12.34)

    expect(slow_event).to be_present
    expect(slow_event["source"]).to eq("active_job")
    expect(failure_event).to be_present
    expect(failure_event["context"]["exception"]).to eq("RuntimeError")
  end

  it "does not touch the primary or search database during primary ingest" do
    allow(SearchRecord).to receive(:connection).and_raise("compute worker must not write search")

    expect {
      described_class.ingest(level: "info", source: "spec", message: "primary only")
    }.not_to change(OperationalLogEvent, :count)
  end

  it "logs and returns nil instead of silently dropping ingestion failures" do
    allow(Observability::EventSink).to receive(:append).and_raise(RuntimeError, "spool disk full")
    allow(Rails.logger).to receive(:error)

    result = described_class.ingest(level: "info", source: "spec", message: "hello")

    expect(result).to be_nil
    expect(Rails.logger).to have_received(:error).with(a_string_matching(/ingest failed.*RuntimeError.*spool disk full/))
  end

  it "prunes expired primary and search rows without logging recursively" do
    old_event = OperationalLogEvent.create!(
      occurred_at: 7.hours.ago,
      level: "info",
      role: "worker",
      hostname: "host-a",
      source: "spec",
      message: "expired event",
      context: {}
    )
    prepare_search_tables
    OperationalLogIndex.upsert(old_event)
    allow(Rails.logger).to receive(:warn)

    RetentionPolicyPruneJob.perform_now("operational_log_event")

    expect(OperationalLogEvent.exists?(old_event.id)).to be(false)
    expect(OperationalLogIndex.search(query: "expired", since: 12.hours.ago)).to be_empty
    expect(Rails.logger).not_to have_received(:warn)
  end

  it "prunes search rows by cutoff once instead of deleting explicit primary ids" do
    old_event = OperationalLogEvent.create!(
      occurred_at: 7.hours.ago,
      level: "info",
      role: "worker",
      hostname: "host-a",
      source: "spec",
      message: "expired event",
      context: {}
    )
    prepare_search_tables
    OperationalLogIndex.upsert(old_event)

    sql_names = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      sql_names << payload[:name]
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      RetentionPolicyPruneJob.perform_now("operational_log_event")
    end

    expect(sql_names).to include("OperationalLogIndex Prune")
    expect(sql_names).not_to include("OperationalLogIndex Delete Many")
    expect(OperationalLogIndex.search(query: "expired", since: 12.hours.ago)).to be_empty
  end

  def prepare_search_tables
    SearchRecord.connection.execute("DROP TABLE IF EXISTS operational_log_fts")
    SearchRecord.connection.execute(<<~SQL)
      CREATE VIRTUAL TABLE operational_log_fts
      USING fts5(
        message,
        context_text,
        context_json UNINDEXED,
        operational_log_event_id UNINDEXED,
        occurred_at UNINDEXED,
        level UNINDEXED,
        role UNINDEXED,
        hostname UNINDEXED,
        app_revision UNINDEXED,
        pid UNINDEXED,
        source UNINDEXED,
        job_id UNINDEXED,
        workflow_id UNINDEXED,
        run_id UNINDEXED,
        request_id UNINDEXED,
        tokenize = 'porter unicode61'
      )
    SQL
  end

  def indexed_event_ids
    SearchRecord.connection.select_values("SELECT operational_log_event_id FROM operational_log_fts ORDER BY operational_log_event_id").map(&:to_i)
  end
end
