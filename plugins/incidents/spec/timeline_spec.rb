require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident timeline", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:peer) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:chat) { ChatSession.create!(user: user, repository: repo) }
  let(:incident) do
    Incidents::Incident.create!(title: "Outage", level: "L2", impact: "Slow", lead_user_id: user.id,
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
  end
  let(:path) { "/api/v1/app/incidents/#{incident.display_id}" }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    RepositoryMembership.create!(repository: repo, user: peer, role: "read")
    Incidents::Responder.create!(incident: incident, user_id: user.id)
    sign_in_as(user)
  end

  def publish(operation, expected = 200, **attrs)
    post "#{path}/timeline", params: attrs.merge(operation: operation), as: :json
    expect(response.status).to eq(expected), response.body
    response.parsed_body.symbolize_keys.slice(:entry_id, :version)
  end

  def page(**params)
    get "#{path}/timeline", params: params
    expect(response.status).to eq(200), response.body
    expect(response.headers["Cache-Control"]).to include("no-store")
    response.parsed_body
  end

  it "filters post and edit bodies before Rails logs request parameters" do
    logged = []
    capture = ->(event) { logged << event.payload.fetch(:params) }
    ActiveSupport::Notifications.subscribed(capture, "start_processing.action_controller") do
      ref = publish("comment", body: "Initial access_token=syntheticOriginal")
      publish("edit", **ref, body: "Revised access_token=syntheticEdit")
    end

    expect(logged.pluck("operation")).to include("comment", "edit")
    expect(logged.pluck("body")).to all(eq("[FILTERED]"))
    expect(logged.to_json).not_to include("access_token")
    expect(Incidents::TimelineEntry.sole.body).to start_with("Revised")
  end

  it "batches new mentions on edit and preserves existing mentions" do
    ref = publish("comment", body: "@user-#{peer.id}")
    existing = Incidents::Mention.sole
    readers = Array.new(4) do
      reader = Factories.user(admin: false)
      RepositoryMembership.create!(repository: repo, user: reader, role: "read")
      reader.id
    end
    body = [ peer.id, user.id, *readers, readers.first ].map { |id| "@user-#{id}" }.join(" ")
    inserts = []
    capture = lambda do |event|
      sql = event.payload.fetch(:sql)
      inserts << sql if sql.match?(/INSERT INTO .*incident_mentions/i)
    end
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      publish("edit", **ref, body: body)
    end

    expect(inserts.size).to eq(1)
    expect(Incidents::Mention.pluck(:user_id)).to match_array([ peer.id, *readers ])
    expect(existing.reload.user_id).to eq(peer.id)
  end

  it "pages discussion before limiting, keeping events and audit changes in the full history" do
    stub_const("Incidents::TimelinePage::LIMIT", 2)
    root = publish("comment", body: "Root")
    publish("comment", body: "First", parent_id: root[:entry_id])
    event = publish("event", body: "Detected")
    reply = publish("comment", body: "Second", parent_id: root[:entry_id])
    publish("edit", **reply, body: "Revised")
    publish("event", body: "Recovered")

    discussion = page(comments: "1")
    expect(discussion["items"].pluck("body")).to eq(%w[Revised First])
    expect(page(comments: "1", before: discussion.fetch("next_before"))["items"].pluck("body")).to eq([ "Root" ])
    expect(page(comments: "1", entry_id: root[:entry_id])["items"].pluck("body")).to eq(%w[Root Revised First])
    expect(page["items"].pluck("operation")).to eq(%w[event edit])
    expect(page(entry_id: event[:entry_id])["items"].first["body"]).to eq("Detected")
    get "#{path}/timeline", params: { comments: "1", entry_id: event[:entry_id] }
    expect(response).to have_http_status(:not_found)
    sign_in_as(Factories.user(admin: false))
    get "#{path}/timeline", params: { comments: "1", entry_id: root[:entry_id] }
    expect(response).to have_http_status(:not_found)
  end

  it "orders by occurrence, breaks ties across audit streams and pages threads" do
    stub_const("Incidents::TimelinePage::LIMIT", 2)
    past = 1.day.ago.iso8601
    freeze_time do
      publish("event", body: "Detected", occurred_at: past)
      root = publish("comment", body: "Root")
      publish("comment", body: "Reply", parent_id: root[:entry_id])
      post "#{path}/participants", params: { operation: "subscribe" }, as: :json
      post "#{path}/response", params: { operation: "update", proposal: { summary: "Verified" },
        evidence: "timeline:#{root[:entry_id]}", rationale: "Observed", revision: Incidents::ResponseHistory.new(incident).payload[:revision],
        idempotency_key: SecureRandom.uuid }, as: :json
      expect(response.status).to eq(200)
      all = []
      cursor = nil
      loop do
        data = page(before: cursor)
        all.concat(data.fetch("items"))
        cursor = data["next_before"]
        break unless cursor
      end
      expect(all.map { |item| item["operation"] }).to eq(%w[update update comment comment event])
      expect(all.last).to include("backdated" => true, "body" => "Detected")
      expect(all.last["occurred_at"]).not_to eq(all.last["recorded_at"])
      expect(page(entry_id: root[:entry_id])["items"].pluck("body")).to eq(%w[Root Reply])
      expect(page(digest: 1)["items"].pluck("operation")).to eq(%w[update event])
    end
  end

  it "checks authors, versions, highlights, mention delivery and erasure across revisions" do
    sign_in_as(peer)
    ref = publish("comment", body: "private **detail** @user-#{user.id}")
    publish("event", 403, body: "Test")
    publish("highlight", 403, **ref)
    publish("redact", 403, **ref, reason: "secret")
    sign_in_as(user)
    get "/api/v1/app/incidents"
    expect(response.parsed_body["updates"].first).to include("entry_id" => ref[:entry_id])
    expect(response.body).not_to include("private")
    publish("edit", 403, **ref, body: "forged")
    highlighted = publish("highlight", **ref)
    expect(page(digest: 1)["items"].first["highlighted"]).to be(true)
    sign_in_as(peer)
    publish("edit", 409, **ref, body: "stale")
    edited = publish("edit", **highlighted, body: "sensitive @user-#{user.id}")
    expect(page["items"].first.fetch("previous_body")).to include("private")
    expect(page(digest: 1)["items"]).to be_empty
    sign_in_as(user)
    publish("redact", 422, **edited, reason: "unsafe arbitrary text")
    publish("redact", **edited, reason: "secret")
    expect(Incidents::TimelineEntry.sole.body).to be_nil
    expect(Incidents::TimelineChange.pluck(:previous_body).compact).to be_empty
    expect(Incidents::Mention.count).to eq(0)
    expect(page["items"].first).to include("operation" => "redact", "user_id" => user.id, "reason" => "secret")
    expect(page.to_json).not_to match(/sensitive|private/)
    publish("highlight", 409, **edited)
  end

  it "keeps write arguments and read revisions out of reopened chat previews and full content" do
    original = publish("comment", body: "Earlier personal detail")
    edited = publish("edit", **original, body: "Current personal detail")
    tools = Incidents::ChatToolSet.new
    result = tools.handle("read_incident_timeline", { incident: incident.display_id }, { chat_session: chat })
    payload = result.content.first.fetch(:text)
    expect(payload).to include("Earlier personal detail", "Current personal detail")

    user.update!(claude_oauth_token: "oat-test", github_token: "ghp-test")
    prompt = chat.messages.create!(role: "user", content: { text: "Review the timeline" })
    runner = ->(log_sink:, **) {
      log_sink.call("read", kind: "tool_call", tool_name: "mcp__syrus-chat-sidecar__read_incident_timeline", tool_use_id: "read")
      log_sink.call("write", kind: "tool_call", tool_name: "syrus-chat-sidecar.write_incident_timeline",
        tool_use_id: "write", tool_input: { "body" => "Draft personal detail" })
      # Some providers emit only the correlation ID on results.
      log_sink.call("result", kind: "tool_result", tool_use_id: "read", tool_result_content: payload)
      log_sink.call("other", kind: "tool_result", tool_name: "other", tool_use_id: "other", tool_result_content: "public")
      AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false, is_error: false,
        outcome: "success", final_text: nil, session_id: nil)
    }
    allow(ChatTurnJob).to receive(:agent_runner).and_return(runner)
    Dir.mktmpdir do |workspace|
      chat.update!(workspace_path: workspace)
      ChatTurnJob.perform_now(chat.id, prompt.id)
    ensure
      ChatMcpStdioFallback.reset_for_test!
    end
    publish("redact", **edited, reason: "personal")

    messages = chat.messages.reload.to_a
    expect(messages.map { |message| [ message.role, message.tool_use_id ] }).to include(
      %w[tool_use read], %w[tool_use write], %w[tool_result read]
    )
    expect(chat.messages.find_by!(role: "tool_result", tool_use_id: "other").content.fetch("content")).to eq("public")
    expect(messages.map(&:content).to_json).not_to include("personal detail")
    expect(App::ChatMessagePayload.messages(messages, repository: repo).to_json).not_to include("personal detail")
    messages.select { |message| %w[read write].include?(message.tool_use_id) }.each do |message|
      get "/api/v1/app/chats/#{chat.id}/messages/#{message.id}/content"
      expect(response.status).to eq(200)
      expect(response.body).not_to include("personal detail")
    end
  end

  it "omits private workflow log excerpts and structured payloads, including unnamed results" do
    run = Factories.job.initial_run
    sink, flush = Steps::Base.new(run).send(:buffered_log_sink)
    sink.call("private input", kind: "tool_call", tool_name: "syrus-mcp-sidecar.write_incident_timeline",
      tool_input: { body: "private draft" }, tool_use_id: "write")
    sink.call("private output", kind: "tool_result", tool_result_content: "private output", tool_use_id: "write")
    sink.call("private read", kind: "tool_result", tool_name: "read_incident_timeline", tool_result_content: "private text")
    flush.call
    expect(run.job_logs.count).to eq(3)
    expect(run.job_logs.pluck(:chunk, :tool_metadata).to_json).not_to include("private")
  end

  it "protects captured provider calls and ID-only results in admin previews, details and downloads" do
    entry = publish("comment", body: "Earlier private revision")
    edited = publish("edit", **entry, body: "Current private revision")
    result = page.to_json
    expect(result).to include("Earlier private revision", "Current private revision")

    run = Factories.job.initial_run
    sink, flush = Steps::Base.new(run).send(:buffered_log_sink)
    sink.call("private preview", kind: "tool_call", tool_name: "read_incident_timeline", tool_use_id: "read")
    sink.call("private result", kind: "tool_result", tool_result_content: result, tool_use_id: "read")
    flush.call
    records = [
      { type: "assistant", message: { content: [
        { type: "tool_use", name: "mcp__syrus-mcp-sidecar__read_incident_timeline", input: {}, id: "read" },
        { type: "tool_use", name: "write_incident_timeline", input: { body: "private draft" }, id: "write" }
      ] } },
      { type: "user", toolUseResult: result, message: { content: [
        { type: "tool_result", tool_use_id: "read", content: result }
      ] } },
      { type: "assistant", message: { content: [ { type: "text", text: "Public note" } ] } }
    ]
    jsonl = records.map(&:to_json).join("\n")
    capture = AgentProviders::Base::SessionCapture.new(provider: "claude", session_id: "captured",
      transcript_jsonl: jsonl, missing_message: nil)
    AgentProviders::SessionStore.new(run: run, log: ->(_) { }).capture!(capture)
    publish("redact", **edited, reason: "personal")

    sign_in_as(admin)
    endpoint = "/api/v1/app/admin/runs/#{run.id}/transcript"
    get endpoint
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("private")
    expect(response.parsed_body.fetch("events").pluck("kind")).to eq(%w[tool_use tool_use tool_result assistant_text job_log job_log])
    get endpoint, params: { page: 3, per: 1 }
    expect(response.parsed_body.dig("events", 0, "data", "content")).to eq("[redacted]")
    get "#{endpoint}/events/1"
    expect(response.parsed_body.dig("data", "input")).to eq({})
    get "#{endpoint}/events/2"
    expect(response.parsed_body.dig("data", "content")).to eq("[redacted]")
    get "/admin/runs/#{run.id}/transcript/download"
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("private")
    expect(response.body).to include("Public note")
    expect(response.body.lines.map { |line| JSON.parse(line)["type"] }).to eq(%w[redacted redacted assistant])
    expect(run.reload.provider_session.transcript_jsonl).to eq(jsonl)
  end

  it "masks secrets before publishing, rejects future events and removes mentions on revocation" do
    publish("event", 422, body: "Scheduled", occurred_at: 1.day.from_now.iso8601)
    publish("comment", body: "access_token=synthetic123 @user-#{peer.id}")
    expect(Incidents::TimelineEntry.sole.body).not_to include("synthetic123")
    sign_in_as(peer)
    get "/api/v1/app/incidents"
    expect(response.parsed_body["updates"].sole["action"]).to eq("mention")
    RepositoryMembership.find_by!(user: peer, repository: repo).destroy!
    get "/api/v1/app/incidents"
    expect(response.parsed_body["updates"]).to be_empty
    get "#{path}/timeline"
    expect(response.status).to eq(404)
  end

  it "allows scoped agents to suggest only and rejects cross-incident links" do
    tools = Incidents::ChatToolSet.new
    ref = publish("comment", body: "roll back")
    args = ref.merge(incident: incident.display_id)
    %w[highlight redact edit].each do |operation|
      expect(tools.handle("write_incident_timeline", args.merge(operation: operation), { chat_session: chat }).error?).to be(true)
    end
    expect(tools.handle("write_incident_timeline", args.merge(operation: "suggest"), { chat_session: chat }).error?).to be_falsey
    result = tools.handle("read_incident_timeline", { incident: incident.display_id }, { chat_session: chat })
    expect(JSON.parse(result.content.first[:text])["items"].last).to include("suggested" => true, "highlighted" => false)
    expect(page(digest: 1)["items"]).to be_empty
    other = Incidents::Incident.create!(title: "Other", level: "L3", impact: "Delay",
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
    post "/api/v1/app/incidents/#{other.id}/timeline", params: { operation: "comment", body: "Separate" }, as: :json
    other_id = response.parsed_body.fetch("entry_id")
    publish("comment", 404, body: "reply", parent_id: other_id)
    post "#{path}/response", params: { operation: "update", proposal: { summary: "Verified" },
      evidence: "timeline:#{other_id}", rationale: "Observed", revision: Incidents::ResponseHistory.new(incident).payload[:revision],
      idempotency_key: SecureRandom.uuid }, as: :json
    expect(response.status).to eq(422)
  end
end
