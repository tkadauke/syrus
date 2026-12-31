require "rails_helper"

RSpec.describe SyrusDev::ReadSyrusLogsTool do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "tkadauke", name: "syrus") }
  let_it_be(:run) { Factories.job(repository: repository, user: user).initial_run }

  before do
    PluginRecord.find_by!(name: "syrus_dev").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    Feature.where(slug: "operational_log_indexing").delete_all
    Feature.create!(slug: "operational_log_indexing", category: "Operations", name: "Operational log indexing", enabled: true)
    Feature.find_or_create_by!(slug: "agent_insights") { |f| f.category = "Labs"; f.name = "Agent Insights" }
           .update!(enabled: true)
    Feature.clear_enabled_cache!("operational_log_indexing")
    Feature.clear_enabled_cache!("agent_insights")
    Current.reset
    prepare_search_tables
  end

  after { Current.reset }

  it "returns a clear disabled response when the feature is off" do
    Feature.find_by!(slug: "operational_log_indexing").update!(enabled: false)
    Current.reset

    response = described_class.call(server_context: { run_id: run.id })

    expect(response).not_to be_error
    expect(payload_from(response)).to include(
      "enabled" => false,
      "error" => "operational_log_indexing_disabled"
    )
  end

  it "rejects a normal repository even when called directly" do
    normal_run = Factories.job.initial_run

    response = described_class.call(server_context: { run_id: normal_run.id })

    expect(response).to be_error
    expect(response.content.first[:text]).to include("only available for Syrus repositories")
  end

  it "rejects non-implementation workflow roles" do
    review_run = Factories.job_with_run(repository:, user:, step_attrs: { kind: "adversarial_review" }).runs.sole

    response = described_class.call(server_context: { run_id: review_run.id })

    expect(response).to be_error
    expect(payload_from(response)).to include("error" => "not_authorized")
  end

  it "enforces bounds and returns redacted matching logs" do
    repository
    now = Time.current
    request_ids = (OperationalLogIndex::MAX_LIMIT + 1).times.map do |index|
      request_id = "req-#{index}"
      OperationalLogging.ingest(
        occurred_at: now - index.seconds, level: "error", role: "worker", hostname: "host-a", source: "spec",
        message: "failed token=secret migration #{index}",
        context: { request_id:, path: "/jobs", api_key: "secret", detail: "api_key=secret" }
      )
      request_id
    end

    response = described_class.call(
      server_context: { run_id: run.id },
      query: "migration",
      since: "1d",
      level: "error",
      role: "worker",
      hostname: "host-a",
      limit: 500
    )

    expect(response).not_to be_error
    payload = payload_from(response)
    expect(payload["enabled"]).to be(true)
    logs = payload.fetch("logs")
    expect(payload.fetch("count")).to eq(logs.size)
    expect(logs.pluck("request_id")).to match_array(request_ids.first(OperationalLogIndex::MAX_LIMIT))
    expect(payload.to_json).not_to include("secret")
    expect(logs.pluck("message")).to all(include("[REDACTED]"))
    expect(logs.pluck("context")).to all(include("path" => "/jobs", "api_key" => "[REDACTED]", "detail" => "api_key=[REDACTED]"))
  end

  it "falls back to retained log rows when the FTS table is missing" do
    event = OperationalLogEvent.create!(
      occurred_at: 1.minute.ago,
      level: "error",
      role: "worker",
      hostname: "host-a",
      app_revision: "sha",
      pid: 123,
      source: "spec",
      request_id: "req-1",
      message: "failed migration without fts",
      context: { "path" => "/jobs" }
    )
    SearchRecord.connection.execute("DROP TABLE IF EXISTS operational_log_fts")

    response = described_class.call(
      server_context: { run_id: run.id },
      query: "migration",
      since: "1d",
      level: "error",
      role: "worker",
      hostname: "host-a"
    )

    expect(response).not_to be_error
    payload = payload_from(response)
    expect(payload["enabled"]).to be(true)
    expect(payload["logs"]).to contain_exactly(include("id" => event.id, "message" => "failed migration without fts"))
  end

  it "allows agent insight runs to search Syrus logs" do
    # The host supplies the role even when no insight workflow plugin is installed.
    insight_run = run
    context = McpToolContext.new(surface: :run, role: AgentRole::AGENT_INSIGHT, user:, repository:, run:)
    allow(Syrus::Host::ToolContext).to receive(:from_server_context).and_call_original
    allow(Syrus::Host::ToolContext).to receive(:from_server_context).with(hash_including(run_id: run.id)).and_return(context)
    event = OperationalLogEvent.create!(
      occurred_at: 1.minute.ago,
      level: "warn",
      role: "worker",
      hostname: "host-a",
      source: "spec",
      message: "retry storm detected",
      context: {}
    )
    OperationalLogIndex.upsert(event)

    response = described_class.call(server_context: { run_id: insight_run.id }, query: "retry", level: "warn")

    expect(response).not_to be_error
    expect(payload_from(response)).to include("enabled" => true, "count" => 1)
  end

  it "rejects invalid parameters" do
    response = described_class.call(server_context: { run_id: run.id }, level: "verbose")

    expect(response).to be_error
    expect(response.content.first[:text]).to include("level must be one of")
  end

  it "allows a repository-less coworker only with the diagnostics grant" do
    owner = Factories.user(admin: true)
    coworker = Coworkers::Coworker.create!(
      owner_user: owner, name: "Maya", handle: "maya-logs",
      workspace_repo: "https://github.com/example/workspace.git"
    )
    chat = ChatSession.create!(user: owner)
    context = { chat_session: chat, agent_actor: coworker }

    expect(described_class.call(server_context: context)).to be_error

    coworker.permission_rules.update!(capability: "syrus_dev.read_diagnostics", approval_policy: "confirm", actor: coworker.owner_user)
    expect(described_class.call(server_context: context)).not_to be_error
  end

  def payload_from(response)
    JSON.parse(response.content.first[:text])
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
end
