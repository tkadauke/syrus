require "rails_helper"

RSpec.describe SyrusDev::ReadPerformanceDiagnosticsTool do
  let(:cache_store) { ActiveSupport::Cache::MemoryStore.new }
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "tkadauke", name: "syrus") }
  let_it_be(:run) { Factories.job(repository: repository, user: user).initial_run }

  def payload_from(response)
    JSON.parse(response.content.first[:text])
  end

  def append_event(**attrs)
    attrs = attrs.stringify_keys
    PerformanceLogging::Store.append(
      {
        "event" => PerformanceLogging::SLOW_REQUEST_EVENT,
        "occurred_at" => Time.current.iso8601(6),
        "app_revision" => "new-sha",
        "method" => "GET",
        "path" => "/api/v1/app/jobs?token=super-secret",
        "controller" => "Api::V1::App::JobsController",
        "action" => "show",
        "duration_ms" => 1_500.0,
        "sql_count" => 2,
        "sql_duration_ms" => 250.0,
        "top_sql_fingerprints" => [
          {
            "fingerprint" => "SELECT * FROM jobs WHERE id = ?",
            "sample_sql" => "SELECT * FROM jobs WHERE token = 'super-secret'",
            "name" => "Job Load",
            "count" => 1,
            "total_duration_ms" => 250.0,
            "max_duration_ms" => 250.0
          }
        ]
      }.merge(attrs)
    )
  end

  before do
    PluginRecord.find_by!(name: "syrus_dev").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    allow(Rails).to receive(:cache).and_return(cache_store)
    allow(SyrusVersion).to receive(:current).and_return("new-sha")
    Feature.where(slug: "performance_logging").delete_all
    Feature.create!(slug: "performance_logging", category: "Operations", name: "Performance logging", enabled: true)
    Feature.clear_enabled_cache!("performance_logging")
    Current.reset
    PerformanceLogging::Store.clear!
  end

  after do
    Current.reset
    PerformanceLogging::Store.clear!
  end

  it "returns sanitized summaries and metadata without raw events by default" do
    append_event
    PerformanceLogging::Store.append(
      "event" => PerformanceLogging::SLOW_SQL_EVENT,
      "occurred_at" => Time.current.iso8601(6),
      "app_revision" => "new-sha",
      "duration_ms" => 250.0,
      "name" => "Job Load",
      "sql" => "SELECT * FROM jobs WHERE token = 'super-secret'",
      "fingerprint" => "SELECT * FROM jobs WHERE id = ?"
    )

    response = described_class.call(server_context: { run_id: run.id })

    expect(response).not_to be_error
    payload = payload_from(response)
    expect(payload).to include(
      "enabled" => true,
      "current_revision" => "new-sha",
      "revision_scope" => "current"
    )
    expect(payload["storage"]).to include("max_events" => PerformanceLogging::Store::MAX_EVENTS)
    expect(payload["thresholds"]).to include("slow_request_ms", "slow_job_ms", "slow_sql_ms", "slow_phase_ms")
    expect(payload).not_to have_key("events")
    expect(payload.dig("summaries", "slow_requests").first).to include(
      "path" => "/api/v1/app/jobs",
      "count" => 1
    )
    expect(payload.dig("summaries", "sql_fingerprints").first).to include(
      "fingerprint" => "SELECT * FROM jobs WHERE id = ?",
      "count" => 1
    )
    expect(payload.to_json).not_to include("super-secret", "sample_sql")
  end

  it "returns sanitized current-versus-previous-revision baseline comparisons" do
    append_event(app_revision: "old-sha", path: "/api/v1/app/chats/123?token=old", duration_ms: 1_000.0)
    append_event(app_revision: "new-sha", path: "/api/v1/app/chats/123?token=new", duration_ms: 2_000.0)

    response = described_class.call(server_context: { run_id: run.id }, revision_scope: "all")

    expect(response).not_to be_error
    payload = payload_from(response)
    expect(payload.dig("baseline", "revision")).to eq("old-sha")
    expect(payload.dig("baseline", "comparisons", "slow_requests").first).to include(
      "label" => "/api/v1/app/chats/123",
      "current_average_duration_ms" => 2_000.0,
      "baseline_average_duration_ms" => 1_000.0,
      "delta_average_duration_ms" => 1_000.0,
      "delta_percent" => 100.0,
      "status" => "regressed"
    )
    expect(payload.to_json).not_to include("token=old", "token=new")
  end

  it "includes bounded sanitized raw recent events when requested" do
    append_event(path: "/first?password=secret")
    append_event(path: "/second?api_key=secret")

    response = described_class.call(server_context: { run_id: run.id }, limit: 1, include_events: true)

    expect(response).not_to be_error
    payload = payload_from(response)
    expect(payload["events"].size).to eq(1)
    expect(payload.dig("events", 0, "path")).to eq("/second")
    expect(payload.to_json).not_to include("sample_sql", "password=secret", "api_key=secret")
  end

  it "redacts secret-bearing path segments from raw events and summaries" do
    append_event(path: "/password/super-secret/jobs/token=other-secret")

    response = described_class.call(server_context: { run_id: run.id }, include_events: true)

    expect(response).not_to be_error
    payload = payload_from(response)
    expect(payload.dig("events", 0, "path")).to eq("/password/[REDACTED]/jobs/[REDACTED]")
    expect(payload.dig("summaries", "slow_requests", 0, "path")).to eq("/password/[REDACTED]/jobs/[REDACTED]")
    expect(payload.to_json).not_to include("super-secret", "other-secret")
  end

  it "redacts compound secret assignments from diagnostic text" do
    append_event(
      name: "SECRET_KEY_BASE=event-secret",
      fingerprint: "AWS_SECRET_ACCESS_KEY=fingerprint-secret",
      metadata: {
        command: "PRIVATE_KEY=metadata-secret bin/rails",
        header: "authorization=BearerValue"
      }
    )

    response = described_class.call(server_context: { run_id: run.id }, include_events: true)
    event = payload_from(response).fetch("events").first

    expect(event["name"]).to eq("SECRET_KEY_BASE=[REDACTED]")
    expect(event["fingerprint"]).to eq("AWS_SECRET_ACCESS_KEY=[REDACTED]")
    expect(event.dig("metadata", "command")).to eq("PRIVATE_KEY=[REDACTED] bin/rails")
    expect(event.dig("metadata", "header")).to eq("authorization=[REDACTED]")
  end

  it "matches admin performance payload revision-scope filtering" do
    append_event(app_revision: "old-sha", path: "/old")
    append_event(app_revision: "new-sha", path: "/new")

    current_response = described_class.call(server_context: { run_id: run.id }, revision_scope: "current", include_events: true)
    all_response = described_class.call(server_context: { run_id: run.id }, revision_scope: "all", include_events: true)

    expect(payload_from(current_response)["events"].map { |event| event["path"] }).to eq([ "/new" ])
    expect(payload_from(all_response)["events"].map { |event| event["path"] }).to contain_exactly("/old", "/new")
  end

  it "does not append performance events while reading diagnostics" do
    append_event
    before_events = PerformanceLogging::Store.recent(limit: 10)

    described_class.call(server_context: { run_id: run.id }, include_events: true)

    expect(PerformanceLogging::Store.recent(limit: 10)).to eq(before_events)
  end

  it "reads the bounded event snapshot once when raw events are requested" do
    append_event(path: "/older", occurred_at: 1.minute.ago.iso8601(6))
    append_event(path: "/latest")
    PerformanceLogging::Store.flush!

    # A second snapshot would load the same events twice. Count only persisted event rows.
    loaded = 0
    observer = lambda do |event|
      loaded += event.payload.fetch(:record_count) if event.payload[:class_name] == PerformanceLogEvent.name
    end
    response = ActiveSupport::Notifications.subscribed(observer, "instantiation.active_record") do
      described_class.call(server_context: { run_id: run.id }, limit: 1, include_events: true)
    end

    expect(response).not_to be_error
    payload = payload_from(response)
    expect(payload.fetch("events").pluck("path")).to eq([ "/latest" ])
    expect(payload.dig("summaries", "slow_requests").pluck("path")).to eq([ "/latest" ])
    expect(loaded).to be <= 1, "the one-event snapshot should be shared by the summary and raw events"
  end

  it "rejects a normal non-Syrus repository even when called directly" do
    normal_run = Factories.job.initial_run

    response = described_class.call(server_context: { run_id: normal_run.id })

    expect(response).to be_error
    expect(response.content.first[:text]).to include("only available for Syrus repositories")
  end

  it "rejects direct calls from non-implementation workflow roles" do
    review_run = Factories.job_with_run(repository:, user:, step_attrs: { kind: "adversarial_review" }).runs.sole

    response = described_class.call(server_context: { run_id: review_run.id })

    expect(response).to be_error
    expect(payload_from(response)).to include("error" => "not_authorized")
  end

  it "allows a repository-less coworker only with the diagnostics grant" do
    owner = Factories.user(admin: true)
    coworker = Coworkers::Coworker.create!(
      owner_user: owner, name: "Maya", handle: "maya-performance",
      workspace_repo: "https://github.com/example/workspace.git"
    )
    chat = ChatSession.create!(user: owner)
    context = { chat_session: chat, agent_actor: coworker }

    expect(described_class.call(server_context: context)).to be_error

    coworker.permission_rules.update!(capability: "syrus_dev.read_diagnostics", approval_policy: "confirm", actor: coworker.owner_user)
    expect(described_class.call(server_context: context)).not_to be_error
  end
end
