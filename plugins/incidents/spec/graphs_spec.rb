require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident evidence graphs", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:incident) do
    Incidents::Incident.create!(title: "Outage", level: "L2", impact: "Slow", lead_user_id: user.id,
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
  end
  let(:path) { "/api/v1/app/incidents/#{incident.display_id}/graphs" }
  let(:payload) do
    { audience: page.fetch("audience"), title: "Latency", caption: "**Spike**", source: "Metrics", plot: "step", unit: "ms",
      series: [ { name: "Read", unit: "ms", points: [ [ 3000, 4 ], [ 1000, 0 ], [ 2000, nil ] ] },
        { name: "Write", unit: "ms", points: [ [ 1500, 2.5 ] ] } ] }
  end

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    Incidents::Responder.create!(incident: incident, user_id: user.id)
    sign_in_as(user)
  end

  def page
    get path
    expect(response.status).to eq(200)
    response.parsed_body
  end

  describe "delegated graph tools" do
    let(:run) { Factories.job_with_run(user:, repository: repo).runs.first }
    let(:tools) { Incidents::WorkflowToolSet.new }
    let(:created) { call_tool("create_incident_graph", **payload, expected_version: 0, idempotency_key: "initial") }
    let(:id) { created.fetch("id") }
    let(:write) { { id:, audience: payload[:audience], expected_version: 1, idempotency_key: "sample" } }
    let(:batch) { write.merge(append: [ { name: "Read", unit: "ms", points: [ [ 3000, 4 ], [ 4000, 9 ] ] } ]) }

    def invoke(name, **args)
      tools.handle(name, { incident: incident.display_id }.merge(args), { run: run })
    end

    def call_tool(name, **args)
      result = invoke(name, **args)
      expect(result.error?).to be_falsey, "#{name} failed: #{result.content}"
      JSON.parse(result.content.first.fetch(:text))
    end

    it "registers private plugin cards for all graph operations in chat and coworker grants" do
      names = %w[list_incident_graphs read_incident_graph list_incident_graph_versions create_incident_graph
        update_incident_graph restore_incident_graph_version archive_incident_graph]
      expect(Incidents::ChatToolSet.tool_definitions(tier: :deferred).pluck(:name)).to include(*names)
      grant = Incidents::ChatToolSet.coworker_grants.find { |row| row[:name] == "incidents.participate" }
      expect(grant.fetch(:tools)).to include(*names)
      expect(Syrus::PluginRegistry.private_transcript_tools).to include(*names)
      report = Admin::McpToolCardCoverage.call(usages: McpToolUsage.none, advertised_tools: names)
      expect(report.fetch(:unused_advertised_tools)).to all(include(card_status: "registered"))
    end

    it "publishes each batch once, attributes it and restores the immutable earlier samples" do
      expect(call_tool("list_incident_graphs").fetch("audience")).to eq(payload[:audience])
      first = call_tool("read_incident_graph", id:)
      edit = batch.merge(caption: "Observed", add: [ { name: "Queue", unit: "ms", points: [ [ 4000, 7 ] ] } ])
      twice = Array.new(2) { call_tool("update_incident_graph", **edit) }
      expect(twice.pluck("version")).to eq([ 2, 2 ])
      expect(invoke("update_incident_graph", **edit.merge(caption: "Other")).error?).to be(true)
      expect(invoke("update_incident_graph", **batch.merge(idempotency_key: "stale")).error?).to be(true)
      newer = batch.merge(expected_version: 2, idempotency_key: "later")
      expect(invoke("update_incident_graph", **newer).error?).to be(true)
      line = batch[:append].first
      expect(invoke("update_incident_graph", **newer.merge(append: [ line.merge(points: [ [ 3000, 5 ] ]) ])).error?).to be(true)
      call_tool("update_incident_graph", **newer.merge(append: [ line.merge(points: [ [ 5000, 8 ] ]) ]))
      current = call_tool("read_incident_graph", id:)
      expect(current.dig("graph", "series", 0, "points")).to eq(first.dig("graph", "series", 0, "points") + [ [ 4000, 9 ], [ 5000, 8 ] ])
      expect(current.dig("graph", "series").pluck("name")).to eq(%w[Read Write Queue])
      expect(call_tool("read_incident_graph", id:, version: 1)["graph"]).to eq(first["graph"])
      get path.sub(/graphs$/, "timeline")
      expect(response.parsed_body.fetch("items").select { |item| item["graph_id"] == id }).to match(
        [ 3, 2, 1 ].map { |v| include("graph_version" => v, "run_id" => run.id, "actor_kind" => "agent") })
      call_tool("archive_incident_graph", **write.merge(expected_version: 3, idempotency_key: "archive"))
      call_tool("restore_incident_graph_version", **write.merge(expected_version: 4, idempotency_key: "restore", restore_version: 1))
      expect(call_tool("read_incident_graph", id:)["graph"]).to include(first["graph"].slice("series", "caption").merge("version" => 5, "archived" => false))
      history = call_tool("list_incident_graph_versions", id:, limit: 2)
      expect(history["versions"].pluck("version")).to eq([ 5, 4 ])
      expect(call_tool("list_incident_graph_versions", id:, before: history.fetch("next_before"))["versions"].pluck("version")).to eq([ 3, 2, 1 ])
    end

    it "rejects oversized inline batches, foreign uploads and mixed valid and invalid changes atomically" do
      other = Incidents::Incident.create!(title: "Other", level: "L2", impact: "Slow", lead_user_id: user.id,
        incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
      file = call_tool("attach_incident_media", incident: other.display_id, filename: "other.json", body: "Other", idempotency_key: "foreign",
        data_base64: Base64.strict_encode64(batch.slice(:append).to_json))
      expect(invoke("update_incident_graph", **write.merge(media_id: file.fetch("media_id"))).error?).to be(true)
      expect(invoke("update_incident_graph", **batch.merge(add: [ { name: "Write", points: [ [ 5000, 1 ] ], unit: "ms" } ])).error?).to be(true)
      lines = 4.times.map { |i| { name: "Series #{i}", unit: "ms", points: Array.new(2000) { |t| [ t, 12345 ] } } }
      expect(invoke("update_incident_graph", **write.merge(series: lines)).error?).to be(true)
      expect(invoke("publish_incident_graph", **payload.merge(write, series: lines)).error?).to be(true)
      expect(call_tool("read_incident_graph", id:)["latest"]).to eq(1)
    end

    it "pages a fixed version and imports replacement series only from visible incident files" do
      points = (1..105).map { |time| [ time, 3 ] }
      file = call_tool("attach_incident_media", filename: "samples.json", body: "Metrics", idempotency_key: "file",
        data_base64: Base64.strict_encode64({ replace: [ { name: "Read", unit: "ms", points: } ] }.to_json))
      import = write.merge(media_id: file.fetch("media_id"))
      expect(invoke("update_incident_graph", **import.merge(audience: "old")).error?).to be(true)
      call_tool("update_incident_graph", **import)
      first = call_tool("read_incident_graph", id:)
      expect(first.dig("graph", "series", 0, "points")).to eq(points.first(100))
      expect(invoke("read_incident_graph", id:, offset: 100).error?).to be(true)
      rest = call_tool("read_incident_graph", id:, version: 2, offset: first.fetch("next_offset"))
      expect(rest.dig("graph", "series", 0, "points")).to eq(points.drop(100))
      expect(rest["next_offset"]).to be_nil
      post path.sub(/graphs$/, "timeline"), params: { operation: "redact", entry_id: file["entry_id"], version: 0, reason: "secret" }, as: :json
      expect(response.status).to eq(200)
      expect(invoke("update_incident_graph", **import).error?).to be(true)
      expect(invoke("update_incident_graph", **import.merge(idempotency_key: "new", expected_version: 2)).error?).to be(true)
    end

    it "links full graph publications, lists and historical reads to their returned versions" do
      chat = ChatSession.create!(user:, repository: repo)
      args = { incident: incident.display_id }
      requests = [
        [ "publish_incident_graph", payload.merge(write), 2 ],
        [ "read_incident_graphs", {}, 2 ],
        [ "read_incident_graphs", { graph: id, version: 1 }, 1 ]
      ]
      requests.each do |name, fields, version|
        result = Incidents::ChatToolSet.new.handle(name, args.merge(fields), { chat_session: chat })
        expect(result.error?).to be_falsey
        stored = ToolTranscriptFilter.new.chat_result(result.content, chat.id)
        expect(stored).not_to eq(ToolPayloadRedactor::REDACTED), "#{name} lost its private graph link"
        get "/api/v1/app/incident_graph_cards/#{chat.id}", params: { token: JSON.parse(stored).fetch("private_card") }
        expect(response.parsed_body.fetch("links")).to eq([ [ id, version ] ])
      end
    end

    it "keeps evidence out of transcript results and resolves only accessible snapshot links" do
      chat = ChatSession.create!(user:, repository: repo)
      result = Incidents::ChatToolSet.new.handle("read_incident_graph", { incident: incident.display_id, id: }, { chat_session: chat })
      expect(result.content.to_json).to include("Spike")
      filter = ToolTranscriptFilter.new
      expect(filter.omit?("mcp__syrus-chat-sidecar__read_incident_graph", "read")).to be(true)
      expect(filter.omit?(nil, "read")).to be(true)
      stored = filter.chat_result(result.content, chat.id)
      expect(stored).not_to match(/Spike|Latency|Metrics|audience/)
      token = JSON.parse(stored).fetch("private_card")
      expect(filter.chat_result(result.content, chat.id + 1)).to eq(ToolPayloadRedactor::REDACTED)
      expect(filter.chat_result({ private_card: "secret" }, chat.id)).to eq(ToolPayloadRedactor::REDACTED)
      url = "/api/v1/app/incident_graph_cards/#{chat.id}"
      get url, params: { token: }
      expect(response.parsed_body).to include("incident" => incident.display_id, "links" => [ [ id, 1 ] ])
      RepositoryMembership.find_by!(repository: repo, user:).destroy!
      get url, params: { token: }
      expect(response.status).to eq(404)

      sign_in_as(Factories.user(admin: false))
      get url, params: { token: }
      expect(response.status).to eq(404)
    end

    it "rechecks the responder and repository grant even on retries" do
      call_tool("update_incident_graph", **batch)
      membership = RepositoryMembership.find_by!(repository: repo, user:)
      membership.update!(role: "read")
      expect(invoke("update_incident_graph", **batch).error?).to be(true)
      expect(call_tool("read_incident_graph", id:)["writable"]).to be(false)
      membership.update!(role: "write")
      Incidents::Responder.where(incident:, user_id: user.id).delete_all
      expect(invoke("update_incident_graph", **batch).error?).to be(true)
      RepositoryMembership.where(repository: repo, user: user).delete_all
      expect(invoke("read_incident_graph", id:).error?).to be(true)
      expect(invoke("list_incident_graphs").error?).to be(true)
    end
  end

  it "pins only the current revision and restores its original pending and recorded markers" do
    incident.update!(intake: { started_at: "1970-01-01T00:00:01Z" })
    proposal = Incidents::DecisionRequest.create!(incident:, action: "resolve", proposal: { impact_ended_at: "1970-01-01T00:00:03Z" },
      revision: "one", rationale: "Recovered", evidence: "Metrics", idempotency_key: "request")
    marker = { kind: "deployment", at: "1970-01-01T01:00:01+01:00", end: "1970-01-01T00:00:02Z", label: "Rollout" }
    publish(plot: "bar", pinned: true, markers: [ marker ])
    first = response.parsed_body
    expect(first.fetch("markers").sole).to include("at" => "1970-01-01T00:00:01.000Z", "label" => "Rollout")
    expect(first.fetch("milestones")).to contain_exactly(
      { "kind" => "started_at", "at" => "1970-01-01T00:00:01Z" },
      { "kind" => "impact_ended_at", "at" => "1970-01-01T00:00:03Z", "pending" => true })
    id = first.fetch("id")
    Incidents::DecisionEvent.create!(decision_request: proposal, terminal: true, outcome: "accepted",
      actor_kind: "human", user_id: user.id, result_incident_id: incident.id)
    publish(id:, expected_version: 1, idempotency_key: "unpin", pinned: false, plot: "scatter", markers: [])
    expect(response.parsed_body.fetch("milestones")).to contain_exactly(
      { "kind" => "started_at", "at" => "1970-01-01T00:00:01Z", "end" => "1970-01-01T00:00:03Z" },
      { "kind" => "impact_ended_at", "at" => "1970-01-01T00:00:03Z" })
    expect(response.parsed_body).to include("version" => 2, "plot" => "scatter")
    get path, params: { pinned: 1 }
    expect(response.parsed_body.fetch("graphs")).to be_empty
    publish(id:, expected_version: 2, idempotency_key: "restore", restore_version: 1)
    get path, params: { pinned: 1 }
    expect(response.parsed_body.fetch("graphs").sole).to include(first.slice("markers", "milestones", "plot").merge("version" => 3))
    get path, params: { graph: id }
    expect(response.parsed_body.fetch("history").pluck("version")).to eq([ 3, 2, 1 ])
  end

  it "rejects invented milestone kinds, invalid intervals and malformed settings" do
    marker = { kind: "event", at: "2026-01-01T00:00:00Z", label: "Failover" }
    [ { pinned: "yes" }, { impact: 1 }, { markers: [ marker.merge(kind: "started_at") ] },
      { markers: [ marker.merge(end: marker[:at]) ] }, { markers: [ marker.merge(at: "12:00") ] } ].each do |fields|
      publish(**fields)
      expect(response.status).to eq(422)
    end
    expect(page.fetch("graphs")).to be_empty
  end

  it "attributes delegated changes to the run and prevents agent redaction" do
    publish
    id = response.parsed_body.fetch("id")
    run = Factories.job_with_run(user: user, repository: repo).runs.first
    context = McpToolContext.from_run(run)
    tools = Incidents::WorkflowToolSet.new
    expect(Incidents::WorkflowToolSet.tool_definitions(context: context).pluck(:name)).to include("read_incident_graphs", "publish_incident_graph")
    read = tools.handle("read_incident_graphs", { incident: incident.display_id, graph: id }, { run: run })
    current = JSON.parse(read.content.first.fetch(:text))
    edit = payload.merge(id: id, expected_version: current.dig("graph", "version"), audience: current.fetch("audience"),
      idempotency_key: "from-run", caption: "Updated by run")
    result = tools.handle("publish_incident_graph", edit.merge(incident: incident.display_id), { run: run })
    expect(result.error?).to be_falsey
    agent = Incidents::ProposalAgent.new(context, grant_name: Incidents::Participation::GRANT)
    graphs = Incidents::Graphs.new(incident.display_id, agent:)
    get path, params: { graph: id }
    expect(response.parsed_body["history"].first).to include("actor_kind" => "agent", "run_id" => run.id)
    expect(response.parsed_body["graph"]).not_to have_key("chat_session_id")
    expect { graphs.publish!(operation: "redact", entry_id: id, version: 0, reason: "secret") }.to raise_error(Incidents::Decisions::Forbidden)
  end

  it "requires the coworker's own responder role and attributes publication to the coworker" do
    chat = ChatSession.create!(user: user, repository: repo)
    context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user: user, chat_session: chat,
      agent_actor: double(id: 9), capability_scopes: { "incidents.participate" => [ repo.id ] }, allowed_repository_ids: [ repo.id ])
    allow(McpToolContext).to receive(:from_server_context).and_call_original
    allow(McpToolContext).to receive(:from_server_context).with({ chat_session: chat }).and_return(context)
    tools = Incidents::ChatToolSet.new
    args = payload.merge(incident: incident.display_id, expected_version: 0, idempotency_key: "coworker")
    expect(tools.handle("publish_incident_graph", args, { chat_session: chat }).error?).to be(true)
    Incidents::CoworkerResponder.create!(incident: incident, user_id: user.id, coworker_id: 9)
    expect(tools.handle("publish_incident_graph", args, { chat_session: chat }).error?).to be_falsey
    graph = page.fetch("graphs").sole
    expect(graph).to include("actor_kind" => "agent", "coworker_id" => 9)
    edit = { incident: incident.display_id, id: graph.fetch("id"), expected_version: 1, audience: args[:audience],
      idempotency_key: "observe", append: [ { name: "Read", unit: "ms", points: [ [ 4000, 8 ] ] } ] }
    expect(tools.handle("update_incident_graph", edit, { chat_session: chat }).error?).to be_falsey
    expect(page.fetch("graphs").sole).to include("version" => 2, "coworker_id" => 9)
    revoked = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user:, chat_session: chat,
      agent_actor: context.agent_actor, allowed_repository_ids: [ repo.id ])
    allow(McpToolContext).to receive(:from_server_context).with({ chat_session: chat }).and_return(revoked)
    expect(tools.handle("update_incident_graph", edit, { chat_session: chat }).error?).to be(true)
    expect(tools.handle("read_incident_graph", edit.slice(:incident, :id), { chat_session: chat }).error?).to be(true)
  end

  it "loads reused observations in bounded queries as the page fills" do
    reads = lambda do
      count = 0
      capture = lambda do |*args|
        sql = args.last[:sql]
        count += 1 if sql.match?(/SELECT.*incident_graph_snapshots/i)
      end
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { page }
      count
    end
    expected = {}
    baseline = nil
    5.times do |i|
      publish(series: [ payload[:series].first.merge(points: [ [ 1000, i ] ]) ])
      id = response.parsed_body.fetch("id")
      expected[id] = i
      publish(id: id, expected_version: 1, archive: true, idempotency_key: "archive-#{i}")
      baseline = reads.call if i.zero?
    end
    expect(reads.call).to be <= baseline
    expect(page.fetch("graphs").to_h { |g| [ g["id"], g.dig("series", 0, "points", 0, 1) ] }).to eq(expected)
  end

  it "pins v2 and restores its complete content as v5, with retry and conflict protection" do
    publish(idempotency_key: "create")
    id = response.parsed_body.fetch("id")
    publish(idempotency_key: "create")
    expect(response.parsed_body["id"]).to eq(id)
    edit = { id:, expected_version: 1, idempotency_key: "edit", title: "Second", caption: "Observation",
      source: "Collector", plot: "line", change_summary: "Added independent samples",
      series: payload[:series] + [ { name: "Other", unit: "ms", points: [ [ 1234, 4.5 ] ] } ] }
    publish(**edit)
    second = response.parsed_body.except("v")
    expect(second).to include("version" => 2, "title" => "Second")
    publish(**edit, idempotency_key: "competitor")
    expect(response.status).to eq(409)
    publish(**edit, caption: "different request")
    expect(response.status).to eq(409)
    [ 2, 3 ].each { |v| publish(id:, expected_version: v, idempotency_key: "edit-#{v}", title: "Revision #{v + 1}") }
    publish(**edit)
    expect(response.parsed_body.except("v")).to eq(second)
    get path, params: { graph: id, version: 2 }
    expect(response.parsed_body).to include("graph" => second, "latest" => 4)
    expect(response.parsed_body.fetch("history").map { |row| row["version"] }).to eq([ 4, 3, 2, 1 ])
    expect(response.parsed_body["history"][2]).to include("series_count" => 3, "point_count" => 5, "user_id" => user.id)
    expect(page["graphs"].sole["version"]).to eq(4)
    2.times { publish(id:, expected_version: 4, idempotency_key: "restore", restore_version: 2) }
    expect(page["graphs"].sole).to include(second.slice("title", "caption", "source", "plot", "unit", "series").merge("version" => 5))
    get path, params: { graph: id, version: 2 }
    expect(response.parsed_body["graph"]).to eq(second)
    sign_in_as(Factories.user(admin: false))
    get path, params: { graph: id, version: 2 }
    expect(response.status).to eq(404)
    publish(id:, expected_version: 5, idempotency_key: "denied", restore_version: 2)
    expect(response.status).to eq(404)
  end

  it "pages tied graph and discussion events once, archives, recovers and erases the whole family" do
    timeline = path.sub(/graphs$/, "timeline")
    freeze_time do
      publish(idempotency_key: "original")
      id = response.parsed_body.fetch("id")
      25.times { |i| post timeline, params: { operation: "comment", body: "Reply #{i}" }, as: :json }
      publish(id:, expected_version: 1, idempotency_key: "archive", archive: true)
      expect(page["graphs"].sole["archived"]).to be(true)
      publish(id:, expected_version: 2, idempotency_key: "recover", restore_version: 2)
      expect(page["graphs"].sole["archived"]).to be(false)
      get timeline
      rows = response.parsed_body.fetch("items")
      get timeline, params: { before: response.parsed_body.fetch("next_before") }
      rows += response.parsed_body.fetch("items")
      expect(rows.filter_map { |row| row["graph_version"] }).to eq([ 3, 2, 1 ])
      expect(rows.map { |row| row["entry_id"] }).to eq(Incidents::TimelineEntry.order(id: :desc).ids)
      get timeline, params: { comments: 1 }
      expect(response.parsed_body["items"]).to all(include("operation" => "comment"))
      get timeline, params: { digest: 1 }
      expect(response.parsed_body["items"].map { |row| row["graph_version"] }).to eq([ 3, 2, 1 ])
      Incidents::TimelineEntry.validate_evidence!(incident, "graph:#{id}:v2")
      post timeline, params: { operation: "redact", entry_id: rows.second["entry_id"], version: 0, reason: "secret" }, as: :json
      expect(response.status).to eq(200)
      expect(page["graphs"]).to be_empty
      expect(Incidents::GraphSnapshot.all).to be_empty
      root = Incidents::TimelineEntry.find(id)
      events = Incidents::TimelineEntry.find(rows.filter_map { |row| row["entry_id"] if row["graph_version"] })
      expect(events).to all(have_attributes(graph_root: root, body: nil, graph_revision: nil))
      get path, params: { graph: id, version: 1 }
      expect(response.status).to eq(404)
      expect { Incidents::TimelineEntry.validate_evidence!(incident, "graph:#{id}:v2") }.to raise_error(Incidents::Decisions::Invalid)
      publish(idempotency_key: "original")
      expect(response.status).to eq(409)
      get timeline, params: { digest: 1 }
      expect(response.body).not_to include("Latency")
      expect(response.parsed_body["items"].count { |row| row["operation"] == "redact" }).to eq(1)
    end
  end

  def publish(**changes)
    post path, params: { payload: payload.merge(changes) }, as: :json
  end

  it "reloads separate immutable versions with attribution, sparse samples and no retained upload" do
    expect(page.fetch("graphs")).to be_empty
    expect { publish }.not_to change(ActiveStorage::Blob, :count)
    expect(response.status).to eq(200), response.body
    first = response.parsed_body.except("v")
    expect(first).to include("version" => 1, "user_id" => user.id, "change_summary" => be_present,
      "title" => "Latency", "caption" => "**Spike**", "source" => "Metrics", "plot" => "step")
    expect(first.fetch("series").map { |line| line["points"] }).to eq([ [ [ 1000, 0 ], [ 2000, nil ], [ 3000, 4 ] ], [ [ 1500, 2.5 ] ] ])
    expect { Incidents::GraphSnapshot.sole.update!(version: 2) }.to raise_error(ActiveRecord::ReadOnlyRecord)
    publish(title: "Second", plot: "line")
    expect(page.fetch("graphs")).to contain_exactly(first, include("title" => "Second"))
    expect(response.headers["Cache-Control"]).to include("no-store")
    post path.sub(/graphs$/, "timeline"), params: { operation: "redact", entry_id: first["id"], version: 0, reason: "secret" }, as: :json
    expect(response.status).to eq(200)
    expect(page.fetch("graphs").sole["title"]).to eq("Second")
    expect(Incidents::GraphSnapshot.exists?(timeline_entry_id: first["id"])).to be(false)
  end

  it "filters raw input from logs and redacts all shared labels before storage" do
    secret = "access_token=syntheticGraphSecret"
    line = payload[:series].first.merge(name: secret)
    logged = []
    capture = ->(event) { logged << event.payload.fetch(:params) }
    ActiveSupport::Notifications.subscribed(capture, "start_processing.action_controller") do
      publish(title: secret, caption: secret, source: secret, series: [ line ])
    end
    expect(response.status).to eq(200)
    expect(logged.to_json).not_to include("syntheticGraphSecret")
    expect(Incidents::GraphSnapshot.sole.snapshot.to_json).not_to include("syntheticGraphSecret")
    expect(page.to_json).not_to include("syntheticGraphSecret")
    entry = Incidents::TimelineEntry.sole
    expect(entry.body).not_to include("syntheticGraphSecret")
    post path.sub(/graphs$/, "timeline"), params: { operation: "edit", entry_id: entry.id, version: 0, body: "Changed" }, as: :json
    expect(response.status).to eq(403)
  end

  it "checks the responder's current write grant even when the readers have not changed" do
    peer = Factories.user(admin: false)
    grant = RepositoryMembership.create!(repository: repo, user: peer, role: "write")
    sign_in_as(peer)
    expect(page["writable"]).to be(false)
    Incidents::Responder.create!(incident: incident, user_id: peer.id)
    expect(page["writable"]).to be(true)
    payload
    grant.update!(role: "read")
    publish
    expect(response.status).to eq(403)
    expect(page["graphs"]).to be_empty
    expect(Incidents::TimelineEntry.where(incident: incident)).to be_empty
  end

  it "rejects malformed, duplicate, oversized and incompatible observations before publication" do
    line = payload[:series].first
    expect do
      [ { series: [] }, { series: [ line, line ] }, { sample: true }, { plot: "pie" }, { unit: "s" },
        { series: [ line.merge(points: [ [ 1, nil ] ]) ] }, { series: [ line.merge(points: [ [ 1, 0 ], [ 1, 1 ] ]) ] },
        { series: [ line.merge(points: [ [ 1, "bad" ] ]) ] }, { series: [ line.merge(points: [ [ "bad", 1 ] ]) ] },
        { series: [ line.merge(points: Array.new(2001) { |i| [ i, i ] }) ] }, { caption: "x" * 600_000 }
      ].each do |changes|
        publish(**changes)
        expect(response.status).to eq(422)
      end
    end.not_to change { [ Incidents::GraphSnapshot.count, Incidents::TimelineEntry.count, ActiveStorage::Blob.count ] }
  end

  it "rejects underflow and unsafe integers in raw JSON before recording evidence" do
    line = payload[:series].first
    raw = { payload: payload.merge(series: [ line.merge(points: [ [ 1, "VALUE" ] ]) ]) }.to_json
    expect do
      %w[1e-400 -1e-400 9007199254740993 -9007199254740992 9.007199254740992e15].each do |number|
        post path, params: raw.sub('"VALUE"', number), headers: { "CONTENT_TYPE" => "application/json" }
        expect(response.status).to eq(422), number
      end
    end.not_to change { [ Incidents::GraphSnapshot.count, Incidents::TimelineEntry.count ] }

    points = [ [ 1, 9_007_199_254_740_991 ], [ 2, 1e-300 ], [ 3, 0.0 ] ]
    publish(series: [ line.merge(points: points) ])
    expect(page.fetch("graphs").sole.fetch("series").sole.fetch("points")).to eq(points)
  end

  it "rolls back the audit entry if persistence fails after validation" do
    payload
    # Simulate a storage failure at the database boundary.
    allow(Incidents::GraphSnapshot).to receive(:create!).and_raise(ActiveRecord::RecordInvalid)
    expect { publish }.not_to change { [ Incidents::GraphSnapshot.count, Incidents::TimelineEntry.count ] }
    expect(response.status).to eq(422)
  end

  it "requires fresh audience confirmation, responder write access and an unmerged incident" do
    payload
    reader = Factories.user(admin: false)
    RepositoryMembership.create!(repository: repo, user: reader, role: "read")
    publish
    expect(response.status).to eq(409)
    sign_in_as(reader)
    expect(page["writable"]).to be(false)
    publish(audience: page["audience"])
    expect(response.status).to eq(403)
    sign_in_as(Factories.user(admin: false))
    get path
    expect(response.status).to eq(404)
    publish
    expect(response.status).to eq(404)
    sign_in_as(user)
    other = Incidents::Incident.create!(title: "Related", level: "L2", impact: "Slow", lead_user_id: user.id,
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
    incident.update!(merged_into_id: other.id)
    expect(page["writable"]).to be(false)
    publish(audience: page["audience"])
    expect(response.status).to eq(403)
    expect(Incidents::GraphSnapshot.all).to be_empty
  end
end
